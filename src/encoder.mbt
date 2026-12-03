///|
/// 确定性编码器。
///
/// **核心契约**：编码符号 `i` 的源符号子集只由 `(seed, i, K)` 决定。
/// 因此任意一个符号都能独立重算，不依赖序列 —— 这是 rateless 性质的
/// 实现落点：接收方丢掉中间一段，两端的符号仍然有效；要补发，只需继续给
/// 新的 index。
///
/// 子集抽取用 **Floyd 算法**（`floyd_subset`）：
///
/// ```
/// S = {}
/// for j = K-d .. K-1:
///     t = randint(0..j)
///     if t in S: S = S ∪ {j}  else S = S ∪ {t}
/// ```
///
/// 为什么不用部分 Fisher-Yates：后者需要一块长度 K 的下标数组，K 上万时
/// 每个符号都重分配一次。Floyd 只用 O(d) 内存（d 通常远小于 K，实测平均
/// 度数 10.25 对 K=1000），而且**同样严格均匀**（每个 d 元子集等概率），
/// 这一点由 `encoder_test.mbt` 的枚举验证锁定，而不是口头声明。

///|
/// 一次编码会话：绑定源块、种子、度数分布，以及**建这个分布时实际采用的
/// 两个量化参数**。
///
/// 持有 `Distribution` 是为了复用它的 CDF 表 —— `sample_degree` 每次调用
/// 都会重建 O(K) 的表，循环里用它会退化成 O(count·K)。
///
/// `c_q` / `delta_q` 存的是**量化后的整数**（也就是容器头要写的那两个字节），
/// 不是原始入参（LT-59，2026-11-29 审计）。存原始值的下场有现成的前车之鉴：
/// LT5 里编码端用原始值、解码端用 `dequantize_param` 的像，`c=0.014` 时 300
/// 个符号里 46 个方程在解码端失效。两个字段存在的理由是**参数只有一个来源**：
/// `pack_container_streaming` 的头直接从这里取，不再让调用方传第二份
/// `(c, delta)` —— 「容器头写的参数和符号实际用的参数不一致」这个状态在
/// 类型上就不存在。修复前它可以存在，症状是打包成功、读头成功、解码报
/// `payload checksum mismatch`。
pub(all) struct Encoder {
  priv seed : UInt64
  priv block : SourceBlock
  priv dist : Distribution
  priv c_q : Int32
  priv delta_q : Int32
}

///|
/// 构造编码器。`c` 与 `δ` 是鲁棒孤波参数，必须与解码端一致
/// （它们决定子集抽样，不是"只影响性能的旋钮"）。
///
/// **两个参数先归一到容器头的量化网格**（LT5，2026-11-15 审计）：
/// 容器头只存 `round(c*100)` / `round(delta*100)`，解码端从文件里拿到的
/// 是 `dequantize_param` 的像。若编码端用原始值建分布、解码端用量化值，
/// 非网格参数（`c=0.014`）会让两端算出不同的子集 —— 实测 300 个符号里
/// 46 个方程在解码端失效，容器「encode 成功、decode 必然失败」。因此
/// 编码入口与解码入口（`decode_with_stats`）都过同一个
/// `quantize_param → dequantize_param`；网格点参数（含默认 `0.1`/`0.5`）
/// 经此逐位不变。非有限值在此报错，而不是产出解不开的容器。
///
/// **越界参数的处理（LT11 / LT12，2026-11-17 审计）**：`new` 是**钳位**
/// 语义 —— 归一后的 `c_q` 落在 `[1, 255]`（delta 走 `[1, 100]`）就直接用
/// 网格值，因此 `c=1000` 会变成 `2.55`（这个钳位是 2026-11-15 的容器像测试
/// 锁定的既有契约）；落不进这个范围（`c=0.004` → `0`、`delta=1000`）报
/// `ParamOutOfImage`，不再借「分布未归一化 sum=…」这张用户从没写过的表说话。
/// 需要**拒绝**而不是钳位的调用方用 `Encoder::try_new`。
pub fn Encoder::new(
  block : SourceBlock,
  seed : UInt64,
  c : Double,
  delta : Double,
) -> Result[Encoder, LtError] {
  match validate_source_block(block) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let qc = match quantized_pair(c, delta) {
    Err(e) => return Err(e)
    Ok(pair) => pair
  }
  match robust_soliton_checked(block.k, qc.0, qc.1) {
    Ok(dist) =>
      Ok({
        seed,
        block,
        dist,
        c_q: quantize_param(qc.0),
        delta_q: quantize_param(qc.1),
      })
    Err(e) => Err(e)
  }
}

///|
/// **严格**版构造：参数必须已经在容器头的量化网格上（LT12，2026-11-17 审计）。
///
/// `Encoder::new` 对越界参数做**钳位**（`c=1000` → `c_q=255` → `2.55`），
/// 这个行为是既有契约（2026-11-15 的容器像测试锁定），保留；但它意味着
/// 「你要求 c=1000，实际用了 2.55」这件事只能从文档里读到。需要一条**能
/// 报错的路**的调用方用本函数：严格域是 `c ∈ [0.005, 2.555)`、
/// `delta ∈ [0.005, 1.005)`，越界一律 `ParamOutOfImage`，绝不静默换值。
///
/// 两者对网格点参数（任何 `q/100`，含默认 `0.1`/`0.5`）逐位相同 —— 因此
/// 用 `try_new` 造出来的编码器与 `new` 造出来的容器**必然互解**。
pub fn Encoder::try_new(
  block : SourceBlock,
  seed : UInt64,
  c : Double,
  delta : Double,
) -> Result[Encoder, LtError] {
  match validate_source_block(block) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let qc = match quantized_pair_strict(c, delta) {
    Err(e) => return Err(e)
    Ok(pair) => pair
  }
  match robust_soliton_checked(block.k, qc.0, qc.1) {
    Ok(dist) =>
      Ok({
        seed,
        block,
        dist,
        c_q: quantize_param(qc.0),
        delta_q: quantize_param(qc.1),
      })
    Err(e) => Err(e)
  }
}

///|
/// 由 `(seed, index)` 派生这一符号专属的 PRNG。
///
/// **不能用 `splitmix64(seed ^ index)`**。这不是风格问题，是一个实测到的
/// 真实缺陷：`seed ^ index` 只在低位翻转时（例如 seed=1 的相邻 index
/// 0,1,2,...，或相邻种子之间的同一 index），异或后的值彼此只差几个低位，
/// 而 `splitmix64` 虽然会扩散这些位，却让**度数采样用的第一个随机数**在
/// 相邻 `seed ^ index` 之间落进同一段 CDF 区间 —— 结果是「用相邻种子跑
/// 100 次试验」等价于「用同一个种子跑 100 次」，试验之间根本不独立。
///
/// 实测证据（`docs/implementation.md` 第 5 节）：K=1000、overhead=1.17、
/// 每块 200 次试验的 10 个块，用 `seed ^ index` 时块间标准差是 **0.350**，
/// 而二项分布对 n=200 只允许 **0.034**；换成下面的两轮混合后，块间标准差
/// 降到 **0.021**，与二项噪声一致。
///
/// 修法：先把 `seed` 与 `index` **分别**过一遍 splitmix64（各自扩散到全 64 位），
/// 再用一次异或合并，最后再过一遍 splitmix64。这样相邻的 index 或相邻的 seed
/// 都会让派生状态彻底不同。
///
/// 回归锁：`src/trial_independence_test.mbt`（LT36，2026-11-24 审计）—— 10 个
/// 不相交种子窗口的块间标准差必须 <= 二项 3σ（当前实测 sd=0.0195、上界≈0.085），
/// 且聚合成功率必须等于逐次 `run_trial(seed + t, …)` 的重算。这两条经变异验证：
/// 把这里换回 `splitmix64(seed ^ index)` 立刻红。
pub fn symbol_rng(seed : UInt64, index : Int32) -> Ltrng {
  let mixed = splitmix64(
    splitmix64(seed) ^ splitmix64(index.to_uint64() + 0x9E3779B97F4A7C15UL),
  )
  Ltrng::new(mixed)
}

///|
/// 无放回抽取 `d` 个互不相同的下标，取值在 `[0, k)`。结果**升序**返回。
///
/// 升序有两个作用：让子集有唯一表示（便于断言与缓存），以及让 XOR 的累加
/// 顺序固定 —— 虽然 XOR 可交换，但固定顺序让「同参数两次编码逐字节相同」
/// 这条测试不依赖浮点/哈希的偶然行为。
///
/// ## 成员表：开放寻址的小表，不是 `Map`（LT-69，2026-12-03 性能审计）
///
/// Floyd 的循环体只需要一件事：`t` 是否已经在集合里。修复前用一个
/// `Map[Int32, Unit]` 表示它 —— 而这条路径是**每个编码符号一次**
/// （解码端同样一次，因为 `peel` 也要为每个收到的符号重建子集）。
///
/// 实测（native release，`bench --job subset`，K=100_000、oh=1.2、
/// 120 000 个符号）：**530 ms**，即每个符号 4.4 µs —— 而这里的算术只有
/// d 次 `next_below` 和 d 次成员判定。余额全部来自 `Map` 的每次调用
/// 分配（结构体 + 桶数组 + 可能的扩容重散列）。
///
/// 换成一个 `FixedArray[Int32]` 开放寻址表：容量取 `>= 2·dd` 的 2 的幂
/// （`dd <= 8` 时固定 16），线性探测，`-1` 是空槽哨兵。判定仍是**精确的
/// 集合成员**，因此抽出的子集、以及 `out` 的升序结果都与修复前逐位相同
/// （由 `floyd_subset_equiv_test.mbt` 对 `(seed, k, d)` 网格逐项锁定）。
///
/// 为什么不用「在 `out` 上线性扫描」：那在 `dd` 上是 O(dd²)，而鲁棒孤波的
/// τ 尖峰把 `dd` 推到 `K/R`（K=1e5 时约 260），那一档会被拖垮。开放寻址
/// 对每个 `dd` 都是 O(1) 期望。
pub fn floyd_subset(rng : Ltrng, k : Int32, d : Int32) -> Array[Int32] {
  if k <= 0 || d <= 0 {
    return []
  }
  let dd = if d > k { k } else { d }
  // 输出长度恒为 `dd`（Floyd 每步只加一个元素），因此一次开够。
  // 修复前用 `out.push`：初容量 0，按 1→2→4→8… 增长，dd = 23 时要经历
  // 6 次分配 + 6 次拷贝 —— 而每次编码/解码都要为每个符号走一遍这条路。
  let out : Array[Int32] = Array::make(dd, 0)
  let base = k - dd
  if dd <= 8 {
    // **小 d 不建表**（LT-69，2026-12-03）。
    //
    // 鲁棒孤波抽到的度数绝大多数很小（ρ(2) = 1/2 之后按 1/(d(d-1)) 衰减；
    // 实测 K=1000 平均度数 10.25），所以 `dd <= 8` 这一支覆盖绝大多数符号。
    // 这一支的成员判定**直接用输出数组**：Floyd 的关键性质是
    // 「`t in S` ⟺ `t` 已被前几步选中」，而 `out[0..at)` 正是那 `at` 个
    // 已选元素。`at <= 8` 时线性扫描最多 8 次比较 —— 比分配并清零一个
    // `FixedArray[Int32]` 便宜，而且**零分配**。
    //
    // 不能改用位掩码：`t` 的域是 `[0, j+1)`，`j` 一路到 `k-1`（K 可达
    // 1<<20），掩码放不下；能放下的只有 `j - base`，而 `t` 可能小于 `base`。
    for j = base; j < k; j = j + 1 {
      let t = rng.next_below(j + 1)
      let at = j - base
      let mut found = false
      for i = 0; i < at; i = i + 1 {
        if out[i] == t {
          found = true
          break
        }
      }
      if found {
        out[at] = j
      } else {
        out[at] = t
      }
    }
  } else {
    // 容量：>= 2·dd 的最小 2 的幂，下界 16。装载因子 <= 1/2，因此探测一定
    // 能停下来。注意 `dd` 的域是 `[1, k]`（上游 `Distribution::sample` 恒
    // 返回 `>= 1`），而 `k <= max_source_symbols()`，所以 `dd * 2` 不回绕。
    let mut cap = 16
    while cap < dd * 2 {
      cap = cap * 2
    }
    let seen : FixedArray[Int32] = FixedArray::make(cap, -1)
    let mask = cap - 1
    for j = base; j < k; j = j + 1 {
      let t = rng.next_below(j + 1)
      // 线性探测：找到 `t` 或第一个空槽。
      let mut slot = t & mask
      while seen[slot] != -1 && seen[slot] != t {
        slot = (slot + 1) & mask
      }
      let at = j - base
      if seen[slot] == t {
        // `t` 已在集合里 → 收下 `j`。**`j` 也必须进表**：它是这一步新选的
        // 元素，后面的迭代用 `t == j` 时必须能看见它（漏掉这一步会让同一个
        // 下标出现两次，`encoder_test.mbt` 的「无放回」判据当场红 —— 这正是
        // 本次改写第一次落地时踩到的那个 bug）。
        let mut ins = j & mask
        while seen[ins] != -1 {
          ins = (ins + 1) & mask
        }
        seen[ins] = j
        out[at] = j
      } else {
        seen[slot] = t
        out[at] = t
      }
    }
  }
  out.sort()
  out
}

///|
/// 返回编码器实际使用的 c 参数量化整数（容器头字节）。
pub fn Encoder::parameter_c(self : Encoder) -> Int32 {
  self.c_q
}

///|
/// 返回编码器实际使用的 delta 参数量化整数（容器头字节）。
pub fn Encoder::parameter_delta(self : Encoder) -> Int32 {
  self.delta_q
}

///|
fn Encoder::source_block(self : Encoder) -> SourceBlock {
  self.block
}

///|
fn Encoder::seed_value(self : Encoder) -> UInt64 {
  self.seed
}

///|
pub fn Encoder::distribution(self : Encoder) -> Distribution {
  self.dist
}

///|
/// 给定 `(seed, index)` 与分布，算出该编码符号包含的源符号下标。
/// 解码端用**同一个函数**重建子集 —— 不允许有两份实现。
pub fn subset_for(
  seed : UInt64,
  index : Int32,
  k : Int32,
  dist : Distribution,
) -> Array[Int32] {
  let rng = symbol_rng(seed, index)
  let d = dist.sample(rng)
  floyd_subset(rng, k, d)
}

///|
/// 生成编码符号 `index`。输出长度恒等于 `block.symbol_len`。
///
/// 实现要点（LT-69，2026-12-03）：子集**非空**（`d >= 1`）恒成立，因此
/// 直接以第一个源符号的内容作为累加初值，再对余下的做原地 XOR ——
/// 省掉一次 `symbol_len` 字节的零填充。结果逐字节不变（`0 ^ x == x`）。
pub fn Encoder::symbol(self : Encoder, index : Int32) -> Symbol {
  let idx = subset_for(self.seed, index, self.block.k, self.dist)
  let work : FixedArray[Byte] = FixedArray::make(self.block.symbol_len, b'\x00')
  let mut first = true
  for j in idx {
    if first {
      copy_into_at(work, 0, self.block.sources[j])
      first = false
    } else {
      xor_into(work, self.block.sources[j])
    }
  }
  { index, data: Bytes::from_array(work), }
}

///|
/// 把编码符号 `index` 的**符号体**就地写进 `out[at .. at+symbol_len)`。
///
/// 与 `Encoder::symbol` 的差别只有一个：不分配 `symbol_len` 的临时工作区，
/// 也不产出 `Bytes` 出参 —— 累加目标就是调用方最终要交出去的那块缓冲区。
/// 这是 `pack_container_streaming` 能把峰值从 3 份符号区压到 1 份的全部原因。
///
/// 写法与 `symbol` 逐字对应（先清零、再按 `subset_for` 的顺序对每个源符号
/// 做原地 XOR）。XOR 与顺序无关，因此两条路径的结果必然相同；逐字节等价
/// 仍由 `src/pack_streaming_test.mbt` 的网格判据锁定，不靠这句注释。
///
/// 私有：`at + symbol_len <= out.length()` 是调用方的不变量（容器布局保证），
/// 公开出去就等于给一个越界即 panic 的入口。
fn Encoder::write_symbol_body(
  self : Encoder,
  index : Int32,
  out : FixedArray[Byte],
  at : Int32,
) -> Unit {
  let idx = subset_for(self.seed, index, self.block.k, self.dist)
  // 与 `Encoder::symbol` 同一个写法（LT-69）：第一个源符号直接整段拷进来
  // 当累加初值，其余原地 XOR。少一次 `symbol_len` 字节的零填充，字节结果
  // 逐位不变。子集为空时这段保持全零 —— 与「先清零再什么都不做」一致。
  let mut first = true
  for j in idx {
    if first {
      copy_into_at(out, at, self.block.sources[j])
      first = false
    } else {
      xor_into_at(out, at, self.block.sources[j])
    }
  }
}

///|
/// 批量生成 `count` 个编码符号，序号从 `first_index` 起。
///
/// `first_index` 存在的意义：接收方在丢包后要「接着发」，序号不能重头开始 ——
/// 重复的 index 意味着重复的方程，对剥皮没有任何帮助。
pub fn Encoder::symbols(
  self : Encoder,
  first_index : Int32,
  count : Int32,
) -> Array[Symbol] {
  let out : Array[Symbol] = []
  for i = 0; i < count; i = i + 1 {
    out.push(self.symbol(first_index + i))
  }
  out
}

///|
/// **PLAN.md §5 规定的入口**：`encode_symbol(seed, index, sources) -> Bytes`。
///
/// 它每次重建分布与分组，因此是 O(K) 的；批量场景请用 `Encoder`。
/// 保留它是因为契约要求一个「只要给参数就能算」的纯函数 —— 测试与外部
/// 复核用例更愿意用这种形状。
///
/// 源符号长度不齐时抛 `SymbolLengthMismatch`；空源抛 `EmptySource`。
pub fn encode_symbol(
  seed : UInt64,
  index : Int32,
  sources : Array[Bytes],
) -> Bytes raise LtError {
  match SourceBlock::new(sources) {
    Err(e) => raise e
    Ok(block) =>
      // 用 PLAN 默认参数建分布（c=0.1, δ=0.5）
      match Encoder::new(block, seed, default_c(), default_delta()) {
        Err(e) => raise e
        Ok(enc) => enc.symbol(index).data
      }
  }
}

///|
/// 默认种子。**一个固定的常数，不是随机数**。
///
/// 理由：本项目的可复现性契约要求「不给出种子时行为也确定」。如果默认
/// 种子来自时钟，`ltcode encode` 两次运行会给出不同文件，README 里的每个
/// 数字都会变成「某次运行的结果」。这个值本身没有神秘含义，
/// 只是 splitmix64 的一个非零输入；有测试锁定它。
pub fn default_seed() -> UInt64 {
  0x4C54434F4445UL
}

///|
/// 默认的鲁棒孤波 `c`。取 0.1 是 LT 文献里的常见起点，本项目的实测曲线
/// 就是在这个值下跑出来的（README）。改动它会让 README 的数字失效，
/// 因此有测试锁定这个值。
pub fn default_c() -> Double {
  0.1
}

///|
/// 默认的 `δ`（目标解码失败概率上界）。同样被测试锁定。
pub fn default_delta() -> Double {
  0.5
}
