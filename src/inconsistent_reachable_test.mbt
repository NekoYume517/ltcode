///|
/// LT-67（2026-12-03 审计）：**`DecodeStats.inconsistent` 对它唯一被文档化的
/// 场景恒为 0 —— 那个计数器是死的。**
///
/// ## 现象
///
/// `API.md:315` 把字段写成「收到的符号互相矛盾时为非 0」，`decoder.mbt:96-107`
/// 的注释也说它「原本是为了抓住 §5b 那个『被篡改的数据报成功』的缺陷」。
/// 而 `inconsistent_test.mbt` 的证明（LT-I）只证明了 `target < 0` 那个分支
/// 不可达 —— **那个证明是对的，但它证明的不是这件事**。
///
/// 真正的矛盾形态是：**同一个源符号上有两条度 1 的方程，值不同**。此时
/// `target` 永远找得到（`alive[r] == 1` 时 `rem[r]` 里必有一个未解出的源），
/// 于是计数器一次都不加；后到的那条方程在消去循环里被
/// `alive[r2] == 0 → continue` 静默跳过，**两条方程从未被比对过**。
///
/// ## 实测（修复前）
///
/// K=12、symbol_len=4、seed=99：源 6 上有两条度 1 方程（index 5 与 index 129）。
/// 把**错的那条放在前面**，`decode_with_stats` 返回：
///
/// ```text
/// Complete  payload_match=false  inconsistent=0
/// ```
///
/// 即：一个被明确文档化为「矛盾计数器」的字段，在真正的矛盾上保持 0，
/// 同时解码器报 `Complete` 且载荷错误。容器路径（`decode_verified`）靠
/// `payload_hash` 抓住了它 —— 但**库用户拿到的 `DecodeStats` 是错的**，
/// 而 `docs/implementation.md` 用它做论证。
///
/// ## 判据
///
/// 1. 两条互相矛盾的度 1 方程 → `inconsistent > 0`（无论哪条先到）。
/// 2. 干净输入 → 仍然恒为 0（`inconsistent_test.mbt` 的 6 种形态不许变红）。
test "LT-67: two contradicting degree-1 equations must be counted, not silently dropped" {
  let k : Int32 = 12
  let symbol_len : Int32 = 4
  let seed : UInt64 = 99UL
  let payload = lt67_payload(seed, k * symbol_len)
  let block = match @src.SourceBlock::from_bytes(payload, k) {
    Ok(b) => b
    Err(_) => abort("from_bytes")
  }
  let enc = match @src.Encoder::new(block, seed, 0.1, 0.5) {
    Ok(e) => e
    Err(_) => abort("encoder")
  }
  let dist = @src.robust_distribution(k, 0.1, 0.5) catch { _ => abort("dist") }
  // 找出同一个源上的两条度 1 方程
  let mut first = -1
  let mut second = -1
  let mut target = -1
  for i = 0; i < 4000; i = i + 1 {
    let sub = @src.subset_for(seed, i, k, dist)
    if sub.length() == 1 {
      if first < 0 {
        first = i
        target = sub[0]
      } else if sub[0] == target {
        second = i
        break
      }
    }
  }
  assert_true(first >= 0 && second >= 0)
  // 第二条方程的数据被改掉（同一个源、不同的值）
  let good = enc.symbol(first).data
  let flipped = good.to_array()
  for j = 0; j < symbol_len; j = j + 1 {
    flipped[j] = (flipped[j].to_int() ^ 0xFF).to_byte()
  }
  // 关键：矛盾的那条**先到**（修复前正是这个顺序让计数器保持 0）
  let received : Array[@src.ReceivedSymbol] = []
  received.push(@src.ReceivedSymbol::{
    index: second,
    data: Bytes::from_array(flipped),
  })
  received.push(@src.ReceivedSymbol::{ index: first, data: good, })
  for i = 0; i < 200; i = i + 1 {
    if i != first && i != second {
      let s = enc.symbol(i)
      received.push(@src.ReceivedSymbol::{ index: s.index, data: s.data, })
    }
  }
  let (_res, stats) = @src.decode_with_stats(
    seed, k, symbol_len, received, 0.1, 0.5,
  ) catch {
    e => abort("decode_with_stats: \{@src.error_text(e)}")
  }
  // 修复前这里是 0 —— 矛盾被静默丢弃
  inspect(stats.inconsistent > 0, content="true")
}

///|
/// 反向保护：**干净输入上 `inconsistent` 必须仍然是 0**。
///
/// 修复的判据不能宽到把正常解码也算成矛盾。这里用两种参数组合 × 两种
/// overhead，逐点断言 0。
test "LT-67: clean streams keep inconsistent at 0" {
  for k in [1, 2, 5, 12, 20, 40] {
    for overhead in [1.0, 2.0] {
      let symbol_len : Int32 = 3
      let seed : UInt64 = 0x51UL + k.to_uint64()
      let payload = lt67_payload(seed, k * symbol_len)
      let block = match @src.SourceBlock::from_bytes(payload, k) {
        Ok(b) => b
        Err(_) => abort("from_bytes")
      }
      let enc = match @src.Encoder::new(block, seed, 0.1, 0.5) {
        Ok(e) => e
        Err(_) => abort("encoder")
      }
      let count = @src.received_count(k, overhead)
      let received : Array[@src.ReceivedSymbol] = []
      for i = 0; i < count; i = i + 1 {
        let s = enc.symbol(i)
        received.push(@src.ReceivedSymbol::{ index: s.index, data: s.data, })
      }
      let (_res, stats) = @src.decode_with_stats(
        seed, k, symbol_len, received, 0.1, 0.5,
      ) catch {
        e => abort("decode_with_stats: \{@src.error_text(e)}")
      }
      assert_eq(stats.inconsistent, 0)
    }
  }
}

///|
/// 确定性载荷夹具（与 `decoder_test.mbt` 的 `rand_bytes` 同构，独立命名
/// 以免跨文件重名）。
fn lt67_payload(seed : UInt64, len : Int32) -> Bytes {
  let rng = @src.Ltrng::new(seed)
  let out : FixedArray[Byte] = FixedArray::make(len, b'\x00')
  for i = 0; i < len; i = i + 1 {
    out[i] = rng.next_below(256).to_byte()
  }
  Bytes::from_array(out)
}
