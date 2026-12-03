///|
/// 确定性 PRNG：`xorshift128+`，种子经 `splitmix64` 扩展为 2×UInt64 状态。
///
/// 为什么不用宿主随机源：本项目的核心承诺是「同一种子 + 同一输入，输出逐字节相同」。
/// 任何时间、地址、哈希随机化都会破坏这一点，且是**跨目标不一致**的经典来源
/// （wasm 与 native 的地址空间布局不同）。这里的状态完全由种子决定。
///
/// `xorshift128+` 的选择理由：Vigna 2014 的构造，周期 2^128-1，
/// 通过 BigCrush；状态只有 16 字节，适合作为「可以随便复制/重放」的编码器随机源。
/// 它**不是**密码学安全的，本项目也不需要 —— 编码符号的子集选择是可公开的。

///|
/// splitmix64：Steele/Lea 2014。用于把单个种子扩展成 `xorshift128+` 的
/// 2×64 位状态（`xorshift128+` 不能由全零状态起步，而小整数种子直接放进去
/// 会产生高度相关的前几个输出）。
pub fn splitmix64(z : UInt64) -> UInt64 {
  let mut x = z + 0x9E3779B97F4A7C15UL
  x = (x ^ (x >> 30)) * 0xBF58476D1CE4E5B9UL
  x = (x ^ (x >> 27)) * 0x94D049BB133111EBUL
  x ^ (x >> 31)
}

///|
/// 状态：两个 64 位字。
pub struct Ltrng {
  priv mut s0 : UInt64
  priv mut s1 : UInt64
}

///|
/// 由单个种子构造。状态为 `splitmix64(seed)` 与其下一次输出 —— 这两步
/// 保证任意种子（含 0）都不会落到全零状态。
pub fn Ltrng::new(seed : UInt64) -> Ltrng {
  let a = splitmix64(seed)
  let b = splitmix64(a)
  { s0: a, s1: b, }
}

///|
/// 取出下一个 64 位输出（xorshift128+ 标准形式）。
pub fn Ltrng::next_u64(self : Ltrng) -> UInt64 {
  let mut x = self.s0
  let y = self.s1
  self.s0 = y
  x = x ^ (x << 23)
  self.s1 = x ^ y ^ (x >> 17) ^ (y >> 26)
  self.s1 + y
}

///|
/// `2^64 mod n`：拒绝采样的阈值。小于这个值的原始样本被丢弃，
/// 因为它们在 `[0, 2^64)` 里属于「多出来的那一段」。
///
/// 单列成函数是为了让拒绝逻辑**可以被独立验证**：手算 `n = 7` 时
/// `2^64 mod 7 = 2`（因为 `2^3 ≡ 1`，`2^64 = 2^(3·21+1) ≡ 2`），
/// 于是原始值 0 和 1 必须被丢弃 —— 这条有测试锁定（`rng_test.mbt`）。
pub fn rejection_threshold(n : Int32) -> UInt64 {
  if n <= 1 {
    return 0UL
  }
  let bound = n.to_uint64()
  // 0xFFFF...FFFF + 1 在 UInt64 上回绕成 0，所以这里写成 (max - bound + 1) 的形式，
  // 语义是 (2^64 - n) mod n == 2^64 mod n。
  (0xFFFFFFFFFFFFFFFFUL - bound + 1UL) % bound
}

///|
/// 把一个原始 64 位样本映射到 `[0, n)`；落在拒绝区时返回 `None`。
/// `next_below` 就是「反复取样本直到不被拒绝」。
///
/// ## 两处等价化简（LT-69，2026-12-03 性能审计）
///
/// 修复前每次调用做**两次** `UInt64` 除法：`rejection_threshold(n)` 里一次
/// （`(2^64 - n) % n`）、`v % n` 里一次。而 `next_below` 在 `floyd_subset`
/// 的每个 `j` 上都要调一次，于是「每个编码符号 d 次、每次 2 除法」——
/// 64 位除法在 wasm/js 上都是几十个周期，这一项占了子集抽样的可观比例。
///
/// 1. **拒绝判定只在 `v < n` 时才可能需要真值**。拒绝区是
///    `[0, 2^64 mod n)`，而 `2^64 mod n < n` 恒成立（它是模 n 的余数）。
///    因此 `v < threshold` 蕴含 `v < n`，反过来 `v >= n` 一定不拒绝。
///    于是常见路径（`v >= n`）只需一次除法（`v % n`），阈值只在
///    `v < n` 那一支里算 —— 概率 `n / 2^64`，实测十万分之一以下。
///    判定结果与被拒绝的原始值集合**逐位相同**，不是近似。
/// 2. **`n` 是 2 的幂时阈值恒为 0 且 `v % n == v & (n-1)`**。这一支完全
///    不做除法。它覆盖 `random_sources` 的 `next_below(256)`（度量路径每
///    字节一次）以及任何 2 的幂上界。
///
/// 两条都只改「怎么算」，不改「算出来是什么」：`map_below(v, n)` 的返回
/// 值与修复前逐位相同，这一点由 `rng_test.mbt` 的 `n = 7` 用例与
/// `rng_equiv_test.mbt` 的穷举对拍锁定。
pub fn map_below(v : UInt64, n : Int32) -> Int32? {
  if n <= 1 {
    return Some(0)
  }
  // `n >= 2` 且 `n & (n - 1) == 0` ⇒ n 是 2 的幂 ⇒ 2^64 mod n == 0
  // ⇒ 永不拒绝，且 `v % n == v & (n - 1)`。
  if (n & (n - 1)) == 0 {
    let mask = n.to_uint64() - 1UL
    return Some((v & mask).to_int())
  }
  let bound = n.to_uint64()
  // 拒绝区的右端 `2^64 mod n` 严格小于 n，所以只有 v < n 时才需要它。
  if v < bound && v < rejection_threshold(n) {
    None
  } else {
    Some((v % bound).to_int())
  }
}

///|
/// `[0, 1)` 内的均匀 Double，53 位精度。
///
/// 取 `next_u64() >> 11` 得到 53 位尾数（Double 的有效位数），
/// 再乘 `2^-53`。这样每个可表示的 Double 取值概率相等，
/// 而 `(next_u64() as Double) / 2^64` 会因为 Double 只有 53 位精度
/// 使低位随机性被舍入掉（不影响结果，但 `>> 11` 是更干净的写法）。
pub fn Ltrng::next_double(self : Ltrng) -> Double {
  let top = self.next_u64() >> 11
  top.to_double() * 0.00000000000000011102230246251565
}

///|
/// `[0, n)` 内的均匀整数。
///
/// **用拒绝采样，不用裸取模**。裸取模会引入偏差：`2^64` 一般不能被 `n` 整除，
/// 最小的 `2^64 mod n` 个余数比其余余数各多出现一次。对 `n = 7` 这个偏差是
/// 2/2^64 量级，在统计测试里**根本抓不到** —— 所以本项目的验证方式不是
/// 「跑很多次看频率」，而是把拒绝逻辑拆成 `map_below` 直接断言
/// 「哪些原始值必须被丢」（见 `rng_test.mbt` 的 `n = 7` 用例）。
///
/// `n <= 1` 时返回 0：退化输入只有唯一可能取值，不报错。
pub fn Ltrng::next_below(self : Ltrng, n : Int32) -> Int32 {
  if n <= 1 {
    return 0
  }
  while true {
    match map_below(self.next_u64(), n) {
      Some(v) => return v
      None => continue
    }
  }
  0
}

///|
/// 一个均匀的字节（`[0, 256)`）。
///
/// **与 `next_below(256)` 逐位相同**，只是不必走那条通用路径：`256` 是 2
/// 的幂，`map_below` 对它的判定就是 `v & 255` 且**永不拒绝**
/// （`2^64 mod 256 == 0`），`next_below` 的 `while` 因此一次就返回。
/// 把这几步（函数调用、拒绝区检查、`%` 取模）折叠成一次
/// `next_u64() & 0xFF` 之后，字节流**一个位都不变** —— 这不是「换了个随机
/// 源」，是同一个随机源的同一条式子。
///
/// 为什么值得单开一个函数（LT-69，2026-12-03 性能审计）：`random_sources`
/// 对**每个字节**调一次 `next_below(256)`，而它是 `simulate` / `curve` /
/// `run_trial` 造数据的唯一入口 —— README 里每一个成功率数字都从这条路
/// 出来。实测（native release，`bench --job randsrc`，K=100_000、
/// symbol_len=16 → 1.6 MB）修复前 **20.2 ms**，即 12.6 ns/字节；这个量级
/// 只可能来自每次取字节都付一遍通用取模路径，不可能来自 xorshift 本身。
pub fn Ltrng::next_byte(self : Ltrng) -> Byte {
  (self.next_u64() & 0xFFUL).to_byte()
}
