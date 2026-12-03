///|
/// 符号表示。
///
/// 设计取舍：**统一用 `Bytes`，不用 `Array[Byte]`**。
/// - LT 编码符号就是「若干个源符号的逐字节 XOR」，`Bytes` 正好是这个形状；
/// - `Bytes` 在 MoonBit 里是不可变的值语义，能让「同参数两次编码逐字节相同」
///   这条契约不依赖任何隐藏状态；
/// - 解码器的累加值需要原地 XOR，因此内部用 `FixedArray[Byte]` 作为工作区，
///   只在出参时转成 `Bytes`。这样热路径不产生「读-改-写-新分配」的垃圾。

///|
/// 一个源块：K 个等长源符号。
///
/// 构造时强制：
/// - `K >= 1`，否则 `EmptySource`
/// - `K <= max_source_symbols()`，否则 `SourceTooLarge`
/// - 所有符号等长，否则 `SymbolLengthMismatch`
/// - `symbol_len >= 1` 且非空，否则 `EmptySource`
///
/// 这些检查放在**构造**而不是编码时，是因为它们是「输入不可用」，
/// 与「收到的符号不够」（那是解码的 `Incomplete`）是两类问题。
pub(all) struct SourceBlock {
  k : Int32
  symbol_len : Int32
  sources : Array[Bytes]
}

///|
/// 源符号数上限。理由：编码器在 O(K) 上建一次 CDF 表（分布采样要用），
/// 解码器维护 `Array[Array[Int]]` 邻接表。`1 << 20` (1,048,576) 在 64 位
/// 目标上是 8MB 量级的索引数组，仍然可用；再大就该换分块方案了。
/// 这个数**不是**性能调优的产物，而是一条显式的「超出请分块」边界，
/// 有测试锁定它的值。
pub fn max_source_symbols() -> Int32 {
  1 << 20
}

///|
/// public(all) 字段意味着任何调用方都能绕开构造器。所有信任 SourceBlock 的
/// 入口共用这份形状复核；错误顺序保持构造器既有契约。
fn validate_source_block(block : SourceBlock) -> Result[Unit, LtError] {
  let k = block.k
  if k < 1 || block.sources.is_empty() {
    return Err(LtError::EmptySource)
  }
  let limit = max_source_symbols()
  if k > limit {
    return Err(LtError::SourceTooLarge(k, limit))
  }
  if block.symbol_len < 1 {
    return Err(LtError::EmptySource)
  }
  let actual_k = block.sources.length()
  if actual_k != k {
    return Err(
      LtError::InvalidSourceBlock(
        "declared K=\{k} but sources.length()=\{actual_k}",
      ),
    )
  }
  for source in block.sources {
    let other = source.length()
    if other != block.symbol_len {
      return Err(LtError::SymbolLengthMismatch(block.symbol_len, other))
    }
  }
  Ok(())
}

///|
/// 构造源块。所有错误分支都是显式返回，不做静默修正
/// （长度不齐时不补零 —— 补零会让解码器恢复出「看起来对但多了零字节」的数据）。
pub fn SourceBlock::new(sources : Array[Bytes]) -> Result[SourceBlock, LtError] {
  let k = sources.length()
  if k == 0 {
    return Err(LtError::EmptySource)
  }
  let limit = max_source_symbols()
  if k > limit {
    return Err(LtError::SourceTooLarge(k, limit))
  }
  let len = sources[0].length()
  if len == 0 {
    return Err(LtError::EmptySource)
  }
  for i = 1; i < k; i = i + 1 {
    let other = sources[i].length()
    if other != len {
      return Err(LtError::SymbolLengthMismatch(len, other))
    }
  }
  let block = { k, symbol_len: len, sources, }
  match validate_source_block(block) {
    Ok(_) => Ok(block)
    Err(e) => Err(e)
  }
}

///|
/// 把一段连续字节切成 K 个等长符号，末尾不足部分补零。
///
/// 补零发生在这里是**有意**的，并且必须记录下来：`payload_len` 记录了
/// 原始字节数，解码端用 `reassemble` 截回。这样「补零」不会污染语义 ——
/// 它与「解码时用假数据填缺符号」是两回事，后者被严格禁止。
pub fn SourceBlock::from_bytes(
  data : Bytes,
  k : Int32,
) -> Result[SourceBlock, LtError] {
  if k < 1 {
    return Err(LtError::EmptySource)
  }
  let limit = max_source_symbols()
  if k > limit {
    return Err(LtError::SourceTooLarge(k, limit))
  }
  if data.length() == 0 {
    return Err(LtError::EmptySource)
  }
  // symbol_len = ceil(len / k)，至少 1
  let len = data.length()
  let mut symbol_len = len / k
  if len % k != 0 {
    symbol_len = symbol_len + 1
  }
  if symbol_len < 1 {
    symbol_len = 1
  }
  let sources : Array[Bytes] = []
  let work : FixedArray[Byte] = FixedArray::make(symbol_len, b'\x00')
  for i = 0; i < k; i = i + 1 {
    // 每次复用同一块工作区，先清零（上一轮可能残留末尾字节）
    for j = 0; j < symbol_len; j = j + 1 {
      work[j] = b'\x00'
    }
    let base = i * symbol_len
    let mut j = 0
    while j < symbol_len && base + j < len {
      work[j] = data[base + j]
      j = j + 1
    }
    sources.push(Bytes::from_array(work))
  }
  let block = { k, symbol_len, sources, }
  match validate_source_block(block) {
    Ok(_) => Ok(block)
    Err(e) => Err(e)
  }
}

///|
/// 把 K 个符号接回一段字节，并截到最后 `payload_len` 字节
/// （去掉 `from_bytes` 补的零）。
///
/// ## 为什么改成「先开缓冲区再按下标写」（LT-69，2026-12-03 性能审计）
///
/// 修复前是 `let out : Array[Byte] = []; for s { for i { if out.length() <
/// payload_len { out.push(s[i]) } } }` —— 三个成本叠在一起：
///
/// 1. `Array::push` 的**容量倍增**：64 MiB 的载荷要经历 26 次重新分配与
///    整体拷贝，累计搬运 ≈ 2 × 载荷；
/// 2. 每字节一次 `out.length()` 方法调用 + 一次 `< payload_len` 比较；
/// 3. 每字节一次带边界检查的写入。
///
/// 三段都是「按字节做一件整段能做的事」。现在：先算总长与截断后的长度，
/// 一次开出正好的 `FixedArray`，然后**按段 `blit_from_bytes`**（一次 memcpy
/// 一段），最后 `unsafe_reinterpret_as_bytes` 零拷贝交出去。字节结果与
/// 修复前逐位相同（截断点、顺序、长度都不变）。
pub fn reassemble(sources : Array[Bytes], payload_len : Int32) -> Bytes {
  let mut total = 0L
  for s in sources {
    total = total + s.length().to_int64()
  }
  let wanted = if payload_len < 0 { 0L } else { payload_len.to_int64() }
  let n = if wanted < total { wanted } else { total }
  if n <= 0L {
    return Bytes::make(0, b'\x00')
  }
  let len = n.to_int()
  let out : FixedArray[Byte] = FixedArray::make(len, b'\x00')
  let mut at = 0
  for s in sources {
    if at >= len {
      break
    }
    let room = len - at
    let m = s.length()
    let take = if m < room { m } else { room }
    out.blit_from_bytes(at, s, 0, take)
    at = at + take
  }
  FixedArray::unsafe_reinterpret_as_bytes(out)
}

///|
/// 逐字节 XOR 累加：`dst ^= src`。长度不等时只处理较短的部分
/// （调用方必须先校验长度，这里不做静默扩展）。
///
/// LT-69：`dst.length()` 提到循环外（修复前每次迭代都过一次方法调用）。
fn xor_into(dst : FixedArray[Byte], src : Bytes) -> Unit {
  let n = dst.length()
  let m = src.length()
  let limit = if m < n { m } else { n }
  for i = 0; i < limit; i = i + 1 {
    dst[i] = dst[i] ^ src[i]
  }
}

///|
/// 逐字节 XOR 累加到 `dst[at .. at+len)`：`dst[at..] ^= src`。
///
/// 与 `xor_into` 同一条契约（长度不等时只处理较短的一段，不做静默扩展），
/// 只是起点由调用方给。存在的理由是**流式容器**（LT-53）：符号体直接写进
/// 最终容器的那一段，不再需要一块 `symbol_len` 的临时工作区 —— 那块工作区
/// 正是 `pack_container` 三份内存里的一份。
fn xor_into_at(dst : FixedArray[Byte], at : Int32, src : Bytes) -> Unit {
  let room = dst.length() - at
  let m = src.length()
  let limit = if m < room { m } else { room }
  for i = 0; i < limit; i = i + 1 {
    dst[at + i] = dst[at + i] ^ src[i]
  }
}

///|
/// 把 `src` 整段**写进**（不是异或进）`dst[at ..]`，等价于
/// 「先把这一段清零再 `xor_into_at`」。
///
/// 为什么单独开一个函数（LT-69）：符号的子集**非空**（`d >= 1`），所以
/// 第一个源符号可以直接充当累加初值，省掉一次 `symbol_len` 字节的零填充。
/// 对 `symbol_len = 4 KiB`、1200 个符号的那一档，这等于少写 4.9 MB。
/// 结果逐字节不变（`0 ^ x == x`）。
fn copy_into_at(dst : FixedArray[Byte], at : Int32, src : Bytes) -> Unit {
  let room = dst.length() - at
  let m = src.length()
  let limit = if m < room { m } else { room }
  dst.blit_from_bytes(at, src, 0, limit)
}

///|
/// 一个编码符号：`(index, data)`。
///
/// `index` 是它在流中的序号 —— 编码符号的**子集只由 `(seed, index)` 决定**，
/// 因此任何一个编码符号都能独立重新生成，不依赖「之前生成过哪些」。
/// 这是 rateless 性质在实现层面的落点：接收方丢掉任意一段，剩下的仍可用，
/// 补发也只需给新的 index。
#derive(Eq, Debug)
pub(all) struct Symbol {
  index : Int32
  data : Bytes
}

///|
/// 一个收到的符号。解码器需要知道它的 index 才能重建子集。
#derive(Eq, Debug)
pub(all) struct ReceivedSymbol {
  index : Int32
  data : Bytes
}
