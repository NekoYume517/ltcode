///|
/// LT45：`subset_slots` 的单调性**只在小 K 成立** —— 31.8 遗留的边界。
///
/// ## 现象（修复前，无测试覆盖）
///
/// `decode_cost_shape_test.mbt` 的 LT44-d 锁的是
/// `K ∈ {50, 150, 300}`、`n = 300` 时 `subset_slots` 单调增。31.8 记下
/// 「`subset_slots` 单调性只在 `K ≤ 1200` 实测过，未跑到 `K=1M`」。
///
/// 本轮把曲线补到大 K（`n = 4000` 固定、`K` 从 256 到 65536，整数计数器）：
///
/// ```text
///   K      n      subset_slots   每符号度数   理论 E[d]
///   256    4000     33109          8.277       7.895
///   512    4000     38916          9.729       9.068
///   1024   4000     45480         11.370      10.263
///   4096   4000     60980         15.245      12.888
///   65536  4000     88039         22.010      18.031
/// ```
///
/// **每符号度数随 K 单调增**（8.28 → 22.01），但**显著高于**理论 `E[d]`
/// （22.01 vs 18.03，偏 22%）。根因是 `robust_tau` 的尾部：`d > 1000`
/// 只占 0.093% 的质量却贡献 3.96 的期望度数，`d > 5000` 占 0.0175% 贡献
/// 2.43。**一个 `u ≈ 0.99992` 的样本就命中 `d = 9753`，单条把 2000 样本的
/// 均值从 15.13 抬到 24.46。** 所以有限样本的均值估计对尾部分位数极敏感。
///
/// ## 判据
///
/// 1. **理论 `E[d]` 必须单调增**（这条是分布的数学性质，与采样无关）。
/// 2. **小 K 段的实测 `subset_slots` 必须单调增**（LT44-d 已锁，这条加宽到
///    `K` 到 4096，仍全部 `K ≤ n`）。
/// 3. **`subset_slots / E[d]` 不许系统性偏离 1 太多** —— 这个比值**必须按种子
///    集合判**（2026-11-29 §33.5 第 5 条）：固定种子实测偏到 **1.22**，但那是
///    单条样本的运气，不是分布的性质。同规模换 12 个种子：均值只偏 **1.06**，
///    单个种子从 **0.78** 到 **1.54** 都有。详见下面 `LT45-b` 的实测表。
///    所以单种子断言「必须高于 E[d]」是**假契约** —— 它拦不住任何真实回归，
///    只会让下一个改 K 的人以为分布坏了。
test "LT45: theoretical Ed grows monotonically with K, including large K" {
  let ks : Array[Int32] = [
    256, 512, 1024, 2048, 4096, 8192, 65536, 262144, 1048576,
  ]
  let mut prev = 0.0
  for k in ks {
    let dist = @src.robust_distribution(
      k,
      @src.default_c(),
      @src.default_delta(),
    ) catch {
      e => abort("K=\{k} distribution failed: \{@src.error_text(e)}")
    }
    let ed = dist.expected_degree()
    // 期望度数必须严格递增，而且每个点都要落在合理域里
    assert_true(ed > prev)
    assert_true(ed >= 1.0 && ed <= k.to_double())
    prev = ed
  }
}

///|
/// LT45：`expected_degree` 的**精确值**锁（防「差一变异」）。
///
/// 上一条只断言严格递增。把 `expected_degree` 的循环从 `d <= self.k`
/// 改成 `d < self.k`（丢掉最后一项 `k·pmf(k)`）**不改变单调性** ——
/// 变异实测：209 条全绿，一条都没抓住。这正是 LT41-B 的教训
/// 「断言必须点名那个数字」。
///
/// 这里点名 `K = 65536` 的期望度数：`18.03119207906007`。丢掉
/// `65536 · pmf(65536)` 这一项会让它降到 `18.0311920790600` 以下
/// （`pmf(65536) ≈ 1.2e-8`，贡献 `≈ 7.9e-4`），远超下面的容差。
test "LT45: expected_degree has an exact pinned value (catches the d<k off-by-one)" {
  let k : Int32 = 65536
  let dist = @src.robust_distribution(k, @src.default_c(), @src.default_delta()) catch {
    e => abort("distribution failed: \{@src.error_text(e)}")
  }
  let ed = dist.expected_degree()
  // 数值锚点：本轮实测（moonc v1.0.0-rc1，native release）
  let want = 18.03119207906007
  let delta = ed - want
  assert_true(delta < 0.000000000001 && delta > -0.000000000001)
  // 再点名 K=1024 与 K=2 两个更小的锚点，任何一处差一都会红
  let d1024 = @src.robust_distribution(
    1024,
    @src.default_c(),
    @src.default_delta(),
  ) catch {
    e => abort("K=1024 failed: \{@src.error_text(e)}")
  }
  let e1024 = d1024.expected_degree()
  let dd = e1024 - 10.263176238544114
  assert_true(dd < 0.000000000001 && dd > -0.000000000001)
  let d2 = @src.robust_distribution(2, @src.default_c(), @src.default_delta()) catch {
    e => abort("K=2 failed: \{@src.error_text(e)}")
  }
  let e2 = d2.expected_degree()
  let ddd = e2 - 1.4786350250197022
  assert_true(ddd < 0.000000000001 && ddd > -0.000000000001)
}

///|
/// `n` 个「下标 i、载荷 1 字节」的接收符号。
fn lt45_syms(n : Int32) -> Array[@src.ReceivedSymbol] {
  let syms : Array[@src.ReceivedSymbol] = []
  for i in 0..<n {
    syms.push(@src.ReceivedSymbol::{
      index: i,
      data: Bytes::from_array([b'\x01']),
    })
  }
  syms
}

///|
/// 用给定种子在 `K`/`n` 上跑一遍解码，返回 `subset_slots`。
fn lt45_slots(seed : UInt64, k : Int32, n : Int32) -> Int32 {
  let stats = try {
    let (_, s) = @src.decode_with_stats(
      seed,
      k,
      1,
      lt45_syms(n),
      @src.default_c(),
      @src.default_delta(),
    )
    s
  } catch {
    e => abort("K=\{k} n=\{n} seed=\{seed} failed: \{@src.error_text(e)}")
  }
  stats.subset_slots
}

///|
/// 大 K 小 n 的**确定性回归钉**（`K = 65536`、`n = 4000`、固定种子）。
///
/// 2026-11-29 前这条写的是「实测必须严格高于数学期望 `E[d]`，但不超过 1.5 倍」，
/// 并把这当作**重尾的证据**。查过方差之后那两条都是假的：
///
/// ```text
///   种子             subset_slots   per_symbol   per_symbol / E[d]
///   0x4C54434F4445      88039         22.010          1.221   ← 旧断言只见过这个
///   12 个种子的均值     76107         19.027          1.055
///   12 个种子的最小      55953        13.988          0.776
///   12 个种子的最大     111163        27.791          1.541   ← 已经越过 1.5 倍上界
/// ```
///
/// 即：**单种子既可能低于 `E[d]`、也可能超过 1.5 倍**，那两条判据只是这颗种子
/// 恰好落在区间里。所以这里改成两件事分开：
///
/// * 本条只钉**确定性**：同一个种子必须永远给出同一个整数。它不是分布性质的
///   证据，是回归钉——分布或解码器一变，这个数就变。
/// * 分布性质交给下一条 `LT45-b`，按**种子集合**判。
///
/// `E[d]` 在这里仍然算出来并用上：钉住的那个比值 1.221 是回归钉的一部分，
/// 如果分布改了（`E[d]` 变了）而 `subset_slots` 没变，比值会立刻偏离。
test "LT45: 固定种子在 K=65536 上的 subset_slots 是确定性回归钉" {
  let k : Int32 = 65536
  let n : Int32 = 4000
  let dist = @src.robust_distribution(k, @src.default_c(), @src.default_delta()) catch {
    e => abort("distribution failed: \{@src.error_text(e)}")
  }
  let theory = dist.expected_degree()
  let slots = lt45_slots(0x4C54434F4445UL, k, n)
  // 确定性整数：换机器、换后端都必须一样（三个后端各跑一遍是 CI 的事）。
  assert_eq(slots, 88039)
  // 同一个数对 E[d] 的比值 —— 分布一改就会偏离 1.221。
  let ratio = slots.to_double() / n.to_double() / theory
  assert_true(ratio > 1.20 && ratio < 1.24)
}

///|
/// **LT45-b（2026-11-29，§33.5 第 5 条落地）**：大 K 小 n 的判据必须按**种子
/// 集合**，不能按单个种子。
///
/// ## 为什么必须这样
///
/// 上一轮遗留的原话是「`subset_slots` 在大 K 小 n 下方差极大（sd=252.85 @
/// K=65536）—— 下一轮再加此类断言**必须先算方差**；本轮没有写『大 K 小 n 必须
/// 不单调』的锁，因为那容易写成假契约。」本轮把方差算出来了，`sd` 比记录里那个
/// 数大得多（记录的那个量纲不明，这里给全定义域）：
///
/// ```text
///   K       n      种子数   均值      标准差    变异系数   最小/均值  最大/均值
///   256     4000   10       31945     1093      3.4%       —
///   4096    4000   10       52258     4725      9.0%       —
///   65536   4000   12       76107    17779     23.4%       0.78×      1.54×（对 E[d]）
/// ```
///
/// 变异系数随 K 增长（3.4% → 9.0% → 23.4%），原因是 `robust_tau` 的重尾：一条
/// `d ≈ 10^4` 的样本就能显著抬高 4000 个符号的均值。所以：
///
/// * **不能**断言「每个种子上 `per_symbol > E[d]`」（实测有种子到 0.78×）；
/// * **不能**断言「每个种子上 `per_symbol < 1.5·E[d]`」（实测有种子到 1.54×）；
/// * **可以**断言集合层面的两件事：均值贴住 `E[d]`（实测 1.06 倍），以及
///   分布**确实跨过** `E[d]` 两侧（跨度非零）。
///
/// 最后一条是这条测试的核心判据：它把「单个种子说明不了问题」写成可执行的
/// 事实。若哪天有人把尾部裁掉让每个种子都贴住 `E[d]`，跨度会缩到 0，这条红。
test "LT45-b: 大 K 小 n 必须按种子集合判（单种子判据是假契约）" {
  let k : Int32 = 65536
  let n : Int32 = 4000
  let dist = @src.robust_distribution(k, @src.default_c(), @src.default_delta()) catch {
    e => abort("distribution failed: \{@src.error_text(e)}")
  }
  let theory = dist.expected_degree()
  // 12 个种子（7919 的整数倍，互不相关）。全测试约 2 秒。
  let seeds : Array[UInt64] = [
    7919UL, 15838UL, 23757UL, 31676UL, 39595UL, 47514UL, 55433UL, 63352UL, 71271UL,
    79190UL, 87109UL, 95028UL,
  ]
  let vals : Array[Int32] = []
  let mut sum = 0.0
  for s in seeds {
    let v = lt45_slots(s, k, n)
    vals.push(v)
    sum = sum + v.to_double()
  }
  let mean = sum / seeds.length().to_double()
  let per = mean / n.to_double()
  let mean_ratio = per / theory
  let mut lo = vals[0]
  let mut hi = vals[0]
  for v in vals {
    if v < lo {
      lo = v
    }
    if v > hi {
      hi = v
    }
  }
  let lo_ratio = lo.to_double() / n.to_double() / theory
  let hi_ratio = hi.to_double() / n.to_double() / theory
  // 1. 集合均值贴住理论值：实测 1.055。band 给到 ±25%，够宽以吃掉 12 个种子的
  //    抽样误差（均值的标准误约 5%），又窄到能抓住「尾部被裁」或「尾部爆炸」。
  assert_true(mean_ratio > 0.80 && mean_ratio < 1.30)
  // 2. 分布跨过 E[d] 两侧 —— 这条就是「单种子判据不成立」的可执行版本。
  assert_true(lo_ratio < 1.0)
  assert_true(hi_ratio > 1.0)
  // 3. 跨度非平凡：实测 1.541 − 0.776 = 0.765。裁掉尾部会让它塌向 0。
  let spread = hi_ratio - lo_ratio
  assert_true(spread > 0.40)
  // 4. 但也不能失控：整段超过 3 倍 E[d] 说明 tau 的尾部质量已经不能用。
  assert_true(spread < 3.0)
}

///|
/// LT45：把 31.8 的「未跑过」变成**已跑过的曲线**，并把小 K 段的单调性
/// 加宽锁定（LT44-d 只在 K ≤ 300 上锁过，这里到 4096）。
test "LT45: subset_slots stays monotone across K up to n" {
  let n : Int32 = 4000
  let ks : Array[Int32] = [256, 512, 1024, 2048, 4096]
  let mut prev = 0
  for k in ks {
    let syms : Array[@src.ReceivedSymbol] = []
    for i in 0..<n {
      syms.push(@src.ReceivedSymbol::{
        index: i,
        data: Bytes::from_array([b'\x01']),
      })
    }
    let stats = try {
      let (_, s) = @src.decode_with_stats(
        0x4C54434F4445UL,
        k,
        1,
        syms,
        @src.default_c(),
        @src.default_delta(),
      )
      s
    } catch {
      e => abort("K=\{k} decode failed: \{@src.error_text(e)}")
    }
    // 每个 K 都必须单调增（K ≤ n，尾部噪声被 K 本身限制住）
    assert_true(stats.subset_slots > prev)
    prev = stats.subset_slots
  }
}
