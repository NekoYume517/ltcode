///|
/// LT30（2026-11-21 审计）：`encode` 的预算轴必须是**峰值工作集**，
/// 不能只是容器字节。
///
/// 修复前 `encode` 只调 `container_bytes_bound_msg(count, symbol_len)`，
/// 于是 `--count 0` 把这条轴钉死在 43 字节：`encode --count 0 --input
/// <1.1 GiB>` 一路放行，实测峰值 RSS 2219.5 MiB、写出 43 字节的头，
/// 而这个头**永远读不回来**（一个符号都没有）。同一族最强的一档是
/// `--symbols 1 --count 2` 加 500 MiB 输入：容器 1,048,576,051 字节
/// 「合法」，峰值 4009.2 MiB。
///
/// **LT47（2026-11-27）把公式改成 3 份符号区**：旧式子
/// `payload + 43 + count × (4 + symbol_len)` 只数了一份符号区，而
/// `Encoder::symbol` 同时活着 `work: FixedArray[Byte]`、`Bytes::from_array`
/// 的副本与 `pack_container` 的 `out`。实测比值 3.06–3.11。
///
/// **LT55（2026-11-29）又补了源块一份**：`SourceBlock::from_bytes` 的
/// `sources`（≈ payload）与切块工作区也和 payload 同时活着，实测
/// `--symbols 1000000 --count 1` 加 700 MiB 输入峰值 1459.6 MiB，而旧式子
/// 只声明 667.6 MiB。
///
/// **LT-56（2026-11-29）按写路径分档**：`count ∈ [1, 4096]` 时末尾要试解、
/// 符号实体得物化，按 3 份口径；其余走流式写路径，按 1 份口径。下面这些都
/// 是**新公式下的精确值**，不是「把闸门放宽到能过」。
///
/// 断言只用标量跑：守卫的判据全在 Int64 算术里，不需要真造 GB 级输入。
test "LT30/LT47/LT55: --count 0 does not bypass the encode budget" {
  // K=100 → symbol_len = ceil(1.1 GiB / 100)；count=0 走流式档（1 份）
  let msg = @ltcode.encode_peak_bound_msg(1_153_433_600, 0, 11_534_336, 100)
  inspect(
    msg,
    content="--payload 1153433600 with --symbols 100 --count 0 and symbol_len=11534336 needs 2318401579 bytes of working set (payload + (K + 1) x symbol_len + 43 + count x (4 + symbol_len)), above the limit of 1073741824; encode a smaller payload, lower --count, or raise --symbols so that each symbol is shorter",
  )
  // 文档里那条 43 字节的 `--count 0`（4000 字节 payload）必须继续放行。
  inspect(@ltcode.encode_peak_bound_msg(4000, 0, 40, 100), content="")
}

///|
/// 500 MiB payload + `--symbols 1 --count 2`：容器字节合法（1,048,576,051
/// < 1 GiB），峰值却不合法 —— 这正是修复前放行的最强一档。
test "LT30: --symbols 1 --count 2 on a 500 MiB payload is rejected by the peak axis" {
  assert_true(
    !@ltcode.encode_peak_bound_msg(524_288_000, 2, 524_288_000, 1).is_empty(),
  )
  // 同样的参数配小 payload（K=1 → symbol_len = payload）必须放行。
  inspect(@ltcode.encode_peak_bound_msg(13_243, 2, 13_243, 1), content="")
  // 默认 count（ceil(1.5K)+1）配 500 MiB 也不再是漏网的：容器 1.57 GB。
  assert_true(
    !@ltcode.encode_peak_bound_msg(524_288_000, 3, 524_288_000, 1).is_empty(),
  )
}

///|
/// 双向核：README / DEMO 里每一条 `encode` 命令的 `(payload, K, count,
/// symbol_len)` 代进去都必须是空串（守卫不许误伤文档用法）。
test "LT30: every documented encode command fits the peak budget" {
  // README §用法 1：--symbols 100 --count 300
  inspect(@ltcode.encode_peak_bound_msg(4000, 300, 40, 100), content="")
  // README §用法 2（tight）：--symbols 100 --count 100
  inspect(@ltcode.encode_peak_bound_msg(4000, 100, 40, 100), content="")
  // 小 K 表：K=2 → count 4 / symbol_len 2000
  inspect(@ltcode.encode_peak_bound_msg(4000, 4, 2000, 2), content="")
  // 小 K 表：K=4 → count 7 / symbol_len 1000
  inspect(@ltcode.encode_peak_bound_msg(4000, 7, 1000, 4), content="")
  // 小 K 表：K=10 → count 16 / symbol_len 400
  inspect(@ltcode.encode_peak_bound_msg(4000, 16, 400, 10), content="")
  // 小 K 表：K=100 → count 151 / symbol_len 40
  inspect(@ltcode.encode_peak_bound_msg(4000, 151, 40, 100), content="")
}

///|
/// 边界双向：峰值**恰好** 1 GiB 放行，超 1 字节必拒。
///
/// 公式是 `payload + (K+1) × symbol_len + 43 + copies × count × (4 +
/// symbol_len)`：`K=1, count=1, symbol_len=1` 时固定项 `2 × 1`、符号区
/// `3 × 5 = 15`（count=1 落在验算档），所以 `payload = limit - 43 - 2 - 15`
/// 恰好命中上限。
test "LT30/LT47/LT55: peak budget boundary is bidirectional" {
  let limit = 1_073_741_824L
  let exact = limit - 43L - 2L - 15L
  assert_eq(@lib.encode_peak_bytes(exact, 1L, 1L, 1L), limit)
  inspect(@ltcode.encode_peak_bound_msg(exact.to_int(), 1, 1, 1), content="")
  assert_eq(@lib.encode_peak_bytes(exact + 1L, 1L, 1L, 1L), limit + 1L)
  assert_true(
    !@ltcode.encode_peak_bound_msg((exact + 1L).to_int(), 1, 1, 1).is_empty(),
  )
}

///|
/// LT-56：`--count` 的可用上限按写路径分档，流式档是原来的 3 倍。
///
/// 同一输入（`examples/payload.bin` = 4000 B、`--symbols 1` → `symbol_len =
/// 4000`）在本机的两个上限（都是实测的报错边界）：
///
/// ```text
///   count ∈ [1, 4096]      3 份口径   上限 89388  （但 4096 < 89388，这一档从不受限）
///   count > 4096 或 = 0    1 份口径   上限 268164 （268165 被拒）
/// ```
///
/// 也就是说 4 KB 输入下 `--count` 的**可用**上限从 89388 抬到 268164
/// （3.00 倍）—— §34.3 里「代价是 `--count` 可用上限小 3 倍」那一条消除。
test "LT-56: --count ceiling is 3x higher on the streaming path" {
  // 流式档：LT47 的闸门会拒掉 100000，现在放行。
  inspect(@ltcode.encode_peak_bound_msg(4000, 100_000, 4000, 1), content="")
  inspect(@ltcode.encode_peak_bound_msg(4000, 268_164, 4000, 1), content="")
  assert_true(!@ltcode.encode_peak_bound_msg(4000, 268_165, 4000, 1).is_empty())
  // 分档不是「一律放宽」：`count ∈ [1, 4096]` 仍按 3 份口径。
  // 8 MiB payload、K=1（symbol_len = 8 MiB）、count=42：array 判据 1.08 GB
  // 越线，而单看流式判据只要 377 MB —— 这里必须仍按 array 拒。
  assert_true(
    !@ltcode.encode_peak_bound_msg(8_388_608, 42, 8_388_608, 1).is_empty(),
  )
  // 同一条 payload 换到流式档（count=4097）同样拒（34 GB 级）：
  // 放宽的是**倍数**，不是上限。
  assert_true(
    !@ltcode.encode_peak_bound_msg(8_388_608, 4097, 8_388_608, 1).is_empty(),
  )
}
