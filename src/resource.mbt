///|
/// LTC2 容器固定头部：magic 4 + version/c/delta 3 + K/seed/symbol_len/
/// payload_len/payload_hash/count 36。
pub const CONTAINER_HEADER_BYTES : Int64 = 43L

///|
/// 容器完整文件（头部与符号区合计）的既有上限：1 GiB。
pub const MAX_CONTAINER_BYTES : Int64 = 1_073_741_824L

///|
/// Array/FixedArray 的公开索引与长度域，以及 CSR rev 的可表示上限。
pub const MAX_ARRAY_LENGTH : Int64 = 2_147_483_647L

///|
fn check_nonnegative_int32(
  name : String,
  value : Int64,
  minimum : Int64,
) -> Unit raise LtError {
  if value < minimum || value > MAX_ARRAY_LENGTH {
    raise LtError::ResourceLimitExceeded(name, value, MAX_ARRAY_LENGTH)
  }
}

///|
/// `count × (4 + symbol_len)`，只含符号区，不含 43 字节头。
///
/// 两个乘数先约束到非负 Int32 域，因此乘积最多 `(2^31-1)×(2^31+3)`，
/// 仍远小于 Int64 上限；这里不会先回绕再检查。
pub fn container_body_bytes(
  count : Int64,
  symbol_len : Int64,
) -> Int64 raise LtError {
  check_nonnegative_int32("count", count, 0L)
  check_nonnegative_int32("symbol_len", symbol_len, 1L)
  count * (4L + symbol_len)
}

///|
/// 完整 LTC2 文件字节数：`43 + count × (4 + symbol_len)`。
pub fn container_file_bytes(
  count : Int64,
  symbol_len : Int64,
) -> Int64 raise LtError {
  CONTAINER_HEADER_BYTES + container_body_bytes(count, symbol_len)
}

///|
/// 读写共用的完整容器体积闸门。调用方必须在分配、读符号体或写盘前调用。
pub fn check_container_budget(
  count : Int64,
  symbol_len : Int64,
) -> Unit raise LtError {
  let size = container_file_bytes(count, symbol_len)
  if size > MAX_CONTAINER_BYTES {
    raise LtError::ResourceLimitExceeded(
      "container_bytes",
      size,
      MAX_CONTAINER_BYTES,
    )
  }
}

///|
/// 源块字节数 `K × symbol_len`：`SourceBlock::from_bytes` 切块后 `sources`
/// 的总长度。
///
/// 它是**第二份 payload**：切块把输入拷进 K 个等长源符号，总和
/// `∈ [payload, payload + K)`，与输入同时活着。LT-55 之前
/// `encode_peak_bytes` 只数了输入那一份，于是「大 payload + 小 count」
/// 这一族被系统性低估（见 `encode_peak_bytes` 的文档）。
pub fn source_block_bytes(k : Int64, symbol_len : Int64) -> Int64 raise LtError {
  check_nonnegative_int32("k", k, 1L)
  check_nonnegative_int32("symbol_len", symbol_len, 1L)
  // K 的真实域由 `SourceBlock` 给定：`from_bytes` / `validate_source_block`
  // 都拒绝 `K > max_source_symbols()`。手工 `SourceBlock` 也过不去，所以这里
  // 同域拒绝 —— 否则一个手滑传进来的 `K = 1e9` 会把峰值算成一团没有意义的数。
  let max_k = max_source_symbols().to_int64()
  if k > max_k {
    raise LtError::ResourceLimitExceeded("k", k, max_k)
  }
  // 两个乘数都被上式约束到 `[1, 2^31-1]`，乘积 ≤ 4.61e18 < Int64 上限。
  k * symbol_len
}

///|
/// 编码一次调用的峰值工作集，`body_copies` = 符号区同时活着的**份数**。
///
/// 逐项（LT-55 校准，native release 实测见下面两个公开函数的文档）：
///
/// ```text
///   payload_len                  输入文件（`cmd_encode` 里 `data` 全程活着）
///   (K + 1) × symbol_len         源符号区一份 + `from_bytes` 的 work 工作区
///   CONTAINER_HEADER_BYTES       43 字节头（`out` 的一部分，单独列出）
///   body_copies × body           work/出参/容器 … 视路径而定
///   body = count × (4 + symbol_len)
/// ```
///
/// **溢出**：`body` 的上界是 `(2^31-1) × (2^31+3) ≈ 4.61e18`，乘以 3 是
/// 1.38e19 —— **超过 Int64 上限（9.22e18）**。LT-55 之前这里直接
/// `3L * body`，两个乘数同时取 Int32 上限时会回绕成负数，于是
/// 「峰值越大越容易通过闸门」。现在先算「还能乘多少份」再乘，越界就报
/// `ResourceLimitExceeded`，不做饱和近似（饱和会让判据静默失真）。
fn encode_footprint(
  payload_len : Int64,
  count : Int64,
  symbol_len : Int64,
  k : Int64,
  body_copies : Int64,
) -> Int64 raise LtError {
  check_nonnegative_int32("payload_len", payload_len, 0L)
  let sources = source_block_bytes(k, symbol_len)
  let body = container_body_bytes(count, symbol_len)
  // 固定项：payload + 源符号区 + work 工作区 + 43 字节头。各项都 ≤ 4.61e18
  // 位宽内的量，加完最多 ~9.3e18 —— 逼近但不超过 Int64 上限？不，`sources`
  // 与 `payload_len` 不可能同时接近上限（payload ≤ 2^31-1），所以固定项
  // ≤ 4.61e18 + 2^52，安全。
  let fixed = payload_len + sources + symbol_len + CONTAINER_HEADER_BYTES
  let long_max = 9_223_372_036_854_775_807L
  if fixed > long_max {
    raise LtError::ResourceLimitExceeded("encode_peak_bytes", fixed, long_max)
  }
  // 「还能乘几份」用除法算，避免先乘再检查。
  let room = (long_max - fixed) / body_copies
  if body > room {
    raise LtError::ResourceLimitExceeded("encode_peak_bytes", body, room)
  }
  fixed + body_copies * body
}

///|
/// `encode` / `pack_container` 一次调用的**峰值工作集**。
///
/// LT30（2026-11-21 审计）：容器字节不是峰值。同一次调用里同时活着
/// payload（输入文件）、源符号区（`SourceBlock` 切块）、每个符号的 body
/// （`Encoder::symbols` 的产物）与最终容器（`pack_container` 的 `out`），
/// 于是实测 `--symbols 1 --count 2` 加 500 MiB 输入给出**合法**容器
/// 1,048,576,051 字节、峰值 4009.2 MiB。
///
/// LT47（2026-11-27 审计）：上面那句话是对的，但**公式没有兑现它**。
/// 旧式子是 `payload + 43 + count × (4 + symbol_len)` —— 只数了**一份**
/// 符号区。实测（PSAPI `GetProcessMemoryInfo`，native release，
/// `examples/payload.bin` = 4000 B，`--symbols 1`）：
///
/// ```text
///   --count   10000   peak  125.7 MiB   当时声明  38.2 MiB   3.29x
///   --count   40000   peak  475.6 MiB   当时声明 152.7 MiB   3.11x
///   --count  100000   peak 1174.7 MiB   当时声明 381.9 MiB   3.08x
///   --count  268137   peak 3134.0 MiB   当时声明 1023.9 MiB  3.06x
/// ```
///
/// ⚠️ 这四行是 **LT47 之前**（1 倍公式）的实测。「当时声明」是那个已经不
/// 存在的公式；`--count 100000` 与 `268137` 在 LT47 的 3 倍闸门下**已被拒绝**
/// （同一输入在 LT47 的闸门内最大 `count` 是 89388，`lt55_count_ceiling_probe`
/// 实测）。保留这四行是因为它们记录了「3 倍这个因子是怎么来的」，不是
/// 「现在这些命令能跑」—— 后者以闸门为准。
///
/// 3 倍的来源是 `Encoder::symbol` 的两块分配：`work: FixedArray[Byte]`
/// （XOR 工作区）与 `Bytes::from_array(work)`（出参，**又拷一份**），再加
/// `pack_container` 的 `out` 一份。**LT-53 之后**这条路径只在小 `count`
/// （末尾要验算的那一档）上还在用；大 `count` 走
/// `pack_container_streaming`，口径是 `encode_peak_bytes_streaming`（1 份）。
///
/// LT55（2026-11-29 审计）：公式还漏了**源符号区**一份。`SourceBlock::
/// from_bytes` 把输入拷成 K 个等长源符号，再加上切块时那块 `work`：两者
/// 与 `payload` 同时活着，而公式只数了 `payload`。实测 `--symbols 1000000
/// --count 1` 加 700 MiB 输入：闸门声明 667.6 MiB，真实峰值
/// **1459.6 MiB**（2.19 倍），而且 1459.6 > 1 GiB —— 这条闸门当时放行了一个
/// 越过自己预算 43% 的分配。现在固定项里加上 `(K + 1) × symbol_len`。
///
/// 三个标量都是 Int64，且乘法顺序做了防溢出（见 `encode_footprint`）：
/// LT55 之前 `3 × body` 在 `count` 与 `symbol_len` 同时取 Int32 上限时
/// 回绕成负数，判据反而放行 —— 那条也一并修了。
pub fn encode_peak_bytes(
  payload_len : Int64,
  count : Int64,
  symbol_len : Int64,
  k : Int64,
) -> Int64 raise LtError {
  encode_footprint(payload_len, count, symbol_len, k, 3L)
}

///|
/// **流式**写路径（`pack_container_streaming`）的峰值工作集。
///
/// 与 `encode_peak_bytes` 共享同一个形状，只有符号区份数不同：`1` 份而不是
/// `3` 份 —— `Encoder::write_symbol_body` 就地写进最终容器，`work` 与
/// `Bytes` 出参都不存在了。固定项（`payload + (K+1)×symbol_len + 43`）两版
/// **一样**，因为切块与载荷在两条路径上同样活着。
///
/// 实测（native release，10 ms 采样 + OS `PeakWorkingSetSize` 计数器，每档
/// 5 次重复，`examples/payload.bin` = 4000 B，`--symbols 1`）：
///
/// ```text
///   --count  10000   array 125.7 MiB → streaming  46.4 MiB   声明 38.2 MiB  1.21x
///   --count  40000   array 475.5 MiB → streaming 160.9 MiB   声明 152.8 MiB 1.05x
/// ```
///
/// 余下的 1.05–1.21 是进程基线（约 9 MiB）被摊薄的效果（与 LT47 的 3.29x
/// 同源），判据只认 1 份，不追这个尾巴。
pub fn encode_peak_bytes_streaming(
  payload_len : Int64,
  count : Int64,
  symbol_len : Int64,
  k : Int64,
) -> Int64 raise LtError {
  encode_footprint(payload_len, count, symbol_len, k, 1L)
}

///|
/// `encode` 的峰值闸门（array 路径）：判据是 `encode_peak_bytes`，上限与容器
/// 同一个（1 GiB）。**必须在** `SourceBlock::from_bytes` / `Encoder::symbols` /
/// `pack_container` 分配之前调用 —— 拒绝的价值就是一次都不分配。
///
/// LT30 之前 encode 只量 `43 + count × (4 + symbol_len)`，于是 `--count 0`
/// 让这条轴恒等于 43：1.1 GiB 输入照样放行（实测峰值 2219.5 MiB、写出一个
/// 永远读不回的 43 字节头）；`--symbols 1 --count 2` 加 500 MiB 输入则给出
/// 「合法容器」但峰值 4009.2 MiB。峰值轴把它们都拦在同一条判据上。
pub fn check_encode_budget(
  payload_len : Int64,
  count : Int64,
  symbol_len : Int64,
  k : Int64,
) -> Unit raise LtError {
  let peak = encode_peak_bytes(payload_len, count, symbol_len, k)
  if peak > MAX_CONTAINER_BYTES {
    raise LtError::ResourceLimitExceeded(
      "encode_peak_bytes",
      peak,
      MAX_CONTAINER_BYTES,
    )
  }
}

///|
/// 流式路径的峰值闸门：判据是 `encode_peak_bytes_streaming`，上限同上。
///
/// 与 `check_encode_budget` 分开而不是加个开关，是为了让「走哪条写路径」
/// 与「用哪条峰值判据」在类型层面就一一对应 —— 调用方拿不到「用 array 判据
/// 放行、却走 streaming 写」这种组合。
pub fn check_encode_budget_streaming(
  payload_len : Int64,
  count : Int64,
  symbol_len : Int64,
  k : Int64,
) -> Unit raise LtError {
  let peak = encode_peak_bytes_streaming(payload_len, count, symbol_len, k)
  if peak > MAX_CONTAINER_BYTES {
    raise LtError::ResourceLimitExceeded(
      "encode_peak_bytes_streaming",
      peak,
      MAX_CONTAINER_BYTES,
    )
  }
}

///|
/// 将 `Σ|subset|` 累加到 CSR 槽数。内部始终用 Int64，进入 Int32 长度的
/// `FixedArray` 前验证可表示域，避免 Int32 回绕成负容量。
pub fn checked_subset_slots(
  running : Int64,
  degree : Int32,
) -> Int64 raise LtError {
  if running < 0L || running > MAX_ARRAY_LENGTH || degree < 0 {
    raise LtError::ResourceLimitExceeded(
      "subset_slots",
      running,
      MAX_ARRAY_LENGTH,
    )
  }
  let next = running + degree.to_int64()
  if next > MAX_ARRAY_LENGTH {
    raise LtError::ResourceLimitExceeded("subset_slots", next, MAX_ARRAY_LENGTH)
  }
  next
}

///|
/// 在任何 `Bytes::make` / `FixedArray::make` 的 Int64→Int32 转换前验证长度。
pub fn checked_allocation_length(
  name : String,
  value : Int64,
) -> Int32 raise LtError {
  if value < 0L || value > MAX_ARRAY_LENGTH {
    raise LtError::ResourceLimitExceeded(name, value, MAX_ARRAY_LENGTH)
  }
  value.to_int()
}
