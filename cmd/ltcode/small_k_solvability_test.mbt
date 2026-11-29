///|
/// **LT-58**：README 的「K≤4 时必然解不开」是**假的绝对断言**（外部复审报的，
/// 本轮自己复现并定了性）。
///
/// ## 复审的复现（本轮用 `decode` 真跑过）
///
/// ```text
///   encode --input examples/payload.bin --symbols 1                     → decode OK, 逐字节相同
///   encode --input examples/payload.bin --symbols 2 --seed 1            → decode OK, 逐字节相同
///   encode --input examples/payload.bin --symbols 3 --seed 1            → decode OK, 逐字节相同
///   encode --input examples/payload.bin --symbols 4 --seed 1            → decode OK, 逐字节相同
///   encode --input examples/payload.bin --symbols 2   （默认种子）        → decode INCOMPLETE 缺 2/2
///   encode --input examples/payload.bin --symbols 4   （默认种子）        → decode INCOMPLETE 缺 4/4
/// ```
///
/// 也就是说：`K=2/4` 那两行**表值没错**，错的是由它们推出的**结论**。
///
/// ## 定性：文档缺陷，不是实现缺陷
///
/// 解码器没有「解开本该解不开的容器」：`--seed 1` 的那些容器里真的存在一条
/// 剥皮链（`decode_verified` 走的是同一个 `decode_full`，且 `Complete` 之后
/// 还要过 `payload_hash` 校验）。所以是 README 那句从两行表值外推过头了。
///
/// ## 真实边界（可运行、可复现）
///
/// 固定 `(c, delta) = (0.1, 0.5)`、`count = default_count(K)`，对
/// `seed ∈ [0, 255]` **穷举**（载荷长度不影响剥皮结构，只影响每个符号的
/// 字节数，所以这组数与 payload 内容/长度无关）：
///
/// | K | 默认 count | 解得开 | 失败 | 失败率 |
/// |---|---|---|---|---|
/// | 1 | 3 | 256/256 | 0 | **0%** |
/// | 2 | 4 | 233/256 | 23 | 9.0% |
/// | 3 | 6 | 227/256 | 29 | 11.3% |
/// | 4 | 7 | 200/256 | 56 | 21.9% |
///
/// **K=1 的 0% 是结构性的，不是采样巧合**：`floyd_subset` 把度数钳到 `min(d, k)`，
/// 所以 K=1 时每个符号的子集恒为 `{0}`、度恒为 1 —— 任取一个符号就剥完了。
/// 由此「K≤4 必然解不开」在 K=1 上直接不成立，与种子无关。
///
/// K≥2 的失败是**种子的函数**：默认种子（`0x4C54434F4445`）恰好落在 K=2/3/4
/// 的失败集合里（这就是 2026-11-17 那张表的来源），而 `seed 1` 落在成功集合里。
///
/// ## 这条锁测什么
///
/// 逐档断言上面四个精确条数。它不是「容忍度」：`robust_soliton` 的分布或
/// `default_count` 一改，这四个数就变，测试红、文档必须重推 —— 这正是
/// 「文档里的数字是事实」应有的形状。反过来说，**不要**把它改成
/// 「失败率不高」这类没有判据的表述。
fn lt58_payload(len : Int32) -> Bytes {
  let b : FixedArray[Byte] = FixedArray::make(len, b'\x00')
  for i = 0; i < len; i = i + 1 {
    b[i] = ((i * 31 + 7) % 251).to_byte()
  }
  Bytes::from_array(b)
}

///|
/// 走一遍真实的 `encode` + `decode`（同一个 `pack_container` / `decode_verified`），
/// 返回「是否逐字节还原」。
fn lt58_roundtrips(
  payload : Bytes,
  k : Int32,
  seed : UInt64,
  count : Int32,
) -> Bool {
  let block = match @lib.SourceBlock::from_bytes(payload, k) {
    Ok(b) => b
    Err(_) => return false
  }
  let enc = match
    @lib.Encoder::new(block, seed, @lib.default_c(), @lib.default_delta()) {
    Ok(e) => e
    Err(_) => return false
  }
  let packed = @lib.pack_container(
    block,
    seed,
    payload,
    @lib.default_c(),
    @lib.default_delta(),
    enc.symbols(0, count),
  ) catch {
    _ => return false
  }
  let container = @lib.unpack_container(packed) catch { _ => return false }
  let decoded : Result[@lib.DecodeResult, Unit] = Ok(
    @lib.decode_verified(container),
  ) catch {
    _ => Err(())
  }
  match decoded {
    Ok(Complete(sources)) =>
      @lib.reassemble(sources, payload.length()) == payload
    Ok(Incomplete(_, _)) => false
    Err(_) => false
  }
}

///|
test "LT-58: small-K default-count resolvability over seed 0..255" {
  let payload = lt58_payload(4000)
  // (K, 默认 count, seed ∈ [0,255] 里解得开的次数)
  let expected : Array[(Int32, Int32, Int32)] = [
    (1, 3, 256),
    (2, 4, 233),
    (3, 6, 227),
    (4, 7, 200),
  ]
  for (k, count, want_ok) in expected {
    assert_eq(@ltcode.default_count(k), count)
    let mut ok = 0
    for s = 0; s < 256; s = s + 1 {
      if lt58_roundtrips(payload, k, s.to_uint64(), count) {
        ok = ok + 1
      }
    }
    // 明细写进断言消息里，红了能一眼看出是哪一档漂了
    assert_eq(ok, want_ok)
  }
}

///|
/// 默认种子与 `seed 1` 的对照：这是复审报的那两组，也是 README 那张表的来源。
///
/// 默认种子在 K=1 上解得开（结构性必然），在 K=2/3/4 上都解不开；
/// `seed 1` 在 K=2/3/4 上都解得开。两组都是**确定值**，不依赖运气。
test "LT-58: default seed vs seed 1 on small K" {
  let payload = lt58_payload(4000)
  let default_seed : UInt64 = 83_924_790_232_133UL
  // K=1：构造上必然解得开（每个符号都是唯一那个源符号）
  assert_true(
    lt58_roundtrips(payload, 1, default_seed, @ltcode.default_count(1)),
  )
  for k in [2, 3, 4] {
    let count = @ltcode.default_count(k)
    assert_false(lt58_roundtrips(payload, k, default_seed, count))
    assert_true(lt58_roundtrips(payload, k, 1UL, count))
  }
}

///|
/// K=1 的「必然」是结构性的：**与种子无关**，不是 256 次采样的运气。
///
/// `floyd_subset` 把度数钳到 `min(d, k)`，K=1 时子集恒为 `{0}`、度恒为 1，
/// 于是任意一个符号直接给出源符号 0。这条用 8 个跨量级的种子（含 0 与
/// UInt64 上界附近）再钉一次，避免上一条被读成「只在 0..255 成立」。
test "LT-58: K=1 always resolves, any seed" {
  let payload = lt58_payload(999)
  let seeds : Array[UInt64] = [
    0UL, 1UL, 255UL, 4_294_967_296UL, 83_924_790_232_133UL, 18_446_744_073_709_551_615UL,
    0xDEADBEEFUL, 12_345_678_901_234_567_890UL,
  ]
  for seed in seeds {
    // count = 1 都够（度恒为 1），默认 3 更不在话下
    assert_true(lt58_roundtrips(payload, 1, seed, 1))
    assert_true(lt58_roundtrips(payload, 1, seed, @ltcode.default_count(1)))
  }
}

///|
/// README 那条**建议**（「`K≤4` 请用 `--count` 8K」）同样是可复现事实，
/// 不是「大概够」。
///
/// 同一台机器、`(c, delta) = (0.1, 0.5)`、`seed ∈ [0, 255]` 穷举：
///
/// | K | count=4K | count=6K | count=8K |
/// |---|---|---|---|
/// | 1 | 256/256 | 256/256 | 256/256 |
/// | 2 | **254/256** | 256/256 | 256/256 |
/// | 3 | **255/256** | 256/256 | 256/256 |
/// | 4 | **255/256** | **255/256** | 256/256 |
///
/// 所以旧建议「`K≤4` 用 4K 以上」**不够**（K=2 时 256 个种子里有 2 个解不开），
/// 而 8K 在这四档上都是 256/256。这条锁住 8K；4K/6K 的残差写在 README 里，
/// 作为「为什么不是 4K」的证据。
test "LT-58: --count 8K resolves every seed in 0..255 for K<=4" {
  let payload = lt58_payload(4000)
  for k in [1, 2, 3, 4] {
    let count = k * 8
    let mut ok = 0
    for s = 0; s < 256; s = s + 1 {
      if lt58_roundtrips(payload, k, s.to_uint64(), count) {
        ok = ok + 1
      }
    }
    assert_eq(ok, 256)
  }
}
