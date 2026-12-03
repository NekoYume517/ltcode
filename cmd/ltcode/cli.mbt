///|
/// CLI 子命令实现。
///
/// 每个子命令自己负责：参数校验（用法错误 → 退出码 2）、输入校验
/// （文件读不到/格式不对 → 退出码 3）、业务结果（解码不足 → 退出码 1）。
///
/// **数值参数一律走 `req_*` / `opt_*` 两个助手**（LT-1 的修复）：
/// 它们把"没给"（用默认值或报缺项）和"给了垃圾"（报用法错误并带上原始
/// token）分开处理。子命令里不允许再出现 `args.int(..).unwrap_or(默认)`
/// —— 那正是 `--trials abc` 静默跑 100 次的写法。

///|
/// 必需整数参数。缺 → `missing` 文本；非法 → `--key needs an integer, got '..'`。
///
/// 返回 `None` 表示**已经报过错**，调用方负责 `exit_usage()` 并返回。
fn req_int(args : Args, key : String, missing : String) -> Int32? {
  match args.int(key) {
    Absent => {
      arg_error(missing)
      None
    }
    Invalid(raw) => {
      arg_error(num_error("--\{key}", "an integer", raw))
      None
    }
    Present(v) => Some(v)
  }
}

///|
/// 可选整数参数：没给就用默认值，给了垃圾照旧报错（不静默回退默认值）。
fn opt_int(args : Args, key : String, fallback : Int32) -> Int32? {
  match args.int(key) {
    Absent => Some(fallback)
    Invalid(raw) => {
      arg_error(num_error("--\{key}", "an integer", raw))
      None
    }
    Present(v) => Some(v)
  }
}

///|
/// 必需浮点参数。
fn req_double(args : Args, key : String, missing : String) -> Double? {
  match args.double(key) {
    Absent => {
      arg_error(missing)
      None
    }
    Invalid(raw) => {
      arg_error(num_error("--\{key}", "a number", raw))
      None
    }
    Present(v) => Some(v)
  }
}

///|
/// 可选种子：没给用默认常数，给了非法值报错（`--seed abc` / `--seed -1`）。
fn opt_seed(args : Args) -> UInt64? {
  match args.uint64("seed") {
    Absent => Some(@lib.default_seed())
    Invalid(raw) => {
      arg_error(num_error("--seed", "a decimal or 0x-prefixed hex number", raw))
      None
    }
    Present(v) => Some(v)
  }
}

///|
/// `--count` 的量级上限（LC-1，2026-11-08 审计）。
///
/// count 只查 < 0 时，`--count 2147483647` 进入 enc.symbols 的逐符号
/// 生成循环（度分布采样 + GF(256) 运算），实测 120 秒不终止 —— 既不是
/// 用法错误也不是数据错误，就是挂死。这里需要的不是溢出防护而是
/// **量级上限**：百万符号容器（每符号约 5+ 字节，数十 MB）已远超
/// 本项目「K 至多数千」的定位，超限一律用法错误并写明上限。
pub const LT_MAX_COUNT : Int32 = 1_000_000

///|
/// 度量侧的量级上限（LT-B，2026-11-10 审计）。
///
/// LC-1 只给 `--count` 加了上限，`simulate` / `curve` / `distcmp` 这一侧的
/// 三个参数原封不动，于是同一类挂死原样存在：
///
/// ```
/// simulate --symbols 1000 --overhead 2500000 --trials 1        → 40s 挂死
/// simulate --symbols 1000 --overhead 1e300     --trials 1        → 同上
/// simulate --symbols 10   --overhead 1.2 --trials 2147483647     → 同上
/// simulate --symbols 10   --overhead 1.2 --trials 1 --symbol-len 2000000000
///                                                                → 60s 挂死
/// ```
///
/// 三处根因同源：这些量都直接决定**逐符号循环的次数或每次迭代的分配量**。
///
/// - `--trials`：`decode_success_rate` 的外层循环次数。
/// - `--overhead` → `received_count`：`.to_int()` 对 2.5e9 与 1e300 都
///   **饱和**到 `2147483647`，于是内层循环 21 亿次。
/// - `--symbol-len`：`FixedArray::make(symbol_len, …)` 的尺寸，每次试验
///   每个符号都要一份。
///
/// 因此和 LC-1 对称：pub 常量 + 守卫函数 + CLI 报用法错误 exit 2。
///
/// 取值依据（不是调优产物，是显式边界）：
/// - `LT_MAX_TRIALS = 10_000_000`：README 实测最大 1000（整条 curve 500 次）。
///   取 1e7 给「长跨度种子扫描」留足余量，同时把 21 亿明确拒掉。
/// - `LT_MAX_RECEIVED = 4_000_000`：单次试验的符号数。K 上限是 1<<20
///   (1,048,576)，overhead 到 4.0 约 419 万；再高该换 K 而不是加 overhead。
/// - `LT_MAX_SYMBOL_LEN = 1 << 20`：单符号 1MB。再大就该改分块策略。
pub const LT_MAX_TRIALS : Int32 = 10_000_000

///|
/// 单次试验可收到的符号数上限（见 `LT_MAX_TRIALS` 的说明）。
pub const LT_MAX_RECEIVED : Int32 = 4_000_000

///|
/// 单符号长度上限（字节）。
pub const LT_MAX_SYMBOL_LEN : Int32 = 1 << 20

///|
/// `--trials` 守卫：超限返回用法错误文本，合法返回空串。
///
/// 返回 `String`（而非 `Option`）与 `encode_note` 同形状：调用点只想
/// `if !msg.is_empty() { arg_error(msg); exit_usage(); return }`。
pub fn guard_trials(trials : Int32) -> String {
  if trials > LT_MAX_TRIALS {
    "--trials must be <= \{LT_MAX_TRIALS} (got \{trials}); a longer run needs a smaller --overhead or a narrower seed range"
  } else {
    ""
  }
}

///|
/// `--overhead` 守卫：它真正决定的是**收到的符号数** `floor(K × overhead)`。
///
/// 因此守卫量是那个乘积，不是 overhead 本身 —— 同一个 overhead 在 K=10
/// 时无害、在 K=1<<20 时致命。这也解释上限文案为什么写 `received`。
///
/// `nan` / `inf` 在这里也要挡：`nan > 上限` 为 false，`inf` 会绕过比较，
/// 而两者都能让 `received_count` 给出饱和值（参数层已经拒了非有限值，
/// 但守卫是库层入口，可能被别处调用）。
pub fn guard_overhead(k : Int32, overhead : Double) -> String {
  if overhead.is_nan() || overhead.is_inf() {
    "--overhead must be a finite number, got \{overhead}"
  } else {
    let received = received_count_checked(k, overhead)
    if received > LT_MAX_RECEIVED {
      "--overhead \{overhead} at K=\{k} needs \{received} symbols, above the limit of \{LT_MAX_RECEIVED}; raise K instead of overhead"
    } else {
      ""
    }
  }
}

///|
/// 单点符号操作总量的上限（LT6，2026-11-15 审计）。
///
/// LT-B 的三个上限都是**独立**的：`trials ≤ 1e7`、`received = K×overhead
/// ≤ 4e6`、`symbol-len ≤ 1MB`。但一次度量命令的真实成本是三者的**乘积**：
/// `trials × received` 次符号操作（每次又是 O(K) 的建表 + O(度) 的编解码，
/// 单符号成本实测随 K 超线性增长）。三个因子各自域内时乘积可以到
/// `1e7 × 4e6 = 4e13`，实测与外推都是**天级挂死**：
///
/// - `simulate --symbols 1000000 --overhead 1.2 --trials 10`
///   （1.2e7 符号操作）：debug 构建 > 17 min 不终止；
/// - `simulate --symbols 1000 --overhead 1.2 --trials 10000000`
///   （1.2e10）：按实测 3.67 s / 6e5 外推 ≈ 20 小时。
///
/// LT6 的守卫量是 **`trials × received`（单点的符号操作总量）**；LT7 补齐
/// 每轮固定初始化后改为 `trials × max(K, received)`。它不是其中任何一个
/// 独立因子 —— K=1e6/trials=1（1.2e6）与 K=1000/trials=1e7（1.2e10）必须
/// 给出相反的答案；received=0 也不能把 O(trials×K) 初始化记成零。
///
/// 取值依据（release native 实测，`LT6-trials-x-K-timing.log`）：
/// 单符号成本随 K 超线性 —— K=1000 → 6.1 µs、K=10000 → 19.9 µs、
/// K=100000 → 215 µs、K=1e6 → ≥1630 µs（单 trial 1961 s 未跑完被杀）。
/// 下界锚点是 README 承诺的复现命令 `simulate --symbols 1000 --overhead
/// 1.2 --trials 1000` = **1.2e6**（文档数字 793/1000，PLAN 指定的样本量
/// —— 1e6 会把这条文档命令误伤成 exit 2），上限因此取 `2e6`：
/// - README / DEMO 的全部既有命令每点 ≤ 1.2e6，放行不卡边界；
/// - 上限内最坏组合（2e6 × 1630 µs）按实测外推 ≈ 55 分钟，**不存在**
///   天级挂死的合法组合；
/// - 无守卫时的天文组合（1e7 trials × 4e6 received = 4e13 符号操作，
///   数十万年）在用法层就报错。与 `guard_overhead` 同形状：空串 = 放行，
///   非空 = 用法错误文案（可断言）。
pub const LT_MAX_WORK : Int64 = 2_000_000L

///|
/// 单点的**字节级**工作预算上限（LT8，2026-11-17 审计）。
///
/// LT7 的 `LT_MAX_WORK` 是「符号操作」代理量，但每个符号操作实际处理
/// `symbol_len` 个字节：`random_sources` 每字节一次 `next_below(256)`、
/// `peel` 的 `acc` 每个收到符号一份 `symbol_len`、XOR 消去是 `symbol_len`
/// 字节的拷贝。少了这一维，三个轴各自域内、乘积可以到
/// `2e6 符号操作 × 1 MB = 2 TB`：
///
/// ```text
/// simulate --symbols 100 --overhead 1.2 --trials 16666 --symbol-len 1048576
/// ```
///
/// 四个守卫全放行（`trials=16667` 才被符号轴拦下），release native 实测
/// 单 trial 2.9 s → 16666 trials 外推 **13.4 小时**不退出。
///
/// 取值依据（release native 实测，**不以墙钟为判据**，只用它校准量级）：
/// `symbol-len` 阶梯 4 / 1024 / 16384 / 65536 @ K=100、trials=20 分别是
/// 309 / 127 / 985 / 3481 ms（近线性，斜率 ≈ 0.05 ms/KB·trial），
/// `symbol-len=1048576` 实测 2.88 s/trial（≈ 1.4 GB 的字节级工作量）。
/// 取 `2e9` 字节级操作 ⇒ 最大合法点约 **40–45 s**；同时它给默认
/// `symbol-len=4` 的全部文档命令留出两个数量级余量
/// （DEMO 的 `curve` 9 点 × 500 才 2.3e7）。
///
/// 单位与 `LT_MAX_WORK` **不同**（字节 vs 符号操作），所以是两条独立的轴：
/// 把字节乘进符号轴再重新校准会让 `--symbol-len 1048576 --trials 1`
/// （实测 2.9 s，完全合理）也被判死 —— 那正是「顺手拦掉合法值」。
///
/// **LT32（2026-11-21 审计）：这条轴原来漏了平均度。** 每个收到的符号在
/// `peel` 里要过 `avg_degree` 个子集（`acc` 的分配 + 每次 XOR 消去都是
/// `symbol_len` 字节），所以「字节级操作」必须写成
/// `trials × max(K, received) × symbol_len × degree`。实测
/// `stats.subset_slots / received`（oh=2.0、c=0.1、δ=0.5）：
/// K=100 → 6.82、K=1000 → 8.92、K=10000 → 14.45。少了这一维，
/// 判据系统性低估 ~9 倍，于是下面两条实测命令全部放行：
///
/// ```text
/// simulate --symbols 1000 --overhead 2.0 --trials 1000 --symbol-len 800  91.0 s
/// simulate --symbols 1000 --overhead 1.2 --trials 1000 --symbol-len 800  48.5 s
/// ```
///
/// 补齐后**不改时间口径**：把上限从 2e9 重定为 `6e9` **真实**字节
/// （实测吞吐 ≈ 157 MB/s ⇒ 6e9 ≈ 38 s，仍是原来那个「40 s 量级」），
/// 于是 `symbol-len=1048576 --trials 1`（1.4e9 真实字节，实测 2.9 s）
/// 继续放行，而上面那两条被拒。默认 `symbol-len=4` 的文档命令仍然只占
/// 上限的 1%（DEMO 的 `curve` 9 点 × 500 合计 2.4e8）。
pub const LT_MAX_WORK_BYTES : Int64 = 6_000_000_000L

///|
/// 平均度的**上界**（钳到 `[7, 64]`）。
///
/// ```text
///   n = ceil(ln K)
///   bound = n + 6            n <= 9      （K <= 8103）
///         = 2n - 3           n >= 10
///   即 n + max(6, n - 3)
/// ```
///
/// 依据：鲁棒孤波的期望度是 `ln K + O(1)` —— **那只是首项**。旧式
/// `n + 6` 在小 K 上确实留足余量（实测 `subset_slots / received`：
/// K=100 → 6.82、K=1000 → 9.87、K=10000 → 14.98），但 `E[d]` 的真实增长
/// 是 `≈ 1.5·ln K`：τ 尖峰那一段贡献 `ln(R/δ) ≈ ln ln K + 0.5·ln K`，
/// 与 `ρ` 那一段的 `ln K` 同阶，于是 `n + 6` 迟早被它追上。
///
/// LT-66（2026-12-03 审计）：把两条曲线逐点算出来（`E[d] = Σ d·μ(d)`
/// 直接由 pmf 求和，**不是**抽样；K=65536 时解析 18.03 对 peel 实测的
/// `subset_slots / received` 18.20，两者一致）：
///
/// ```text
///   K          E[d]    n   n+6(旧)   新式    旧式/实测
///   10000     14.50   10    16        17      1.10
///   59874     17.87   11    17        19      0.95  ← 旧式已**低于**实测
///   262144    20.52   13    19        23      0.93
///   1048576   22.94   14    20        25      0.87
/// ```
///
/// 也就是说 `n + 6` **从 K ≈ 5e4 起就不再是上界**，到 `K = 2^20` 低估
/// **1.147×**；而这条界的唯一用途就是给字节预算做乘数（`guard_work_scaled`
/// 与 `check_metric_magnitudes_scaled`），低估 15% 等于把 6e9 的真实预算
/// 悄悄放宽到 ≈ 7e9（实测吞吐下 38 s → 44 s）。
///
/// 修法：`n >= 10` 起改用 `2n - 3`（对 K ≤ 2^20 的**每一个** n 都是上界，
/// 最紧的一档是 n=10 的 17 对 15.996、n=11 的 19 对 17.87，余量 ≥ 6%），
/// `n <= 9` 保持原式 —— 于是 `K <= 8103` 的全部既有判据逐位不变（包括
/// `metric_degree_axis_wbtest` 里 K=100 的 11 与 K=1000 的 13、以及
/// 边界 288/289 那条）。
///
/// 用整数倍增算 `ceil(ln K)`：`e^k` 与 `2^i` 的幂都很小，`K ≤ 2^20` 时
/// 最多 15 次迭代，不需要 `@math`（CLI 侧没有引入它）。
pub fn degree_factor_bound(k : Int32) -> Int32 {
  let target = k.to_double()
  let mut pow = 1.0
  let mut n = 0
  while pow < target && n < 64 {
    pow = pow * 2.718281828459045
    n = n + 1
  }
  // LT-66：`n + max(6, n - 3)` 的两段写法，分界点 n=9（两段在 n=9 处都
  // 给 15，因此这条界仍然单调）。
  let bonus = if n > 9 { n - 3 } else { 6 }
  let factor = n + bonus
  if factor < 7 {
    7
  } else if factor > 64 {
    64
  } else {
    factor
  }
}

///|
/// 单点工作预算守卫（LT6 / LT7 / LT8，见 `LT_MAX_WORK` 与
/// `LT_MAX_WORK_BYTES`）。
///
/// `received` 用 `received_count_checked`（与 `guard_overhead` 同一公式）。
/// 每个 trial 即使一个编码符号都不收，也要生成 K 个源符号并构造编解码
/// 两侧的 O(K) 分布表，因此每轮预算是 `max(K, received)`，不能把 received=0
/// 记成零成本。overhead>=1 时它仍为 received，README/DEMO 锚点不变。
/// 非有限 overhead 由同循环里**先跑**的 `guard_overhead` 拦下。
/// 乘积用 Int64：两个因子各自可达 Int32 上限，Int32 乘法会回绕
/// （2147483647 × 2147483647 ≈ 4.6e18 > Int32 上限）。
///
/// **两条轴分开判**（LT8）：符号轴先判（它决定 O(K) 的分布表与 CSR 成本），
/// 通过后 `work <= LT_MAX_WORK` 已成立，于是 `work × symbol_len` 最大
/// `2e6 × 1 MB = 2e12`，Int64 不会回绕。
pub fn guard_work(
  trials : Int32,
  k : Int32,
  overhead : Double,
  symbol_len : Int32,
) -> String {
  guard_work_scaled(trials, k, overhead, symbol_len, 1)
}

///|
/// 带**分布数**因子的单点预算（LT14，2026-11-17 审计）。
///
/// `distcmp` 用同一组 `(K, overhead, trials)` 跑三种度数分布（robust /
/// ideal / fixed5），而 `guard_work` 的预算只按**一份**算 —— `cmd_distcmp`
/// 的注释自己写着「敏感度是 simulate 的三倍」，守卫却一个系数都没乘。
/// 这正是 §19.8-4 那条「不可断言的守卫」：注释知道要乘，代码没乘，唯一
/// 可观测的只有墙钟。
///
/// 实测（release native，K=1000 / overhead 1.2 / trials 500）：
/// `simulate` 7627 ms vs `distcmp` 14828 ms = **1.94×**（不是 3×：ideal 与
/// fixed5 两条路径不建鲁棒孤波表、剥皮更早卡死）。因此记账因子取 2，
/// 保守覆盖实测值；`simulate` / `curve` 走因子 1，边界逐字不变。
///
/// 乘了多少就写在报错文案里（`dist_note`）—— 用户得能看出自己是被乘过 2
/// 才被拒的，否则又是一条只能靠猜的守卫。
pub fn guard_work_scaled(
  trials : Int32,
  k : Int32,
  overhead : Double,
  symbol_len : Int32,
  dist_factor : Int32,
) -> String {
  if trials <= 0 {
    return ""
  }
  let received = received_count_checked(k, overhead)
  let per_trial = if k > received { k } else { received }
  let work = trials.to_int64() * per_trial.to_int64() * dist_factor.to_int64()
  if work > LT_MAX_WORK {
    return "--overhead \{overhead} at K=\{k} with \{trials} trials\{dist_note(dist_factor)} needs \{work} source-setup/symbol operations, above the limit of \{LT_MAX_WORK}; lower --trials or measure at a smaller K"
  }
  // LT32：字节轴乘上平均度上界 —— `peel` 里每个收到的符号要过
  // `avg_degree` 个子集，每次都是一份 `symbol_len` 字节的 XOR。
  let degree = degree_factor_bound(k).to_int64()
  let bytes = work * symbol_len.to_int64() * degree
  if bytes > LT_MAX_WORK_BYTES {
    "--overhead \{overhead} at K=\{k} with \{trials} trials\{dist_note(dist_factor)} and --symbol-len \{symbol_len} needs \{bytes} byte-level symbol operations (\{work} ops x \{symbol_len} bytes x average degree bound \{degree}), above the byte limit of \{LT_MAX_WORK_BYTES}; lower --trials, lower --symbol-len or measure at a smaller K"
  } else {
    ""
  }
}

///|
/// `dist_factor > 1` 时插进守卫文案的那半句（LT14）。抽成函数是为了让
/// 「这条预算是按 2x 算的」有唯一出处。
fn dist_note(dist_factor : Int32) -> String {
  if dist_factor <= 1 {
    ""
  } else {
    " (charged \{dist_factor}x: distcmp runs three degree distributions against one budget)"
  }
}

///|
/// `--overheads` 的**点数**上限（LT10，2026-11-17 审计）。
///
/// 逐点预算管不住点数：`check_metric_magnitudes` 对每个点单独判
/// `guard_overhead` + `guard_work`，而一条 `curve` 的成本是 Σ_points。
/// 实测（release native，K=1000、每点 2.4e5 远低于单点上限 2e6）：
/// 1 / 5 / 20 点 = 2881 / 15768 / 69215 ms，全部 exit 0 —— 点数轴上是
/// 完整的「每个因子都合法、乘积没守卫」，与 LT6（trials × received）、
/// LT8（× symbol_len）同族；HANDOVER §19.6 遗留写着「点数无上界」。
///
/// 取 64：20 点实测 69 s 已是分钟级，64 点约 3.5 min 是忍耐上限；README
/// 的曲线 9 点、DEMO 的两条曲线 9/3 点、README「度量」4 点都在 1/7 以内。
pub const LT_MAX_OVERHEAD_POINTS : Int32 = 64

///|
/// 单条度量命令的**总量**预算（符号操作轴，LT10）。
///
/// 为什么不直接复用 `LT_MAX_WORK`（2e6）：DEMO 的 9 点 × 500 trials 曲线
/// 合计 **5.84e6**，是单点上限的 2.9 倍 —— 用 2e6 当总量会删掉一条文档
/// 承诺可复现的命令（正是 LT6 那条「阈值靠文档锚点校准」的教训）。
/// 取 1e7：文档里最大的曲线 5.84e6 留 1.7× 余量，而 64 点 × 每点 2e6
/// 的上界 1.28e8 被压到 1e7，最大合法命令落在分钟级而不是小时级。
pub const LT_MAX_WORK_TOTAL : Int64 = 10_000_000L

///|
/// 单条度量命令的**总量**预算（字节轴，LT10）。
///
/// 与 `LT_MAX_WORK_BYTES` 的关系同上面两条轴：单点 2e9 字节，但 20 个
/// 这样的点就是 2e10（实测单点约 40 s 量级）。取 2e10 ≈ 一轮 40 s。
/// 文档里最大的曲线（DEMO 9 点 × 500、symbol_len=4）只有 2.3e7。
pub const LT_MAX_WORK_BYTES_TOTAL : Int64 = 20_000_000_000L

///|
/// 点数守卫（LT10）。空串 = 放行，与其余 guard 同形状。
pub fn guard_overhead_points(points : Int32) -> String {
  if points > LT_MAX_OVERHEAD_POINTS {
    "--overheads lists \{points} points, above the limit of \{LT_MAX_OVERHEAD_POINTS}; split the run into several curves"
  } else {
    ""
  }
}

///|
/// 一条度量命令的**总**预算守卫（LT10）。`total_work` / `total_bytes` 是
/// `check_metric_magnitudes` 逐点累加出来的（单位与 `guard_work` 的两条轴
/// 相同）。空串 = 放行。
///
/// 两条轴分开报：用户要改的东西不同（总量超了应减点数或减 trials；字节
/// 总量超了应减 `--symbol-len` 或 K）。
pub fn guard_work_total(
  points : Int32,
  trials : Int32,
  total_work : Int64,
  total_bytes : Int64,
) -> String {
  if total_work > LT_MAX_WORK_TOTAL {
    return "--overheads lists \{points} points at \{trials} trials: \{total_work} source-setup/symbol operations in this one command, above the total budget of \{LT_MAX_WORK_TOTAL}; measure fewer points or lower --trials"
  }
  if total_bytes > LT_MAX_WORK_BYTES_TOTAL {
    "--overheads lists \{points} points at \{trials} trials with this --symbol-len: \{total_bytes} byte-level symbol operations in this one command, above the total byte budget of \{LT_MAX_WORK_BYTES_TOTAL}; measure fewer points, lower --trials or lower --symbol-len"
  } else {
    ""
  }
}

///|
/// 单符号长度守卫。
pub fn guard_symbol_len(symbol_len : Int32) -> String {
  if symbol_len > LT_MAX_SYMBOL_LEN {
    "--symbol-len must be <= \{LT_MAX_SYMBOL_LEN} (got \{symbol_len}); use more symbols instead of longer ones"
  } else {
    ""
  }
}

///|
/// 度量侧 `--symbols` 的上界文案（LT2，2026-11-13 审计）。
///
/// 上界值与 `encode` 完全同域（`max_source_symbols()` = `1 << 20`），但
/// **下一步建议不同**，因此不能复用 `symbols_bound_msg`：那一句写的是
/// 「把文件切分成几段分别编码」，而 `simulate` / `curve` / `distcmp`
/// 根本不读文件 —— 照抄会把用户引向一个不存在的动作。
///
/// 为什么度量侧也需要这条界：
/// - `guard_overhead` 的守卫量是 `K × overhead`（收到的符号数），K 本身
///   没有上界，于是「小 overhead + 巨大 K」能绕开它；
/// - `run_trial` 先跑 `random_sources(k)` 的 k 次分配，**在**
///   `SourceBlock::new` 的 K 检查**之前** —— 实测 `--symbols 20000000`
///   （overhead 1e-5，received 只有 200）要 2.4 s 且内存随 K 线性；
///   `--symbols 2147483647` 是分钟级、几十 GB 级。
///
/// 与其它 guard 同形状：空串 = 放行。
pub fn metric_symbols_bound_msg(k : Int32) -> String {
  let limit = @lib.max_source_symbols()
  if k > limit {
    "--symbols must be <= \{limit} (got \{k}); the degree distribution table and the decoding CSR index are O(K), so measure at a smaller K and raise --overhead instead"
  } else {
    ""
  }
}

///|
/// 三个度量子命令共用的量级守卫（LT-B / LT2）。
///
/// `overheads` 是列表是因为 `curve` 一次要跑多个点 —— 每个点都会独立决定
/// 一次 `received_count`，因此必须逐个查，不能只看第一个。
///
/// **返回文案而不是打印**（LT2，2026-11-13 审计）：修复前这里是
/// 「打印 + 返回 Bool」，于是它的措辞**不可断言** —— 唯一可观测的东西是
/// 「进程退出了没有」。度量侧四条守卫里三条（`guard_trials` /
/// `guard_symbol_len` / `guard_overhead`）能被逐字断言，唯一不可断言的
/// 这一条正是漏掉 K 上界的那一条。现在它与本文件其余守卫同形状
/// （空串 = 放行），`metric_symbols_bound_wbtest.mbt` 因此能逐字锁定文案。
///
/// 检查顺序：K → trials → symbol-len → overheads。K 在最前是因为它是
/// **域**（上界由库的 `max_source_symbols()` 定），其余三条是**量级**；
/// 「两个参数都离谱」时报最外层那个，用户改一次就能看到进展。
fn check_metric_magnitudes(
  k : Int32,
  overheads : Array[Double],
  trials : Int32,
  symbol_len : Int32,
) -> String {
  check_metric_magnitudes_scaled(k, overheads, trials, symbol_len, 1)
}

///|
/// 带分布数因子的版本（LT14）：`distcmp` 传 2，其余命令走上面的 1。
///
/// 因子一起进**单点**预算与**总量**预算 —— 否则「每点乘了 2、总量没乘」
/// 又是一处镜像缺口（LT7 在 received 轴上就是这样漏的）。
fn check_metric_magnitudes_scaled(
  k : Int32,
  overheads : Array[Double],
  trials : Int32,
  symbol_len : Int32,
  dist_factor : Int32,
) -> String {
  let k_msg = metric_symbols_bound_msg(k)
  if !k_msg.is_empty() {
    return k_msg
  }
  let trials_msg = guard_trials(trials)
  if !trials_msg.is_empty() {
    return trials_msg
  }
  let len_msg = guard_symbol_len(symbol_len)
  if !len_msg.is_empty() {
    return len_msg
  }
  // LT10：点数是**命令级**的量级，必须在逐点检查之前先看一眼 —— 逐点都
  // 通过并不代表一条命令便宜（`--overheads 1.2,1.2,...` 每点都合法）。
  let points_msg = guard_overhead_points(overheads.length())
  if !points_msg.is_empty() {
    return points_msg
  }
  let mut total_work = 0L
  let mut total_bytes = 0L
  for oh in overheads {
    let oh_msg = guard_overhead(k, oh)
    if !oh_msg.is_empty() {
      return oh_msg
    }
    // LT6/LT7/LT8/LT14：单点工作预算，含每轮 O(K) 固定初始化、字节轴与
    // 分布数因子。guard_overhead 已拦非有限值，这里只看量级。
    let work_msg = guard_work_scaled(trials, k, oh, symbol_len, dist_factor)
    if !work_msg.is_empty() {
      return work_msg
    }
    // LT10：累计整条命令的总量。走到这里时每点已是 <= 2e6 符号操作、
    // <= 2e9 字节，且点数 <= 64，因此两项最大 1.28e8 / 1.28e11，Int64
    // 不会回绕。
    let received = received_count_checked(k, oh)
    let per_trial = if k > received { k } else { received }
    let point_work = trials.to_int64() *
      per_trial.to_int64() *
      dist_factor.to_int64()
    total_work = total_work + point_work
    // LT32：与 `guard_work_scaled` 同一条公式（含平均度上界），否则单点被
    // 拒、总量却以为很便宜，文档里的大曲线会被误判。
    total_bytes = total_bytes +
      point_work * symbol_len.to_int64() * degree_factor_bound(k).to_int64()
  }
  guard_work_total(overheads.length(), trials, total_work, total_bytes)
}

///|
/// `floor(K × overhead)`，与 `@lib.received_count` **同一个公式**，
/// 但**不在 Int32 上饱和**：超限时返回 `Int32` 最大值让守卫看得见。
///
/// 为什么不直接用库里的 `received_count`：它的 `.to_int()` 会把 2.5e9 与
/// 1e300 都饱和成 2147483647 —— 那个值**看起来**只比上限大一倍，而真实
/// 请求是 100 万倍。守卫需要知道"到底多大"才能说清话。
fn received_count_checked(k : Int32, overhead : Double) -> Int32 {
  if overhead <= 0.0 || k <= 0 {
    0
  } else {
    let n = (k.to_double() * overhead).to_int()
    // 饱和语义：要么 Double 本身已经 > Int32 上限（`to_int` 给出
    // 2147483647），要么乘积在范围内。两种都不需要再夹一次 ——
    // 重要的是**守卫拒绝它**，而不是把数字还原出来。
    if n < 0 {
      0
    } else {
      n
    }
  }
}

///|
/// `--count 0` 产出无符号容器时打印的那句提示。
///
/// 抽成函数而非常量，是为了让 README / API.md 逐字引用的那句话有**唯一**
/// 定义处：文档与实现引同一份文本，改一处就得改另一处，不存在"文档说会
/// 打印、代码其实没打"的位置。
pub fn symbol_free_note() -> String {
  "note: --count 0 wrote a symbol-free container; decode will always report INCOMPLETE"
}

///|
/// 产出侧提示：`count == 0` 才有话说，其余情况是空串（调用方据此决定是否
/// 打印）。返回空串而不是 `Option`，是因为调用点只想 `println` 一次。
pub fn encode_note(count : Int32) -> String {
  if count == 0 {
    symbol_free_note()
  } else {
    ""
  }
}

///|
/// `encode` 末尾可解性验算的**数量闸门**（LT1，2026-11-12 followup）。
///
/// 为什么需要验算：默认 `--count = ceil(1.5K)+1` 这个倍数对小 K **不保证**
/// 可解（剥皮需要的度 1 符号数由 `ln(K/δ)·√K` 决定，与 K 不成正比）。实测
/// K=10 + 默认 16 符号：默认种子能解，`--seed 3` 就报
/// `INCOMPLETE: missing 6 of 10`。也就是说 `encode` 可以写出**自己读不出来**
/// 的容器而一声不吭 —— 用户无法判断是参数问题还是实现问题。
///
/// 为什么必须有闸门：验算就是「用同一个解码器再解一遍」，成本与编码**同量级**
/// （同一个 `count × 平均度数 × symbol_len` 的 XOR 量）。无条件下验算等于让
/// 每次 `encode` 慢一倍，而收益只是一行提示。因此只在 `count <= 4096` 时做：
///
/// - 它覆盖默认 count 在 `K <= 2730` 时的全部取值（`default_count(2730) = 4096`）；
/// - 本项目的定位是「K 至多数千」，README 的实测曲线都在这个区间；
/// - 超阈值**跳过并且什么都不打印** —— 这正是 best-effort 的含义：没打印
///   ≠ 已验证可解。README「可解性验算」一节与 `help` 都写明了这条边界。
pub const LT_VERIFY_MAX_COUNT : Int32 = 4096

///|
/// 该不该做末尾验算。`count == 0` 一律不验算：那时走 `encode_note` 的零符号
/// 提示，两条提示**不会同时出现**（`cmd_encode` 里是 `if ... else if ...`）。
pub fn should_verify_solvability(count : Int32) -> Bool {
  count >= 1 && count <= LT_VERIFY_MAX_COUNT
}

///|
/// `--symbols` 与容器 K 的一致性文案（空串 = 一致）。
///
/// **契约：给了就必须一致，没有方向。** 只判 `k > container.k` 会让
/// `--symbols 5`（小于容器 K）静默通过 —— 实测（LT68，2026-12-03
/// 变异审计）那时 decode 照常 exit 0 并打印 `checksum verified`，
/// 而用户以为自己核对过了。一个只在一个方向上生效的核对项，等于没有
/// 核对：它给的是假保证，比不查更坏（同 LT-59 的论证）。
pub fn symbols_mismatch_msg(k : Int32, container_k : Int32) -> String {
  if k == container_k {
    ""
  } else {
    "--symbols \{k} does not match container K=\{container_k}"
  }
}

///|
/// `--seed` 与容器 seed 的一致性文案（空串 = 一致）。与
/// `symbols_mismatch_msg` 同一条契约：不一致就是不一致，与大小无关。
pub fn seed_mismatch_msg(s : UInt64, container_seed : UInt64) -> String {
  if s == container_seed {
    ""
  } else {
    "--seed \{s} does not match container seed=\{container_seed}"
  }
}

///|
/// 「符号数已经 >= K 却仍然剥皮卡住」那一行提示（空串 = 不打印）。
///
/// 边界是 `>= K`，`count == K` 正是最该说话的那一格：用户按 K 个符号
/// 发过来、结果解不开，这时"要么再发几个、要么头参数不对"是唯一可操作
/// 的信息。写成 `> K` 会让这一格彻底静默 —— 实测（LT68，2026-12-03
/// 变异审计）那时 decode 只留一句 `INCOMPLETE`，用户不知道该重传还是
/// 该丢弃。
pub fn stall_note(symbol_count : Int32, k : Int32) -> String {
  if symbol_count >= k {
    "  note: this container already carries \{symbol_count} symbols for K=\{k} yet peeling stalled; either more symbols are needed, or its header parameters (c_q/delta_q/K) do not match the symbols that were encoded"
  } else {
    ""
  }
}

///|
/// 解不出时那一行提示。`missing <= 0` 返回空串（与各 guard / `encode_note`
/// 同形状：调用点只管 `if !msg.is_empty()`）。
///
/// 措辞里必须同时有**缺几个**、**当前 count**、**默认值来源**与**下一步**：
/// 只说"解不出来"会让用户以为是实现缺陷，只说"加大 --count"则说不清该加到
/// 多少（默认值是怎么来的）。
pub fn solvability_note(k : Int32, count : Int32, missing : Int32) -> String {
  if missing <= 0 {
    ""
  } else {
    "note: these \{count} symbols cannot recover all \{k} source symbols (\{missing} missing); decode will report INCOMPLETE - raise --count (the default is ceil(1.5K)+1)"
  }
}

///|
/// 用**解码器本身**试解这批符号，返回该说的话（空串 = 什么都不用说）。
///
/// 不新写一份剥皮：`decode_full` 与 `decode` 走同一条路径，「encode 写出的
/// 容器能不能被自己读回」这件事只能由那一条路径回答 —— 另写一份判据，
/// 迟早两边对同一个文件给出相反答案（正是 16.2-2 那个缺陷的形态）。
///
/// 解码抛错时返回空串而不是报错：这条验算是**提示**，它自己出错不该改变
/// `encode` 的结论（容器已经写好、退出码仍是 0）。
///
/// **私有**（不 `pub`）：调用方只有 `cmd_encode` 与白盒测试。公开它会让 CLI
/// 包的公开接口凭空多出一个 `@src.Symbol` 类型依赖；而外面若想验算，应该
/// 直接用库里的 `decode_full` —— 那才是唯一的判据来源。
fn verify_solvability(
  seed : UInt64,
  k : Int32,
  symbol_len : Int32,
  symbols : Array[@lib.Symbol],
) -> String raise @lib.LtError {
  let count = symbols.length()
  if !should_verify_solvability(count) {
    return ""
  }
  let received : Array[@lib.ReceivedSymbol] = []
  for s in symbols {
    received.push(@lib.ReceivedSymbol::{ index: s.index, data: s.data, })
  }
  let missing = match
    @lib.decode_full(
      seed,
      k,
      symbol_len,
      received,
      @lib.default_c(),
      @lib.default_delta(),
    ) {
    @lib.Complete(_) => 0
    @lib.Incomplete(_, missing) => missing.length()
  }
  solvability_note(k, count, missing)
}

///|
/// `encode` 没给 `--count` 时的默认值：`ceil(K × 1.5) + 1`。
///
/// 抽成函数有两个理由：
/// 1. README 与 `--count 0` 那一节都引用了这个公式 —— 公式必须有**唯一**
///    定义处，改一处就得改另一处。
/// 2. K 很大时它会**撞上** LT_MAX_COUNT（LT-H1，2026-11-10 审计）：K=700000
///    → 1050001 > 1_000_000。修复前那时用户会收到
///    `--count must be <= 1000000 (got 1050001)`，而他**根本没传 --count**
///    —— 报错把人指向一个不存在的输入。
///
/// 用整数算式 `(3K+1)/2 + 1` 而不是 `(k.to_double() * 1.5).to_int() + 1`
/// （LT-J，2026-11-11 审计）：后者是 **floor**，只在 K 为偶数时与 ceil 重合；
/// K 为奇数时 1.5K 落在 .5 上被截断，K=3 给出 5（应为 6）、K=7 给出 11
/// （应为 12）、K=1 给出 2（应为 3）。而 README / API.md / 本函数的文档与
/// `default_count_test.mbt` 的测试名全都写的是 `ceil(1.5K)+1`，测试里那条
/// `default_count(1) == 2` 又把 floor 的值锁死了 —— 代码、文档、测试名三者
/// 互相矛盾，谁也没发现。整数算式在 `K ∈ [1, 2^20]` 内不会溢出，也不引入
/// 浮点边界。
pub fn default_count(k : Int32) -> Int32 {
  (k * 3 + 1) / 2 + 1
}

///|
/// **显式** `--count` 超限时的文案：那时"你写的这个值太大"是对的。
pub fn explicit_count_overflow_msg(count : Int32) -> String {
  "--count must be <= \{LT_MAX_COUNT} (got \{count}); split the payload or raise K instead"
}

///|
/// **默认** count 触顶时的文案（LT-H1）：必须说清三件事 ——
/// （a）这是默认值、（b）它是怎么算出来的、（c）下一步该怎么做。
///
/// 合并进 `explicit_count_overflow_msg` 是不行的：那两种情况的修法不同
/// （改参数 vs **加**参数），一条含糊的话会让用户两条路都试一遍。
///
/// 返回空串 = 没触顶（与各 guard 同形状，调用点只管 `if !msg.is_empty()`）。
pub fn default_count_overflow_msg(k : Int32) -> String {
  let dc = default_count(k)
  if dc > LT_MAX_COUNT {
    "the default --count (ceil(1.5K)+1 = \{dc}) exceeds the limit of \{LT_MAX_COUNT}; no --count was given, so pass it explicitly (e.g. --count \{LT_MAX_COUNT}) or lower K"
  } else {
    ""
  }
}

///|
/// `encode` 产出的容器**字节**上限（LT9，2026-11-17 审计）。
///
/// `LT_MAX_COUNT` 只限了符号**个数**，而容器大小是
/// `count × (4 + symbol_len)`，其中 `symbol_len = ceil(payload / K)` 与输入
/// 文件大小成正比。于是 `--symbols 1` 时 4 KB 的 payload 就给出
/// `symbol_len = 4000`，`--count 1000000` 要求 4.1 GB 容器 —— 实测
/// release native 60 s 未结束、RSS 5772 MB、零输出（§17.3-3 的
/// 「合法输入 + 大参数」挂死族；HANDOVER §19.6 记录了「依据与实测不符」
/// 但一直没修）。
///
/// 取值依据：容器 4.1 GB 时 RSS 5.8 GB（放大 ≈ 1.4×），1 GiB 容器对应
/// ≈ 1.4 GB RSS，安全；而**域内最大合法用途**（K ≈ 1e6、4 字节符号）
/// 只有 4 MB，离上限三个数量级，README/DEMO 的每条 encode 命令都在
/// 1.3 KB ~ 13 KB 量级。
pub const LT_MAX_CONTAINER_BYTES : Int64 = @lib.MAX_CONTAINER_BYTES

///|
/// 容器符号区 body 的字节数：`count × (4 + symbol_len)`（LT9/LT27）。
/// 完整文件另有 43 字节头；真正的上限判断用 `container_file_bytes`。
///
/// 每个符号占 4 字节 index + `symbol_len` 字节符号体，与 `unpack_container`
/// 里 `body_len = 4 + symbol_len` 的除法口径**逐字一致** —— 判断「写得出、
/// 读不回」必须两边用同一个式子。Int64：`count ≤ 1e6`、`symbol_len` 可达
/// Int32 上限，Int32 乘法会回绕。
pub fn container_size_bytes(count : Int32, symbol_len : Int32) -> Int64 {
  @lib.container_body_bytes(count.to_int64(), symbol_len.to_int64()) catch {
    _ => LT_MAX_CONTAINER_BYTES + 1L
  }
}

///|
/// 容器字节上限的守卫（LT9）。空串 = 放行（与其余 guard 同形状）。
///
/// 判据是**乘积**，不是 `--count` 本身：同一个 count 在 4 字节符号下只有
/// 4 MB，在 4000 字节符号下是 4.1 GB。文案点名 `--count`、`symbol_len` 与
/// 真实公式，让用户知道该改哪一头（加大 `--symbols` 会让符号变短）。
pub fn container_bytes_bound_msg(count : Int32, symbol_len : Int32) -> String {
  let size = @lib.container_file_bytes(count.to_int64(), symbol_len.to_int64()) catch {
    _ => LT_MAX_CONTAINER_BYTES + 1L
  }
  if size > LT_MAX_CONTAINER_BYTES {
    "--count \{count} with symbol_len=\{symbol_len} writes \{size} bytes (43 + count x (4 + symbol_len)), above the container limit of \{LT_MAX_CONTAINER_BYTES}; lower --count or raise --symbols so that each symbol is shorter"
  } else {
    ""
  }
}

///|
/// `encode` 的**峰值工作集**守卫（LT30，2026-11-21 审计；LT47 修公式；
/// LT55 补源块一份；LT-56 按写路径分档）。
///
/// 判据不是容器字节，而是同一次调用里同时活着的东西。**哪一条判据取决于
/// 走哪一条写路径**，而路径由与 `cmd_encode` **同一个**谓词
/// （`should_verify_solvability`）决定：
///
/// ```text
///   count ∈ [1, 4096]    末尾要试解 → 符号实体得物化 → pack_container
///     payload + (K+1)×symbol_len + 43 + 3 × count × (4 + symbol_len)
///   其余（含 --count 0）  → pack_container_streaming
///     payload + (K+1)×symbol_len + 43 + 1 × count × (4 + symbol_len)
/// ```
///
/// 判据与路径绑在同一个谓词上，所以不会出现「按 3 份口径放行、却按 1 份路径
/// 写」或反过来的组合。理由见 `@lib.encode_peak_bytes` /
/// `@lib.encode_peak_bytes_streaming`；这里只负责把它变成一句人话。
///
/// 与其余 guard 同形状：空串 = 放行。
pub fn encode_peak_bound_msg(
  payload_len : Int32,
  count : Int32,
  symbol_len : Int32,
  k : Int32,
) -> String {
  let streams = !should_verify_solvability(count)
  let peak = if streams {
    @lib.encode_peak_bytes_streaming(
      payload_len.to_int64(),
      count.to_int64(),
      symbol_len.to_int64(),
      k.to_int64(),
    ) catch {
      // 判据自己抛错（域外标量）→ 按「超限」处理：宁可拒，不可放行。
      _ => LT_MAX_CONTAINER_BYTES + 1L
    }
  } else {
    @lib.encode_peak_bytes(
      payload_len.to_int64(),
      count.to_int64(),
      symbol_len.to_int64(),
      k.to_int64(),
    ) catch {
      _ => LT_MAX_CONTAINER_BYTES + 1L
    }
  }
  if peak > LT_MAX_CONTAINER_BYTES {
    let formula = if streams {
      "(payload + (K + 1) x symbol_len + 43 + count x (4 + symbol_len))"
    } else {
      "(payload + (K + 1) x symbol_len + 43 + 3 x count x (4 + symbol_len))"
    }
    "--payload \{payload_len} with --symbols \{k} --count \{count} and symbol_len=\{symbol_len} needs \{peak} bytes of working set \{formula}, above the limit of \{LT_MAX_CONTAINER_BYTES}; encode a smaller payload, lower --count, or raise --symbols so that each symbol is shorter"
  } else {
    ""
  }
}

///|
/// `SourceBlock::from_bytes` 的切块长度 `ceil(len / k)`（至少 1），用于在
/// **构造源块之前**就能算出容器大小（LT9）。两处必须用同一个式子，否则
/// 守卫看到的 `symbol_len` 与真正写进头部的那个不是一个数。
fn symbol_len_ceil(len : Int32, k : Int32) -> Int32 {
  if k < 1 {
    return 1
  }
  let mut symbol_len = len / k
  if len % k != 0 {
    symbol_len = symbol_len + 1
  }
  if symbol_len < 1 {
    1
  } else {
    symbol_len
  }
}

///|
/// `--symbols` 的上界守卫（LT-K，2026-11-11 审计）。
///
/// 修复前 `--symbols` 只判了下界（`>= 1`），上界留给
/// `SourceBlock::from_bytes` 里的 `SourceTooLarge`：
///
/// ```
/// ltcode: cannot split input: source too large:
///         K=2147483647 exceeds the limit of 1048576 source symbols
/// exit 3
/// ```
///
/// 两个毛病：退出码按「输入非法」（3）报，而这是**用法错误**（2）——
/// `--count` 越界就是按 2 报的，同一个域的两个参数走了两条路；文案把话
/// 推到「切不开输入」上，读起来像 `--input` 有问题，而该改的是 `--symbols`。
///
/// 与其它 guard 同形状：空串 = 没越界，调用方只管 `if !msg.is_empty()`。
pub fn symbols_bound_msg(k : Int32) -> String {
  let limit = @lib.max_source_symbols()
  if k > limit {
    "--symbols must be <= \{limit} (got \{k}); split the file into several parts and encode them separately"
  } else {
    ""
  }
}

///|
/// `encode`：读文件 → 切块 → 编码 N 个符号 → 写自描述容器。
fn cmd_encode(args : Args) -> Unit {
  // LT-F：未知选项 / 位置参数先拒（笔误的键会让核对项静默失效）
  let unk = unknown_arg_error(args, "encode")
  if !unk.is_empty() {
    arg_error(unk)
    exit_usage()
    return
  }
  let input = match args.str("input") {
    None => {
      arg_error("encode needs --input")
      exit_usage()
      return
    }
    Some(v) => v
  }
  let k = match req_int(args, "symbols", "encode needs --symbols K") {
    None => {
      exit_usage()
      return
    }
    Some(v) => v
  }
  if k < 1 {
    arg_error("--symbols must be >= 1")
    exit_usage()
    return
  }
  // LT-K：上界也在用法层判，别让 `SourceBlock::from_bytes` 用「切不开输入」
  // 的文案 + 退出码 3 去说一个用法错误。
  let k_over = symbols_bound_msg(k)
  if !k_over.is_empty() {
    arg_error(k_over)
    exit_usage()
    return
  }
  // LT38（2026-11-26 审计）：`--out ""` 是「**给了**一个空路径」，不是
  // 「没给」。修复前它回退成 `<input>.ltc`（默认名），于是脚本里
  // `--out "$VAR"` 而 `VAR` 为空时，容器被静默写到了别处并覆盖同名文件，
  // exit 仍是 0。空路径必然写不成，在用法层点名，别让它落到默认名上。
  let out_path = match resolve_out_path(args, "out", "\{input}.ltc") {
    Some(v) => v
    None => {
      let msg = out_path_error(args, "out").unwrap_or(
        "--out needs a non-empty path",
      )
      arg_error(msg)
      exit_usage()
      return
    }
  }
  let seed = match opt_seed(args) {
    None => {
      exit_usage()
      return
    }
    Some(v) => v
  }
  // 默认 count = ceil(K * 1.5)：够本项目的默认参数成功，又不至于大得离谱。
  //
  // LT-H1：默认值与 LC-1 的上限会在 K 很大时相撞。那种情况下必须说清
  // 「这是默认值」—— 修复前直接复用显式分支的文案，于是用户收到
  // `--count must be <= 1000000 (got 1050001)`，而他根本没传 --count。
  let mut count_was_default = false
  let count = match args.int("count") {
    Absent => {
      count_was_default = true
      default_count(k)
    }
    Invalid(raw) => {
      arg_error(num_error("--count", "an integer", raw))
      exit_usage()
      return
    }
    Present(v) => v
  }
  if count < 0 {
    arg_error("--count must be >= 0")
    exit_usage()
    return
  }
  // LC-1：巨大 count 会让 enc.symbols 挂死（实测 120s 不终止），量级
  // 上限拒绝而不是坐进无界分配。
  if count > LT_MAX_COUNT {
    arg_error(
      if count_was_default {
        default_count_overflow_msg(k)
      } else {
        explicit_count_overflow_msg(count)
      },
    )
    exit_usage()
    return
  }
  let data = match read_file(input) {
    None => {
      arg_error("cannot read input file '\{input}'")
      exit_bad_input()
      return
    }
    Some(d) => d
  }
  // LT9 + LT30 + LT47 + LT55：预算轴是**峰值工作集**
  // `payload + (K+1) × symbol_len + 43 + 3 × count × (4 + symbol_len)`，
  // 不是容器字节。LT9 只量容器，于是 `--count 0` 把这条轴钉死在 43 字节
  // （1.1 GiB 输入放行、峰值 2219.5 MiB）；`--symbols 1 --count 2` 配
  // 500 MiB 输入给出「合法容器」但峰值 4009.2 MiB。判据必须在
  // `SourceBlock::from_bytes` 与 `enc.symbols` **之前** —— 那两个才是
  // 分配点，拒绝的价值就在于一次都不分配（实测无守卫时 60 s、RSS 5.8 GB）。
  let bytes_msg = encode_peak_bound_msg(
    data.length(),
    count,
    symbol_len_ceil(data.length(), k),
    k,
  )
  if !bytes_msg.is_empty() {
    arg_error(bytes_msg)
    exit_usage()
    return
  }
  let block = match @lib.SourceBlock::from_bytes(data, k) {
    Err(e) => {
      arg_error("cannot split input: \{@lib.error_text(e)}")
      exit_bad_input()
      return
    }
    Ok(b) => b
  }
  let enc = match
    @lib.Encoder::try_new(block, seed, @lib.default_c(), @lib.default_delta()) {
    Err(e) => {
      arg_error("cannot build encoder: \{@lib.error_text(e)}")
      exit_bad_input()
      return
    }
    Ok(e) => e
  }
  let needs_symbols = should_verify_solvability(count)
  let symbols : Array[@lib.Symbol] = if needs_symbols {
    enc.symbols(0, count)
  } else {
    []
  }
  // LT-53：两条写路径按**同一个谓词**分派（`should_verify_solvability`），
  // 因此「末尾要不要验算」与「要不要物化符号」不可能漂移成两套判断。
  //
  // - `count <= 4096`：末尾验算要拿符号实体去试解，符号区本来就得在内存里，
  //   走 `pack_container`（峰值口径由 `encode_peak_bound_msg` 的 3 倍判据管）；
  // - 其余（含 `--count 0`）：不验算，走 `pack_container_streaming` ——
  //   符号体就地写进容器，峰值少掉符号区与 `Bytes` 副本两份。
  //
  // 容器字节在两条路径上**逐字节相同**（`src/pack_streaming_test.mbt` 的
  // 420 格网格），所以这里换路径对产物是零变化，只有内存口径变了。
  // LT20：`pack_container` 做前置校验（payload <= K x symbol_len、每个符号体
  // 长度 == symbol_len）。CLI 这条路径的两个量同源（`data` 既切块又算哈希），
  // 所以它在正常输入上恒不触发；真触发说明有 bug，按输入错误（exit 3）报
  // 出来比静默写出坏容器好。
  let packed = if needs_symbols {
    @lib.pack_container(
      block,
      seed,
      data,
      @lib.default_c(),
      @lib.default_delta(),
      symbols,
    ) catch {
      e => {
        arg_error("cannot pack container: \{@lib.error_text(e)}")
        exit_bad_input()
        return
      }
    }
  } else {
    // LT-59：参数不再传 —— 头部两个字节直接取编码器建分布时用的量化值。
    @lib.pack_container_streaming(enc, data, 0, count) catch {
      e => {
        arg_error("cannot pack container: \{@lib.error_text(e)}")
        exit_bad_input()
        return
      }
    }
  }
  match write_file(out_path, packed) {
    None => {
      arg_error("cannot write '\{out_path}'")
      exit_bad_input()
      return
    }
    Some(_) => ()
  }
  println(
    "encoded \{data.length()} bytes -> K=\{k} symbol_len=\{block.symbol_len} symbols=\{count} seed=\{seed}",
  )
  println("out: \{out_path} (\{packed.length()} bytes)")
  // `--count 0` 的语义（LT-4）：容器结构完好但一个符号都没有。
  // 这种容器**永远**解不出来，所以产出这一侧必须说清楚，而不是让调用方
  // 拿到一个"encode 成功、decode 永远 INCOMPLETE"的文件回去猜。
  // 不改成 exit 2 的理由见 README「`--count 0` 的语义」：0 是良定义的下界
  // （"先建头部、符号之后再补"），拒绝它会把可表达的请求变成不可表达；
  // 该给的警告在产出侧给足就够了。
  let note = encode_note(count)
  if !note.is_empty() {
    println(note)
  } else if should_verify_solvability(count) {
    // LT1（2026-11-12 followup）：末尾可解性验算。
    //
    // 默认 `--count` 对小 K 不保证可解，而修复前 `encode` 对这件事完全沉默：
    // 用户拿到一个「encode 成功、decode 必然 INCOMPLETE」的容器，没有任何
    // 线索说明是参数问题还是实现问题。这里用同一个解码器试解一次，解不出
    // 就**如实说**。
    //
    // 三条纪律：
    // 1. 退出码不动 —— 容器本身完全合法（README「`--count 0` 的语义」已经
    //    论证过「写得出 ≠ 一定解得开」，这条提示与那条同源）；
    // 2. stdout 只多这一行，且只在解不出时多；
    // 3. `encode_note` 的零符号提示优先（`else if`）：两条同时出现会让人
    //    分不清到底是"没符号"还是"符号不够"。
    let hint = verify_solvability(seed, k, block.symbol_len, symbols) catch {
      // 验算自己出错不该改变 `encode` 的结论：容器已写好、退出码仍 0。
      _ => ""
    }
    if !hint.is_empty() {
      println(hint)
    }
  }
  exit_ok()
}

///|
/// `decode`：读容器 → 剥皮 → 成功写出原文，失败打印缺项并退出码 1。
fn cmd_decode(args : Args) -> Unit {
  // LT-F：这条命令的 `--symbols` / `--seed` 是**可选核对项**，笔误的键
  // （`--seedx`）会让核对静默失效 —— 最典型的"命令行看着成功、检查没跑"。
  let unk = unknown_arg_error(args, "decode")
  if !unk.is_empty() {
    arg_error(unk)
    exit_usage()
    return
  }
  let input = match args.str("input") {
    None => {
      arg_error("decode needs --input")
      exit_usage()
      return
    }
    Some(v) => v
  }
  // LT38（2026-11-26 审计）：`--out ""` 绝不许回退成默认名 `decoded.bin`。
  // 那是 CWD 下的一个**具体文件**，回退等于静默覆盖用户手上已有的同名文件
  // 且 exit 0。空路径报用法错误，缺项才走默认名（LT31 契约不变）。
  let out_path = match resolve_out_path(args, "out", "decoded.bin") {
    Some(v) => v
    None => {
      let msg = out_path_error(args, "out").unwrap_or(
        "--out needs a non-empty path",
      )
      arg_error(msg)
      exit_usage()
      return
    }
  }
  let data = match read_file(input) {
    None => {
      arg_error("cannot read input file '\{input}'")
      exit_bad_input()
      return
    }
    Some(d) => d
  }
  let container = @lib.unpack_container(data) catch {
    e => {
      arg_error("not a ltcode container: \{@lib.error_text(e)}")
      exit_bad_input()
      return
    }
  }
  // --symbols / --seed 是可选核对项：文件自描述，给了就必须一致。
  // 给了垃圾（`--symbols abc` / `--seed abc` / `--seed -1`）是用法错误，
  // 不是"这一项没给" —— 静默忽略等于让核对项形同虚设。
  match args.int("symbols") {
    Absent => ()
    Invalid(raw) => {
      arg_error(num_error("--symbols", "an integer", raw))
      exit_usage()
      return
    }
    Present(k) => {
      let msg = symbols_mismatch_msg(k, container.k)
      if !msg.is_empty() {
        arg_error(msg)
        exit_usage()
        return
      }
    }
  }
  match args.uint64("seed") {
    Absent => ()
    Invalid(raw) => {
      arg_error(num_error("--seed", "a decimal or 0x-prefixed hex number", raw))
      exit_usage()
      return
    }
    Present(s) => {
      let msg = seed_mismatch_msg(s, container.seed)
      if !msg.is_empty() {
        arg_error(msg)
        exit_usage()
        return
      }
    }
  }
  // **逐字节校验**由库内的 `decode_verified` 负责（PLAN §9）：
  // 剥皮本身发现不了「收到的符号互相矛盾」—— 一个被改过的度 1 符号
  // 会让解出来的源符号直接是错的，而解码仍然报 Complete。
  // 因此"成功"的定义里必须含哈希比对，且这个比对只在库里有**一份**实现
  // （CLI 不重复写一遍，否则迟早两边不一致）。
  // LT68（2026-12-03 变异审计）：写盘的字节**必须**是 `decode_verified_payload`
  // 刚核对过哈希的那一块。修复前这里是 `decode_verified` + 再一次
  // `reassemble(sources, container.payload_len)`；第二次的产物没有任何哈希
  // 覆盖它，把长度改成 `payload_len - 1` 就能让输出少一字节、exit 0、
  // 并照样打印 `(checksum verified)`，而 351 条测试全绿。
  let (result, verified) = @lib.decode_verified_payload(container) catch {
    @lib.CorruptionDetected(actual, expected) => {
      arg_error(
        "decoded payload FAILED checksum: got 0x\{actual.to_string(radix=16)}, expected 0x\{expected.to_string(radix=16)}",
      )
      println(
        "  this means the received symbols were corrupted or mixed from another encoding",
      )
      println("  the decoded bytes were NOT written to disk")
      exit_bad_input()
      return
    }
    e => {
      arg_error("decode error: \{@lib.error_text(e)}")
      exit_bad_input()
      return
    }
  }
  match result {
    @lib.Complete(_) => {
      // LT68：不再自己 reassemble —— 少一字节这类偏差在结构上不可构造。
      let bytes = match verified {
        Some(b) => b
        None =>
          abort("internal: Complete must carry the checksum-verified bytes")
      }
      match write_file(out_path, bytes) {
        None => {
          arg_error("cannot write '\{out_path}'")
          exit_bad_input()
          return
        }
        Some(_) => ()
      }
      println(
        "decoded OK: K=\{container.k} symbols=\{container.symbols.length()} payload=\{bytes.length()} bytes (checksum verified)",
      )
      println("out: \{out_path}")
      exit_ok()
    }
    @lib.Incomplete(_, missing) => {
      println(
        "decode INCOMPLETE: need more symbols (missing \{missing.length()} of \{container.k} source symbols)",
      )
      // LT35（2026-11-24 审计）：这一行**必须有界**。`missing.length()` 的域
      // 是 K（`max_source_symbols()` = `1 << 20`），而 `--count 0` 这种
      // 「结构完好但没有符号」的容器（43 字节，README 明确承认它合法）
      // 会让缺失集是全部 K 个下标。修复前实测 43 字节输入 → 7,277,598 字节
      // stdout。只列前 `LT_MAX_LISTED_MISSING` 项，剩下的**如实计数**。
      let (shown, omitted) = missing_preview(missing, LT_MAX_LISTED_MISSING)
      println("missing indices: \{shown}")
      if omitted > 0 {
        println(
          "  (\{omitted} more indices not listed; this line is capped at \{LT_MAX_LISTED_MISSING} entries so it cannot grow with K)",
        )
      }
      // LT18（2026-11-17 审计）：域内篡改头部参数（`c_q` → 101/255 等）也会
      // 落到这里 —— 子集全变，剥皮卡住。**结论仍然是 `Incomplete`**：LT 没有
      // 逐符号校验和，而载荷哈希只能在 `Complete` 之后才算，因此「参数与符号
      // 不匹配」与「符号不够」在信息上不可区分，把它们混成一个 `Corrupted`
      // 会让真正的"再发几个符号就行"也变成"丢弃重传"。
      //
      // 能做的是**让诊断可操作**：符号数已经 >= K 却仍然剥皮卡住时（正常
      // overhead>=1 很少全卡），多给一行，把两种可能和各自的下一步都说出来。
      let note = stall_note(container.symbols.length(), container.k)
      if !note.is_empty() {
        println(note)
      }
      exit_incomplete()
    }
  }
}

///|
/// 呈现缺失下标时最多列出几个（LT35，2026-11-24 审计）。
///
/// 取值依据不是「好看」：README / DEMO 里逐字引用的 `K=100` 例子有 51 个
/// 缺失下标，上限必须 ≥ 51 才能让那些片段保持逐字节不变；64 是 2 的幂，
/// 留了一点余量，同时把单行长度钉在「几百字符」这个量级。
pub const LT_MAX_LISTED_MISSING : Int32 = 64

///|
/// 把缺失下标渲染成**有界**的一段文本，返回 `(文本, 省略个数)`。
///
/// 为什么要这个函数（LT35，2026-11-24 审计）：
///
/// - **现象**：`--symbols 1048576 --count 0` 写出的容器只有 **43 字节**
///   （README 明确说这种容器结构完好、合法），而 `decode` 把 `missing`
///   里 1,048,576 个下标全铺在一行 —— 实测 stdout 7,277,598 字节、
///   单行 6,888,889 字符，放大 **≈ 1.7e5 倍**。解码本身 1.3 s，输出占了
///   绝大部分墙钟，而这一行没有任何调用方需要读完。
/// - **根因**：`missing` 的长度域就是 `K`（上界 `max_source_symbols()`
///   = `1 << 20`），而渲染路径 `join_ints(missing)` 与这个域成正比，
///   全链路没有上限 —— 与 LT33 / lincheck LC-31 同族（把输入规模映射成
///   控制台输出的路径）。
/// - **修法**：只列前 `limit` 项，并把**真实**省略个数原样返回；调用方
///   必须把它说出来。「省略个数」不能藏：静默截断会让调用方以为缺失
///   就这么多，那是本次要消灭的那类谎报。
///
/// `limit < 0` 按 0 处理（只声明省略、不列任何下标）。
pub fn missing_preview(
  missing : Array[Int32],
  limit : Int32,
) -> (String, Int32) {
  let cap = if limit < 0 { 0 } else { limit }
  let shown = if missing.length() < cap { missing.length() } else { cap }
  let kept : Array[Int32] = []
  for i = 0; i < shown; i = i + 1 {
    kept.push(missing[i])
  }
  (join_ints(kept), missing.length() - shown)
}

///|
/// `simulate`：单点成功率。
fn cmd_simulate(args : Args) -> Unit {
  let unk = unknown_arg_error(args, "simulate")
  if !unk.is_empty() {
    arg_error(unk)
    exit_usage()
    return
  }
  let k = match req_int(args, "symbols", "simulate needs --symbols K") {
    None => {
      exit_usage()
      return
    }
    Some(v) => v
  }
  let overhead = match
    req_double(args, "overhead", "simulate needs --overhead O") {
    None => {
      exit_usage()
      return
    }
    Some(v) => v
  }
  let trials = match opt_int(args, "trials", 100) {
    None => {
      exit_usage()
      return
    }
    Some(v) => v
  }
  let seed = match opt_seed(args) {
    None => {
      exit_usage()
      return
    }
    Some(v) => v
  }
  let symbol_len = match opt_int(args, "symbol-len", 4) {
    None => {
      exit_usage()
      return
    }
    Some(v) => v
  }
  if k < 1 || trials < 1 || symbol_len < 1 {
    arg_error("--symbols/--trials/--symbol-len must be >= 1")
    exit_usage()
    return
  }
  if overhead <= 0.0 {
    arg_error("--overhead must be > 0")
    exit_usage()
    return
  }
  // LT-B：量级上限。修复前 overhead 2500000 / 1e300、trials 2147483647、
  // symbol-len 2000000000 都会让这条命令挂死（实测 40~60 秒不终止）。
  // LT2：`--symbols` 的域上界同在这条路径上（修复前它漏在这里，同一个值在
  // encode 上 exit 2、在这里 exit 3 且文案说「source too large」）。
  let too_big = check_metric_magnitudes(k, [overhead], trials, symbol_len)
  if !too_big.is_empty() {
    arg_error(too_big)
    exit_usage()
    return
  }
  let point = @lib.decode_success_rate(
    k,
    overhead,
    trials,
    seed,
    symbol_len,
    @lib.default_c(),
    @lib.default_delta(),
  ) catch {
    e => {
      arg_error("simulate failed: \{@lib.error_text(e)}")
      exit_bad_input()
      return
    }
  }
  println(
    "simulate  K=\{k}  c=\{@lib.format_fixed(@lib.default_c(), 2)}  delta=\{@lib.format_fixed(@lib.default_delta(), 2)}  trials=\{trials}  seed=\{seed}  symbol_len=\{symbol_len}",
  )
  println("")
  println("  overhead  received  successes  rate")
  let sb = StringBuilder()
  sb.write_string("  ")
  sb.write_string(@lib.format_fixed(point.overhead, 2))
  sb.write_string("      ")
  sb.write_string(point.received.to_string())
  sb.write_string("        ")
  sb.write_string(point.successes.to_string())
  sb.write_char('/')
  sb.write_string(point.trials.to_string())
  sb.write_string("      ")
  sb.write_string(@lib.format_fixed(point.rate, 3))
  println(sb.to_string())
  exit_ok()
}

///|
/// `curve`：整条曲线。
fn cmd_curve(args : Args) -> Unit {
  let unk = unknown_arg_error(args, "curve")
  if !unk.is_empty() {
    arg_error(unk)
    exit_usage()
    return
  }
  let k = match req_int(args, "symbols", "curve needs --symbols K") {
    None => {
      exit_usage()
      return
    }
    Some(v) => v
  }
  let spec = match args.str("overheads") {
    None => {
      arg_error("curve needs --overheads a,b,c")
      exit_usage()
      return
    }
    Some(v) => v
  }
  // LT-3：非法项必须报错，不能静默丢掉（`1.0,abc,1.5` 只跑两行是欺骗）
  let overheads = match parse_overheads_strict(spec) {
    Ok(v) => v
    Err(bad) => {
      arg_error("--overheads '\{bad}' is not a positive number")
      exit_usage()
      return
    }
  }
  if overheads.length() == 0 {
    arg_error("--overheads must list at least one positive number")
    exit_usage()
    return
  }
  let trials = match opt_int(args, "trials", 100) {
    None => {
      exit_usage()
      return
    }
    Some(v) => v
  }
  let seed = match opt_seed(args) {
    None => {
      exit_usage()
      return
    }
    Some(v) => v
  }
  let symbol_len = match opt_int(args, "symbol-len", 4) {
    None => {
      exit_usage()
      return
    }
    Some(v) => v
  }
  if k < 1 || trials < 1 || symbol_len < 1 {
    arg_error("--symbols/--trials/--symbol-len must be >= 1")
    exit_usage()
    return
  }
  // LT-B：逐个 overhead 查量级（`1.0,2500000` 这种混在列表里的值同样致命）
  // LT2：`--symbols` 的域上界也在同一条路径上（逐项查之前先查 K）。
  let too_big = check_metric_magnitudes(k, overheads, trials, symbol_len)
  if !too_big.is_empty() {
    arg_error(too_big)
    exit_usage()
    return
  }
  let points = @lib.evaluate(
    k,
    overheads,
    trials,
    seed,
    symbol_len,
    @lib.default_c(),
    @lib.default_delta(),
  ) catch {
    e => {
      arg_error("curve failed: \{@lib.error_text(e)}")
      exit_bad_input()
      return
    }
  }
  println(
    "curve  K=\{k}  c=\{@lib.format_fixed(@lib.default_c(), 2)}  delta=\{@lib.format_fixed(@lib.default_delta(), 2)}  trials=\{trials}  seed=\{seed}  symbol_len=\{symbol_len}",
  )
  println("")
  println("  overhead  received  successes  rate")
  for p in points {
    let sb = StringBuilder()
    sb.write_string("  ")
    sb.write_string(@lib.format_fixed(p.overhead, 2))
    sb.write_string("      ")
    sb.write_string(p.received.to_string())
    sb.write_string("        ")
    sb.write_string(p.successes.to_string())
    sb.write_char('/')
    sb.write_string(p.trials.to_string())
    sb.write_string("      ")
    sb.write_string(@lib.format_fixed(p.rate, 3))
    println(sb.to_string())
  }
  exit_ok()
}

///|
/// `distcmp`：同一 K / overhead / 种子下，三种度数分布的成功率对照。
///
/// 这条命令存在的意义是让「鲁棒孤波的 τ 尖峰到底有没有用」变成一个
/// 可以被任何人当场复现的实验，而不是文档里的一句断言。
fn cmd_distcmp(args : Args) -> Unit {
  let unk = unknown_arg_error(args, "distcmp")
  if !unk.is_empty() {
    arg_error(unk)
    exit_usage()
    return
  }
  let k = match req_int(args, "symbols", "distcmp needs --symbols K") {
    None => {
      exit_usage()
      return
    }
    Some(v) => v
  }
  let overhead = match
    req_double(args, "overhead", "distcmp needs --overhead O") {
    None => {
      exit_usage()
      return
    }
    Some(v) => v
  }
  let trials = match opt_int(args, "trials", 100) {
    None => {
      exit_usage()
      return
    }
    Some(v) => v
  }
  let seed = match opt_seed(args) {
    None => {
      exit_usage()
      return
    }
    Some(v) => v
  }
  let symbol_len = match opt_int(args, "symbol-len", 4) {
    None => {
      exit_usage()
      return
    }
    Some(v) => v
  }
  if k < 1 || trials < 1 || symbol_len < 1 || overhead <= 0.0 {
    arg_error("--symbols/--trials/--symbol-len must be >= 1, --overhead > 0")
    exit_usage()
    return
  }
  // LT-B：`distcmp` 把同一个 (K, overhead, trials) 跑**三种**分布，因此它
  // 对这几个参数的敏感度是 simulate 的数倍 —— 同一个守卫值在这里尤其不能
  // 漏。LT2：`--symbols` 的域上界也在同一条路径上。
  //
  // LT14（2026-11-17）：上面那句「三倍」修复前只是注释，守卫一个系数都没
  // 乘。实测 release native 同参数（K=1000/oh=1.2/trials=500）是 simulate
  // 的 **1.94×**（7627 vs 14828 ms；ideal/fixed5 不建鲁棒孤波表、剥皮更早
  // 卡死，所以不到 3×）。预算按 **2×** 记账，保守覆盖实测值；报错文案会
  // 写明「charged 2x」。
  let too_big = check_metric_magnitudes_scaled(
    k,
    [overhead],
    trials,
    symbol_len,
    2,
  )
  if !too_big.is_empty() {
    arg_error(too_big)
    exit_usage()
    return
  }
  let rows = @lib.distribution_comparison(k, overhead, trials, seed, symbol_len) catch {
    e => {
      arg_error("distcmp failed: \{@lib.error_text(e)}")
      exit_bad_input()
      return
    }
  }
  println(
    "distcmp  K=\{k}  overhead=\{@lib.format_fixed(overhead, 2)}  trials=\{trials}  seed=\{seed}  symbol_len=\{symbol_len}",
  )
  println("")
  println("  distribution          successes  rate")
  for _, (name, p) in rows {
    let sb = StringBuilder()
    sb.write_string("  ")
    sb.write_string(name)
    // 对齐到 22 列
    let pad = 22 - name.length()
    if pad > 0 {
      sb.write_string(String::make(pad, ' '))
    }
    sb.write_string(p.successes.to_string())
    sb.write_char('/')
    sb.write_string(p.trials.to_string())
    let shown = "\{p.successes}/\{p.trials}"
    let pad2 = 11 - shown.length()
    if pad2 > 0 {
      sb.write_string(String::make(pad2, ' '))
    }
    sb.write_string(@lib.format_fixed(p.rate, 3))
    println(sb.to_string())
  }
  exit_ok()
}

///|
/// 解析 `"1.0,1.1,1.2"`，**非法项导致整条命令失败**（LT-3）。
///
/// 旧实现在 `catch { _ => () }` 里把非法段静默丢掉：`--overheads 1.0,abc,1.5`
/// 只跑两行、exit 0、不吭一声。那不是一个"部分成功"，而是**一次假的实验**
/// —— 用户以为曲线覆盖了三个点，实际只有两个。度量工具最不能做的就是
/// 悄悄缩小自己的工作范围。
///
/// 返回 `Err(token)` 时 `token` 是**原始片段**（trim 过，但保留用户写的样子），
/// 这样报错能说"`--overheads 的 'abc' 不是正数`"，用户不用回去数逗号。
pub fn parse_overheads_strict(spec : String) -> Result[Array[Double], String] {
  let out : Array[Double] = []
  // 空串给空列表：`split` 对空串返回一个空元素，那是"什么都没写"，
  // 不是"写了一个空的项"。子命令随后报 "--overheads must list at least one"。
  if spec.trim().to_owned().is_empty() {
    return Ok(out)
  }
  for part in spec.split(",") {
    let trimmed = part.trim().to_owned()
    // 其余情况下空段（"1.0,,1.5" 或多余逗号）是错：既不是"省略"也不是"默认"
    if trimmed.is_empty() {
      return Err("(empty)")
    }
    let v = match parse_finite_double(trimmed) {
      Some(v) => v
      None => return Err(trimmed)
    }
    if v <= 0.0 {
      return Err(trimmed)
    }
    out.push(v)
  }
  Ok(out)
}

///|
/// 宽松包装：非法项仍然丢弃，但只给**确实想丢弃**的调用方用。
///
/// 保留是因为它对"尽力而为"的输入清洗仍然有用；但子命令**不许**用它
/// —— `cmd_curve` 走 `parse_overheads_strict`。这条注释就是那两个函数
/// 之间唯一的区别说明，改的人不该两边都改。
pub fn parse_overheads(spec : String) -> Array[Double] {
  let out : Array[Double] = []
  for part in spec.split(",") {
    let trimmed = part.trim().to_owned()
    if !trimmed.is_empty() {
      match parse_finite_double(trimmed) {
        Some(v) => if v > 0.0 { out.push(v) }
        None => ()
      }
    }
  }
  out
}

///|
pub fn join_ints(values : Array[Int32]) -> String {
  let sb = StringBuilder()
  for i, v in values {
    if i > 0 {
      sb.write_char(',')
    }
    sb.write_string(v.to_string())
  }
  sb.to_string()
}

///|
fn read_file(path : String) -> Bytes? {
  Some(@fs.read_file_to_bytes(path)) catch {
    _ => None
  }
}

///|
fn write_file(path : String, data : Bytes) -> Unit? {
  try {
    @fs.write_bytes_to_file(path, data)
    Some(())
  } catch {
    _ => None
  }
}
