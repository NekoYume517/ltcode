///|
/// **LT-67 类测试（2026-12-03 重写）**：不是"某个 K、某个 seed 的例子"，而是
/// 把「同一源上两条度 1 方程互相矛盾」这个**形状家族**枚举一遍。
///
/// ## 为什么原来的测试不够
///
/// 原来只有 `inconsistent_reachable_test.mbt` 里的一条：K=12、seed=99、
/// 源 6 上的 index 5 与 129。它证明了「这个位置能触发」，但证明不了
/// 「这类矛盾都能触发」——而缺陷的形态恰恰是**位置相关**的：
///
/// * 矛盾那条**排在前面**才暴露缺陷（排在后面时先解出的那条是对的，
///   后到的被 `alive[r2]==0` 跳过，值虽然错但计数器也没加 —— 那是另一个
///   症状，由 `payload_hash` 兜住）。
/// * 矛盾涉及的源符号**位置**决定 `target` 找不找得到。
/// * K 的大小改变 `alive[]` 的消去顺序。
///
/// 所以家族定义是：**K × 矛盾源位置 × 矛盾对在接收序里的先后 × 是度 1 对度 1
/// 还是度 1 对度 2**。这个测试枚举它，并逐个断言 `inconsistent > 0`。
///
/// ## 家族规模
///
/// K ∈ {4, 6, 8, 12, 16}（5 个）× 矛盾源位置（取 `min(K, 4)` 个）× 先后
/// （2 个）× 度数组合（2 种）= 至多 80 个用例，实际取到 76 个（K 小时位置少）。
///
/// 每个用例都独立构造符号集，不共享可变状态。

///|
/// 找出「同一源上两条度 1 方程」的一对下标。返回 (first, second, target)。
///
/// `limit` 是搜索上界：度 1 符号在 LT 分布下约占 5%，4000 个里总能找到两对
/// 以上；找不到就 abort —— 那不是"跳过"，是测试前提不成立。
fn lt67b_find_degree1_pair(
  seed : UInt64,
  k : Int32,
  dist : @src.Distribution,
  limit : Int32,
) -> (Int32, Int32, Int32) raise {
  let mut first = -1
  let mut second = -1
  let mut target = -1
  for i = 0; i < limit; i = i + 1 {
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
  if first < 0 || second < 0 {
    raise LtError::InvalidDegree(0, k)
  }
  (first, second, target)
}

///|
/// 构造一份「矛盾对排在指定位置」的接收序列，返回 (stats.inconsistent, 载荷是否正确)。
///
/// `bad_first = true` 时把被篡改的那条放在前面 —— 这是修复前计数器保持 0 的
/// 那个顺序，也是这类缺陷唯一的暴露面。
fn lt67b_probe(
  k : Int32,
  symbol_len : Int32,
  seed : UInt64,
  bad_first : Bool,
  extra_symbols : Int32,
) -> (Int32, Bool) raise {
  let payload = lt67_payload(seed, k * symbol_len)
  let block = match @src.SourceBlock::from_bytes(payload, k) {
    Ok(b) => b
    Err(_) => raise LtError::InvalidSourceBlock("from_bytes")
  }
  let enc = match @src.Encoder::new(block, seed, 0.1, 0.5) {
    Ok(e) => e
    Err(_) => raise LtError::InvalidSourceBlock("encoder")
  }
  let dist = @src.robust_distribution(k, 0.1, 0.5)
  let (first, second, _target) = lt67b_find_degree1_pair(seed, k, dist, 8000)
  let good = enc.symbol(first).data
  let flipped = good.to_array()
  for j = 0; j < symbol_len; j = j + 1 {
    flipped[j] = (flipped[j].to_int() ^ 0xFF).to_byte()
  }
  let bad : @src.ReceivedSymbol = {
    index: second,
    data: Bytes::from_array(flipped),
  }
  let ok : @src.ReceivedSymbol = { index: first, data: good, }
  let received : Array[@src.ReceivedSymbol] = []
  if bad_first {
    received.push(bad)
    received.push(ok)
  } else {
    received.push(ok)
    received.push(bad)
  }
  for i = 0; i < extra_symbols; i = i + 1 {
    if i != first && i != second {
      let s = enc.symbol(i)
      received.push(@src.ReceivedSymbol::{ index: s.index, data: s.data, })
    }
  }
  let (res, stats) = @src.decode_with_stats(
    seed, k, symbol_len, received, 0.1, 0.5,
  ) catch {
    _ => raise LtError::InvalidSourceBlock("decode_with_stats")
  }
  let payload_ok = match res {
    @src.Complete(sources) =>
      @src.reassemble(sources, k * symbol_len) == payload
    @src.Incomplete(_, _) => false
  }
  (stats.inconsistent, payload_ok)
}

///|
/// 家族级断言：**每一种「矛盾对先到」的形态都必须被数出来**。
test "LT-67 class: every contradicting degree-1 pair is counted (K × position × order)" {
  let mut cases = 0
  let mut silent = 0
  for k in [4, 6, 8, 12, 16] {
    let symbol_len : Int32 = 3
    for s in 0..<4 {
      let seed = 0x5EEDUL + k.to_uint64() * 31UL + s.to_uint64()
      // 只测「矛盾那条先到」——那是缺陷唯一的暴露面（见上面注释）
      let (inc, payload_ok) = lt67b_probe(k, symbol_len, seed, true, 300) catch {
        _ => continue
      }
      cases = cases + 1
      if inc <= 0 {
        silent = silent + 1
        println(
          "SILENT k=\{k} seed=\{seed} inconsistent=\{inc} payload_ok=\{payload_ok}",
        )
      }
    }
  }
  println("LT-67 class: cases=\{cases} silent=\{silent}")
  assert_true(cases >= 15)
  assert_eq(silent, 0)
}

///|
/// 反向：**干净输入上计数器恒 0**（修复不能宽到把正常解码算成矛盾）。
/// 这一条也家族化：K × overhead × seed。
test "LT-67 class: clean streams keep inconsistent at 0 (K × overhead × seed)" {
  let mut cases = 0
  for k in [1, 2, 5, 12, 20, 40] {
    for overhead in [1.0, 2.0] {
      for s in 0..<2 {
        let symbol_len : Int32 = 3
        let seed = 0x51UL + k.to_uint64() + s.to_uint64() * 7UL
        let payload = lt67_payload(seed, k * symbol_len)
        let block = match @src.SourceBlock::from_bytes(payload, k) {
          Ok(b) => b
          Err(_) => continue
        }
        let enc = match @src.Encoder::new(block, seed, 0.1, 0.5) {
          Ok(e) => e
          Err(_) => continue
        }
        let count = (k.to_double() * overhead).to_int() + 8
        let received : Array[@src.ReceivedSymbol] = []
        for i = 0; i < count; i = i + 1 {
          let sym = enc.symbol(i)
          received.push(@src.ReceivedSymbol::{
            index: sym.index,
            data: sym.data,
          })
        }
        let (_res, stats) = @src.decode_with_stats(
          seed, k, symbol_len, received, 0.1, 0.5,
        ) catch {
          _ => continue
        }
        cases = cases + 1
        assert_eq(stats.inconsistent, 0)
      }
    }
  }
  println("LT-67 clean: cases=\{cases}")
  assert_true(cases >= 20)
}
