///|
/// LT code 基准台 —— **先量后改**的唯一出处。
///
/// 为什么放在仓库里而不是临时脚本：基线表、每一处改动的 before/after、
/// 以及「编码字节逐位不变」的证明，都必须能被任何人在同一台机器上用
/// 同一条命令复现。临时脚本做不到这件事，而本项目全部结论都建立在
/// 「可复现」上（README 的第一条纪律）。
///
/// 用法（三个后端同一份源码）：
///
/// ```text
/// moon run bench --target native -- --job encode --k 1000 --overhead 1.2 --symbol-len 64
/// moon run bench --target wasm   -- --job table  --quick
/// ```
///
/// ## 计时口径
///
/// `@cbench.monotonic_clock_start/end`（三后端都有：wasm/wasm-gc 走
/// `__moonbit_time_unstable`，js 走 `performance.now()`）。每格跑
/// `--reps` 轮取**最小值**：最小值是最不受调度噪声污染的那个统计量，
/// 而这里要比的是「同一段代码改前改后」，不是「典型用户体验」。
///
/// ## 诚实性
///
/// 每格只报**它自己**的数字。不做加权平均、不报"综合提升"——
/// 一条路径变快 100 倍、另一条变慢 2 倍，聚合成一个数只会把它藏起来。

///|
/// 防优化汇：把结果累进来，`main` 末尾打印它。
///
/// 不用 `ignore(x)`：`ignore` 之后编译器仍然可以把整段计算删掉（结果没人用）。
/// 累加进一个跨调用可见的槽是唯一可靠的办法。
struct Sink {
  mut v : UInt64
}

///|
let bench_sink : Sink = { v: 0UL, }

///|
fn sink_add(x : UInt64) -> Unit {
  bench_sink.v = bench_sink.v ^ (x * 0x9E3779B97F4A7C15UL)
}

///|
fn sink_bytes(b : Bytes) -> Unit {
  sink_add(b.length().to_uint64())
  if b.length() > 0 {
    sink_add(b[0].to_uint64())
    sink_add(b[b.length() - 1].to_uint64())
  }
}

///|
/// 单调时钟：自起点起的微秒数。
fn since_us(t : @cbench.Timestamp) -> Double {
  @cbench.monotonic_clock_end(t)
}

///|
/// 一个测量结果：最小耗时（µs）、中位耗时（µs）、重复轮数。
struct Meas {
  min_us : Double
  med_us : Double
  reps : Int32
}

///|
fn empty_meas() -> Meas {
  { min_us: -1.0, med_us: -1.0, reps: 0, }
}

///|
/// 跑 `reps` 轮 `body`，返回最小值与中位数。
///
/// `body` 必须有**可观测的副作用**（见 `sink_add`），否则优化器可能把它
/// 整个删掉 —— 那时量到的是空循环。
fn measure(reps : Int32, body : () -> Unit) -> Meas {
  if reps < 1 {
    return empty_meas()
  }
  let samples : Array[Double] = []
  for i = 0; i < reps; i = i + 1 {
    let t = @cbench.monotonic_clock_start()
    body()
    samples.push(since_us(t))
  }
  let mut lo = samples[0]
  for s in samples {
    if s < lo {
      lo = s
    }
  }
  samples.sort()
  { min_us: lo, med_us: samples[samples.length() / 2], reps, }
}

///|
/// 确定性 payload：长度 `len` 的字节，全部由 `splitmix64` 派生。
///
/// 不用 `@lib.random_sources`：那条路径本身就在被测范围里（它每字节一次
/// `next_below(256)`），拿它造数据会把被测成本混进测量。
fn make_payload(seed : UInt64, len : Int32) -> Bytes {
  let out : FixedArray[Byte] = FixedArray::make(len, b'\x00')
  let mut x = seed
  let mut i = 0
  while i < len {
    x = @lib.splitmix64(x)
    out[i] = (x & 0xFFUL).to_byte()
    i = i + 1
  }
  Bytes::from_array(out)
}

///|
fn fmt_us(us : Double) -> String {
  if us < 0.0 {
    "n/a"
  } else if us >= 1000000.0 {
    @lib.format_fixed(us / 1000000.0, 3) + "s"
  } else if us >= 1000.0 {
    @lib.format_fixed(us / 1000.0, 3) + "ms"
  } else {
    @lib.format_fixed(us, 1) + "us"
  }
}

///|
fn fmt_ratio(before : Double, after : Double) -> String {
  if after <= 0.0 || before <= 0.0 {
    "n/a"
  } else if before / after >= 10.0 {
    @lib.format_fixed(before / after, 1) + "x"
  } else {
    @lib.format_fixed(before / after, 2) + "x"
  }
}

///|
/// 参数表：极简，只认 `--key value`。
struct Opts {
  job : String
  k : Int32
  overhead : Double
  symbol_len : Int32
  trials : Int32
  reps : Int32
  quick : Bool
}

///|
fn default_opts() -> Opts {
  {
    job: "table",
    k: 1000,
    overhead: 1.2,
    symbol_len: 64,
    trials: 10,
    reps: 5,
    quick: false,
  }
}

///|
fn int_of(s : String) -> Int32 {
  let mut v = 0
  for c in s {
    let code = c.to_int()
    if code >= 48 && code <= 57 {
      v = v * 10 + (code - 48)
    }
  }
  v
}

///|
fn double_of(s : String) -> Double {
  let mut ip = 0
  let mut frac = 0
  let mut scale = 1
  let mut seen_dot = false
  for c in s {
    let code = c.to_int()
    if code == 46 {
      seen_dot = true
    } else if code >= 48 && code <= 57 {
      if seen_dot {
        frac = frac * 10 + (code - 48)
        scale = scale * 10
      } else {
        ip = ip * 10 + (code - 48)
      }
    }
  }
  ip.to_double() + frac.to_double() / scale.to_double()
}

///|
fn parse_opts(argv : Array[String]) -> Opts {
  let mut o = default_opts()
  let mut i = 0
  while i < argv.length() {
    let a = argv[i]
    if a == "--quick" {
      o = { ..o, quick: true, }
      i = i + 1
      continue
    }
    if i + 1 < argv.length() {
      let v = argv[i + 1]
      if a == "--job" {
        o = { ..o, job: v, }
      } else if a == "--k" {
        o = { ..o, k: int_of(v), }
      } else if a == "--overhead" {
        o = { ..o, overhead: double_of(v), }
      } else if a == "--symbol-len" {
        o = { ..o, symbol_len: int_of(v), }
      } else if a == "--trials" {
        o = { ..o, trials: int_of(v), }
      } else if a == "--reps" {
        o = { ..o, reps: int_of(v), }
      }
      i = i + 2
      continue
    }
    i = i + 1
  }
  o
}

///|
fn pad(s : String, w : Int32) -> String {
  if s.length() >= w {
    s
  } else {
    s + String::make(w - s.length(), ' ')
  }
}

///|
fn print_row(job : String, o : Opts, m : Meas) -> Unit {
  println(
    "\{pad(job, 14)} K=\{pad(o.k.to_string(), 7)} oh=\{pad(@lib.format_fixed(o.overhead, 2), 4)} sl=\{pad(o.symbol_len.to_string(), 5)}  min=\{pad(fmt_us(m.min_us), 10)}  med=\{fmt_us(m.med_us)}",
  )
}

// ===========================================================================
// 被测路径。每一条都拆成「准备」与「计时体」两段：
// 准备（造 payload、切块、建编码器、算好收到的符号）在计时之外，
// 计时体只含要比较的那一段。否则改解码器的收益会被编码器的常数稀释掉。
// ===========================================================================

///|
/// `encode`：建编码器（O(K) 建 CDF 表）+ 生成 `count` 个符号。
///
/// 覆盖 `robust_soliton_checked` + `Encoder::symbols`（每符号一次度数采样、
/// 一次 Floyd 子集、d 次 XOR、一次 `Bytes::from_array` 拷贝）。
fn bench_encode(o : Opts) -> Meas {
  let payload = make_payload(0x1234UL, o.k * o.symbol_len)
  let count = @lib.received_count(o.k, o.overhead)
  let block = match @lib.SourceBlock::from_bytes(payload, o.k) {
    Err(_) => return empty_meas()
    Ok(b) => b
  }
  let enc = match
    @lib.Encoder::new(
      block,
      @lib.default_seed(),
      @lib.default_c(),
      @lib.default_delta(),
    ) {
    Err(_) => return empty_meas()
    Ok(e) => e
  }
  measure(o.reps, fn() {
    let syms = enc.symbols(0, count)
    for s in syms {
      sink_bytes(s.data)
    }
  })
}

///|
/// `encode.stream`：流式打包（`pack_container_streaming`）—— 生产路径。
///
/// 与 `encode` 的差别：符号体就地写进容器，不物化 `Array[Symbol]`。
fn bench_encode_stream(o : Opts) -> Meas {
  let payload = make_payload(0x1234UL, o.k * o.symbol_len)
  let count = @lib.received_count(o.k, o.overhead)
  let block = match @lib.SourceBlock::from_bytes(payload, o.k) {
    Err(_) => return empty_meas()
    Ok(b) => b
  }
  let enc = match
    @lib.Encoder::new(
      block,
      @lib.default_seed(),
      @lib.default_c(),
      @lib.default_delta(),
    ) {
    Err(_) => return empty_meas()
    Ok(e) => e
  }
  measure(o.reps, fn() {
    let packed = @lib.pack_container_streaming(enc, payload, 0, count) catch {
      _ => return
    }
    sink_bytes(packed)
  })
}

///|
/// `decode`：收到 `count` 个符号后剥皮（**不含**编码成本）。
fn bench_decode(o : Opts) -> Meas {
  let payload = make_payload(0x1234UL, o.k * o.symbol_len)
  let count = @lib.received_count(o.k, o.overhead)
  let block = match @lib.SourceBlock::from_bytes(payload, o.k) {
    Err(_) => return empty_meas()
    Ok(b) => b
  }
  let enc = match
    @lib.Encoder::new(
      block,
      @lib.default_seed(),
      @lib.default_c(),
      @lib.default_delta(),
    ) {
    Err(_) => return empty_meas()
    Ok(e) => e
  }
  let received : Array[@lib.ReceivedSymbol] = []
  for s in enc.symbols(0, count) {
    received.push(@lib.ReceivedSymbol::{ index: s.index, data: s.data, })
  }
  let symbol_len = block.symbol_len
  measure(o.reps, fn() {
    let (res, stats) = @lib.decode_with_stats(
      @lib.default_seed(),
      o.k,
      symbol_len,
      received,
      @lib.default_c(),
      @lib.default_delta(),
    ) catch {
      _ => return
    }
    sink_add(stats.xor_bytes.to_uint64())
    sink_add(stats.subset_slots.to_uint64())
    match res {
      @lib.Complete(srcs) => sink_bytes(srcs[0])
      @lib.Incomplete(_, m) => sink_add(m.length().to_uint64())
    }
  })
}

///|
/// `curve`：一整条成功率曲线（`@lib.evaluate`）。
///
/// 与 `decode` 分开量：它的成本是 `trials × received` 而不是一次解码 ——
/// 它是 README 里所有数字的来源，改了解码器必须在这一条上重新校准。
fn bench_curve(o : Opts) -> Meas {
  measure(o.reps, fn() {
    let points = @lib.evaluate(
      o.k,
      [1.0, 1.05, 1.2, 1.5, 2.0],
      o.trials,
      @lib.default_seed(),
      o.symbol_len,
      @lib.default_c(),
      @lib.default_delta(),
    ) catch {
      _ => return
    }
    for p in points {
      sink_add(p.successes.to_uint64())
    }
  })
}

///|
/// `selfcheck`：四条不变式的端到端自检（往返 / 确定性 / 峰值界 / 校验和）。
///
/// 这一条的意义不是"快"，而是**每次改完都能一条命令确认语义没动**。
fn bench_selfcheck(o : Opts) -> Meas {
  let payload = make_payload(0x1234UL, o.k * o.symbol_len)
  let count = @lib.received_count(o.k, o.overhead)
  let block = match @lib.SourceBlock::from_bytes(payload, o.k) {
    Err(_) => return empty_meas()
    Ok(b) => b
  }
  let enc = match
    @lib.Encoder::new(
      block,
      @lib.default_seed(),
      @lib.default_c(),
      @lib.default_delta(),
    ) {
    Err(_) => return empty_meas()
    Ok(e) => e
  }
  let symbol_len = block.symbol_len
  measure(o.reps, fn() {
    // 1) 往返：encode → pack → unpack → decode_verified_payload → 逐字节
    let packed = @lib.pack_container_streaming(enc, payload, 0, count) catch {
      _ => return
    }
    let c = @lib.unpack_container(packed) catch { _ => return }
    let (res, verified) = @lib.decode_verified_payload(c) catch { _ => return }
    match res {
      @lib.Complete(_) =>
        match verified {
          Some(b) => if b == payload { sink_add(1UL) } else { sink_add(0UL) }
          None => sink_add(0UL)
        }
      @lib.Incomplete(_, m) => sink_add(m.length().to_uint64())
    }
    // 2) 确定性：同一 index 的符号体两次逐字节相同
    let a = enc.symbol(7)
    let b = enc.symbol(7)
    if a.data == b.data {
      sink_add(1UL)
    } else {
      sink_add(0UL)
    }
    // 3) 峰值界（判据在测试里，这里只让它参与计算）
    let peak = @lib.encode_peak_bytes_streaming(
      payload.length().to_int64(),
      count.to_int64(),
      symbol_len.to_int64(),
      o.k.to_int64(),
    ) catch {
      _ => 0L
    }
    sink_add(peak.to_uint64())
  })
}

///|
/// `randsrc`：`random_sources(seed, K, symbol_len)` —— 度量路径的造数据。
///
/// 它每字节一次 `next_below(256)`，是 `simulate` / `curve` 的固定成本之一。
fn bench_randsrc(o : Opts) -> Meas {
  measure(o.reps, fn() {
    let srcs = @lib.random_sources(@lib.default_seed(), o.k, o.symbol_len) catch {
      _ => return
    }
    for s in srcs {
      sink_bytes(s)
    }
  })
}

///|
/// `sample`：只做度数采样（`Distribution::sample`），N = count 次。
///
/// 与 `subset` 分开量：`subset` = `sample` + `floyd_subset`。二分的
/// log2(K) 次随机访问进 `cdf` 是 cache miss 的主嫌疑，必须单独看。
fn bench_sample(o : Opts) -> Meas {
  let count = @lib.received_count(o.k, o.overhead)
  let dist = match @lib.robust_soliton_checked(o.k, 0.1, 0.5) {
    Err(_) => return empty_meas()
    Ok(d) => d
  }
  let rng = @lib.Ltrng::new(@lib.default_seed())
  measure(o.reps, fn() {
    let mut acc = 0
    for i = 0; i < count; i = i + 1 {
      acc = acc + dist.sample(rng)
    }
    sink_add(acc.to_uint64())
  })
}

///|
/// `floyd`：只做 Floyd 子集（度数由固定 d 给定），N = count 次。
fn bench_floyd(o : Opts) -> Meas {
  let count = @lib.received_count(o.k, o.overhead)
  let rng = @lib.Ltrng::new(@lib.default_seed())
  let d = if o.trials > 0 { o.trials } else { 10 }
  measure(o.reps, fn() {
    let mut acc = 0
    for i = 0; i < count; i = i + 1 {
      let s = @lib.floyd_subset(rng, o.k, d)
      acc = acc + s.length()
    }
    sink_add(acc.to_uint64())
  })
}

///|
/// `subset.nodist`：`symbol_rng` + `floyd_subset`（固定 d），**不抽样**。
///
/// 用来把 `subset_for` 的成本拆成「建 rng」「抽样」「Floyd」三块。
fn bench_subset_nodist(o : Opts) -> Meas {
  let count = @lib.received_count(o.k, o.overhead)
  let d = if o.trials > 0 { o.trials } else { 10 }
  measure(o.reps, fn() {
    let mut acc = 0
    for i = 0; i < count; i = i + 1 {
      let rng = @lib.symbol_rng(@lib.default_seed(), i)
      acc = acc + @lib.floyd_subset(rng, o.k, d).length()
    }
    sink_add(acc.to_uint64())
  })
}

///|
/// `pack`：`pack_container`（array 版序列化器，pub API）。
///
/// 它逐字节 `out.push(...)` 进一个 `Array[Byte]`，于是容量按 1→2→4…倍增：
/// 一份 `count × (4 + symbol_len)` 的容器要经历约 log2(字节数) 次重新分配
/// 与整段拷贝，累计搬运 ≈ 2 × 容器体积。
fn bench_pack(o : Opts) -> Meas {
  let payload = make_payload(0x1234UL, o.k * o.symbol_len)
  let count = @lib.received_count(o.k, o.overhead)
  let block = match @lib.SourceBlock::from_bytes(payload, o.k) {
    Err(_) => return empty_meas()
    Ok(b) => b
  }
  let enc = match @lib.Encoder::new(block, @lib.default_seed(), 0.1, 0.5) {
    Err(_) => return empty_meas()
    Ok(e) => e
  }
  let syms = enc.symbols(0, count)
  measure(o.reps, fn() {
    let packed = @lib.pack_container(
      block,
      @lib.default_seed(),
      payload,
      0.1,
      0.5,
      syms,
    ) catch {
      _ => return
    }
    sink_bytes(packed)
  })
}

///|
/// `unpack`：`unpack_container`（反序列化）。
fn bench_unpack(o : Opts) -> Meas {
  let payload = make_payload(0x1234UL, o.k * o.symbol_len)
  let count = @lib.received_count(o.k, o.overhead)
  let block = match @lib.SourceBlock::from_bytes(payload, o.k) {
    Err(_) => return empty_meas()
    Ok(b) => b
  }
  let enc = match @lib.Encoder::new(block, @lib.default_seed(), 0.1, 0.5) {
    Err(_) => return empty_meas()
    Ok(e) => e
  }
  let packed = @lib.pack_container_streaming(enc, payload, 0, count) catch {
    _ => return empty_meas()
  }
  measure(o.reps, fn() {
    let c = @lib.unpack_container(packed) catch { _ => return }
    sink_add(c.symbols.length().to_uint64())
    sink_bytes(c.symbols[0].data)
  })
}

///|
/// `reasm`：`reassemble(K 个符号, payload_len)` —— 解码成功后拼回原文。
fn bench_reassemble(o : Opts) -> Meas {
  let payload = make_payload(0x1234UL, o.k * o.symbol_len)
  let block = match @lib.SourceBlock::from_bytes(payload, o.k) {
    Err(_) => return empty_meas()
    Ok(b) => b
  }
  let sources = block.sources
  let len = payload.length()
  measure(o.reps, fn() { sink_bytes(@lib.reassemble(sources, len)) })
}

///|
/// `dist.beta`：只算 `β = Σ(ρ+τ)`（一遍 O(K)）。
fn bench_dist_beta(o : Opts) -> Meas {
  measure(o.reps, fn() {
    sink_add(
      @lib.robust_beta(o.k, @lib.default_c(), @lib.default_delta()).reinterpret_as_uint64(),
    )
  })
}

///|
/// `dist.raw`：`robust_distribution`（两遍 O(K) + 建 pmf/cdf），**不过**校验。
fn bench_dist_raw(o : Opts) -> Meas {
  measure(o.reps, fn() {
    let d = @lib.robust_distribution(
      o.k,
      @lib.default_c(),
      @lib.default_delta(),
    ) catch {
      _ => return
    }
    sink_add(d.pdf(1).reinterpret_as_uint64())
  })
}

///|
/// `dist.validate`：`validate_distribution`（一遍 O(K)）。
fn bench_dist_validate(o : Opts) -> Meas {
  let dist = match
    @lib.robust_soliton_checked(o.k, @lib.default_c(), @lib.default_delta()) {
    Err(_) => return empty_meas()
    Ok(d) => d
  }
  measure(o.reps, fn() {
    match @lib.validate_distribution(dist) {
      Ok(_) => sink_add(1UL)
      Err(_) => sink_add(0UL)
    }
  })
}

///|
/// `dist`：建一次鲁棒孤波分布表（`robust_soliton_checked`）。
///
/// 它是 `Encoder::new` 与 `decode_with_stats` 的**每次调用固定成本**，
/// 也是 `curve` 每个 trial 的成本。单独量它，才能知道一条慢路径到底是
/// 「建表」还是「逐符号」。
fn bench_dist(o : Opts) -> Meas {
  measure(o.reps, fn() {
    let d = @lib.robust_soliton_checked(
      o.k,
      @lib.default_c(),
      @lib.default_delta(),
    ) catch {
      _ => return
    }
    match d {
      Err(_) => ()
      Ok(dist) => sink_add(dist.pdf(1).reinterpret_as_uint64())
    }
  })
}

///|
/// `subset`：只做子集抽样（`subset_for`），N = count 次。
///
/// 这是编码与解码**共用**的那一段，也是「每个符号一次哈希表分配」的所在。
fn bench_subset(o : Opts) -> Meas {
  let count = @lib.received_count(o.k, o.overhead)
  let dist = match @lib.robust_soliton_checked(o.k, 0.1, 0.5) {
    Err(_) => return empty_meas()
    Ok(d) => d
  }
  measure(o.reps, fn() {
    for i = 0; i < count; i = i + 1 {
      let s = @lib.subset_for(@lib.default_seed(), i, o.k, dist)
      sink_add(s.length().to_uint64())
      if s.length() > 0 {
        sink_add(s[0].to_uint64())
      }
    }
  })
}

///|
/// `symbol`：`Encoder::symbol` 单次（含子集 + XOR + 两块分配）。
fn bench_one_symbol(o : Opts) -> Meas {
  let payload = make_payload(0x1234UL, o.k * o.symbol_len)
  let block = match @lib.SourceBlock::from_bytes(payload, o.k) {
    Err(_) => return empty_meas()
    Ok(b) => b
  }
  let enc = match @lib.Encoder::new(block, @lib.default_seed(), 0.1, 0.5) {
    Err(_) => return empty_meas()
    Ok(e) => e
  }
  let count = @lib.received_count(o.k, o.overhead)
  measure(o.reps, fn() {
    for i = 0; i < count; i = i + 1 {
      sink_bytes(enc.symbol(i).data)
    }
  })
}

///|
fn run_job(job : String, o : Opts) -> Meas {
  match job {
    "encode" => bench_encode(o)
    "encode.stream" => bench_encode_stream(o)
    "decode" => bench_decode(o)
    "curve" => bench_curve(o)
    "selfcheck" => bench_selfcheck(o)
    "dist" => bench_dist(o)
    "dist.beta" => bench_dist_beta(o)
    "dist.raw" => bench_dist_raw(o)
    "dist.validate" => bench_dist_validate(o)
    "subset" => bench_subset(o)
    "symbol" => bench_one_symbol(o)
    "randsrc" => bench_randsrc(o)
    "sample" => bench_sample(o)
    "subset.nodist" => bench_subset_nodist(o)
    "floyd" => bench_floyd(o)
    "pack" => bench_pack(o)
    "unpack" => bench_unpack(o)
    "reasm" => bench_reassemble(o)
    _ => empty_meas()
  }
}

///|
/// 基线网格。两轴分开扫而不是做笛卡尔积：payload = K × symbol_len，
/// 所以笛卡尔积里大部分格子只是同一个 `symbol_len` 的重复，而真正影响
/// 常数因子的两个量正是 K（建表 / CSR / 队列长度）与 symbol_len（每次
/// XOR 的字节数）。
///
/// `suite` 是一份**固定的格子清单**，改前改后跑同一份 —— before/after 只能
/// 在同一条命令、同一批格子上比。修 bug 前后各跑一次、把输出存下来互相对，
/// 这是本仓「同一输入上的 per-path before/after」那句话的落地形式。
fn run_table(o : Opts) -> Unit {
  let ks : Array[Int32] = if o.quick {
    [100, 1000, 10000]
  } else {
    [100, 1000, 10000, 100000]
  }
  let ohs : Array[Double] = if o.quick {
    [1.0, 1.2, 2.0]
  } else {
    [1.0, 1.05, 1.2, 1.5, 2.0]
  }
  let sls : Array[Int32] = if o.quick { [16, 256] } else { [1, 16, 256, 4096] }
  println("== A: K x overhead  (symbol_len=16) ==")
  for job in ["encode", "decode"] {
    for k in ks {
      for oh in ohs {
        let oo = { ..o, k, overhead: oh, symbol_len: 16, }
        print_row(job, oo, run_job(job, oo))
      }
    }
  }
  println("")
  println("== B: symbol_len sweep  (K=1000, overhead=1.2) ==")
  for job in ["encode", "decode", "selfcheck"] {
    for sl in sls {
      let oo = { ..o, k: 1000, overhead: 1.2, symbol_len: sl, }
      print_row(job, oo, run_job(job, oo))
    }
  }
  println("")
  println("== C: sub-paths  (overhead=1.2, symbol_len=16) ==")
  for job in ["randsrc", "dist", "subset", "symbol", "pack", "unpack", "reasm"] {
    for k in ks {
      let oo = { ..o, k, overhead: 1.2, symbol_len: 16, }
      print_row(job, oo, run_job(job, oo))
    }
  }
  println("")
  println("== D: curve  (trials=5, symbol_len=16, five overheads per run) ==")
  let curve_ks : Array[Int32] = if o.quick {
    [100, 1000]
  } else {
    [100, 1000, 10000]
  }
  for k in curve_ks {
    let oo = { ..o, k, overhead: 1.2, symbol_len: 16, trials: 5, reps: 3, }
    print_row("curve", oo, bench_curve(oo))
  }
}

///|
fn main {
  let all = @env.args()
  let argv : Array[String] = []
  for i = 1; i < all.length(); i = i + 1 {
    argv.push(all[i])
  }
  let o = parse_opts(argv)
  if o.job == "table" {
    run_table(o)
  } else if o.job == "ratio" {
    let a = bench_encode(o)
    let b = bench_encode_stream(o)
    println(
      "encode(array)  min=\{fmt_us(a.min_us)}   encode(stream) min=\{fmt_us(b.min_us)}   array/stream=\{fmt_ratio(a.min_us, b.min_us)}",
    )
  } else {
    print_row(o.job, o, run_job(o.job, o))
  }
  println("sink=\{bench_sink.v}")
}
