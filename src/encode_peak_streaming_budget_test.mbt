///|
/// LT-55：`pack_container_streaming` 的峰值口径（`encode_peak_bytes_streaming`）。
///
/// ## 为什么需要一条独立的公式
///
/// 峰值判据的价值全在**「拒绝发生在分配之前」**，所以它不能靠「跑一遍看
/// 看内存」。两条写路径的真实内存布局不同（3 份符号区 vs 1 份），因此必须
/// 各有一条判据；把「走哪条路径」与「用哪条判据」在类型层面绑成一对
/// （`check_encode_budget` / `check_encode_budget_streaming`），调用方拿不到
/// 「按 array 判据放行、却按 streaming 写」这种组合。
///
/// ## 实测（native release，`examples/payload.bin` = 4000 B，`--symbols 1`）
///
/// 方法：10 ms 粒度采样 + OS `PeakWorkingSetSize` 计数器，每档 5 次重复。
///
/// ```text
///   --count  10000   array 125.7 MiB   streaming  46.4 MiB   声明 38.2 MiB  1.21x
///   --count  40000   array 475.5 MiB   streaming 160.9 MiB   声明 152.8 MiB 1.05x
/// ```
///
/// 两档的 array/streaming 比值 2.71× / 2.95×，正是「3 份 → 1 份」去掉
/// 两份符号区。余下的 1.05–1.21 是进程基线（约 9 MiB）被摊薄的效果。
test "LT-55: streaming peak = payload + (K+1)·sl + 43 + 1 copy of the symbol area" {
  let payload : Int64 = 4000L
  let symbol_len : Int64 = 4000L
  let k : Int64 = 1L
  // 精确形状与数值锚点（count=10000：4000 + 8000 + 43 + 40,040,000）
  assert_eq(
    @src.encode_peak_bytes_streaming(payload, 10000L, symbol_len, k),
    40_052_043L,
  )
  // 同一输入下 array 版比 streaming 版**正好多两份符号区**
  assert_eq(
    @src.encode_peak_bytes(payload, 10000L, symbol_len, k),
    @src.encode_peak_bytes_streaming(payload, 10000L, symbol_len, k) +
    2L * 10000L * (4L + symbol_len),
  )
  // 固定项两版相同：零符号时只剩 payload + (K+1)·sl + 43
  assert_eq(
    @src.encode_peak_bytes_streaming(payload, 0L, symbol_len, k),
    @src.encode_peak_bytes(payload, 0L, symbol_len, k),
  )
  // count=40000 的声明值（实测 160.9 MiB）
  assert_eq(
    @src.encode_peak_bytes_streaming(payload, 40000L, symbol_len, k),
    160_172_043L,
  )
}

///|
/// LT-55：流式闸门把 `--count` 上限抬到 3 倍量级，且边界仍然精确。
///
/// `--symbols 1 --input <4000 B>` 这一族的两个上限（本机实测，`cmd_encode`
/// 的报错边界）：
///
/// ```text
///   array 路径（3 份）  max --count =   89388   （89389 被拒）
///   streaming 路径（1 份） max --count = 268164  （268165 被拒）
/// ```
///
/// 268164 / 89388 = 3.00 —— 「`--count` 可用上限小 3 倍」这条代价在结构改造
/// 之后消失了。这里锁的是**判据侧的边界**，CLI 侧的同一对数字由
/// `cmd/ltcode/encode_peak_bound_test.mbt` 锁。
test "LT-55: streaming budget boundary is exact and 3x the array ceiling" {
  let limit = 1_073_741_824L
  let payload : Int64 = 4000L
  let symbol_len : Int64 = 4000L
  let k : Int64 = 1L
  // 上限内的最大值放行
  @src.check_encode_budget_streaming(payload, 268_164L, symbol_len, k)
  // 再多一个符号：拒绝，且报的是流式判据那条名字
  let result = Ok(
    @src.check_encode_budget_streaming(payload, 268_165L, symbol_len, k),
  ) catch {
    e => Err(e)
  }
  match result {
    Ok(_) => abort("count = 268165 was accepted")
    Err(e) =>
      match e {
        @src.ResourceLimitExceeded(name, actual, lim) => {
          assert_eq(name, "encode_peak_bytes_streaming")
          assert_eq(actual, 1_073_744_703L)
          assert_eq(lim, limit)
        }
        other => abort("wrong error: \{@src.error_text(other)}")
      }
  }
  // array 判据在同一 count 上必须已经拒绝（3 份口径仍在生效）
  let arrayed = Ok(@src.check_encode_budget(payload, 268_164L, symbol_len, k)) catch {
    e => Err(e)
  }
  assert_true(arrayed is Err(_))
  // 抬高之后仍然不超过预算：这条是「放宽」而不是「取消」
  assert_true(
    @src.encode_peak_bytes_streaming(payload, 268_164L, symbol_len, k) <= limit,
  )
}

///|
/// LT-55：流式判据也吃同一套域校验（否则它就成了绕过闸门的侧门）。
test "LT-55: streaming budget rejects the same out-of-domain scalars" {
  for
    input in [
      (-1L, 1L, 1L, 1L), // payload_len < 0
      (0L, -1L, 1L, 1L), // count < 0
      (0L, 1L, 0L, 1L), // symbol_len < 1
      (0L, 1L, 1L, 0L), // K < 1
      (0L, 1L, 1L, 1_048_577L), // K 过 max_source_symbols
    ] {
    let result = Ok(
      @src.check_encode_budget_streaming(input.0, input.1, input.2, input.3),
    ) catch {
      e => Err(e)
    }
    assert_true(result is Err(_))
  }
}
