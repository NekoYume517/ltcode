# ltcode — API 契约

> **这是实现依据，不得更改签名。** 内部实现自由，但这些公开 API 必须存在且签名一致。

模块名：`NekoYume517/ltcode`，库包：`src`，CLI 包：`cmd/ltcode`。

## 0. 不兼容变更：`0.1.1` → `0.2.0`（2026-11-29 / 11-30）

上面那句「不得更改签名」约束的是**同一主版本内**。`0.2.0` 动了四处公开面，
每一处都对应一个「不改签名就修不掉」的缺陷。逐条列出，附迁移写法与判据：

### 0.1 `encode_peak_bytes` / `check_encode_budget`：三参 → 四参（多一个 `k`）

```diff
- encode_peak_bytes(payload_len, count, symbol_len) -> Int64 raise LtError
+ encode_peak_bytes(payload_len, count, symbol_len, k) -> Int64 raise LtError
- check_encode_budget(payload_len, count, symbol_len) -> Unit raise LtError
+ check_encode_budget(payload_len, count, symbol_len, k) -> Unit raise LtError
```

**为什么**：旧公式只数了**一份** payload，而 `SourceBlock::from_bytes` 还会
拷出源符号区（`K × symbol_len` ≈ payload）与切块工作区。实测
`--symbols 1000000 --count 1` 加 700 MiB 输入：旧判据声明 667.6 MiB 并**放行**，
真实峰值 1459.6 MiB —— 越过它自己的 1 GiB 预算 43%（2.19 倍）。
`k` 是 `SourceBlock.k`（CLI 的 `--symbols`）。

**迁移**：把 `k` 传进去即可。新增的 `source_block_bytes(k, symbol_len)` 是那
一项的独立算法。

### 0.2 `pack_container_streaming`：去掉 `c` / `delta` 两个实参

```diff
- pack_container_streaming(enc, payload, c, delta, first_index, count)
+ pack_container_streaming(enc, payload, first_index, count)
```

**为什么**：`Encoder` 当时不记得自己用哪对参数建的分布，于是调用方可以传第二
份 `(c, delta)` 写进头 —— 打包成功、读头成功、`decode` 报
`payload checksum mismatch`（实测）。现在头的两个字节直接取自
`enc.c_q` / `enc.delta_q`，**这个状态在类型上不存在**。

**迁移**：删掉那两个实参。若原来传的就不是建 `Encoder` 用的那对参数，
行为会**变化**（以前写出一份读不回的文件，现在头里是编码器实际用的值）。

### 0.3 `Encoder` 多了两个公开字段：`c_q` / `delta_q`

```diff
 pub(all) struct Encoder {
   seed : UInt64
   block : SourceBlock
   dist : Distribution
+  c_q : Int32      // 建 dist 时实际采用的 c 的量化值（容器头那个字节）
+  delta_q : Int32  // 同上，delta
 }
```

**为什么**：0.2 的「参数单一来源」。存的是**量化值**而不是原始入参 —— 解码端
只能从文件里拿到 `dequantize_param(头字节)`，编码端若用原始值建分布，
非网格参数（`c=0.014`）两端算出的子集不同（LT5 实测 300 个符号里 46 个方程失效）。

**迁移**：正常路径用 `Encoder::new` / `try_new`，无需改动；逐字段构造
`Encoder::{...}` 的代码要补这两个字段。

### 0.4 `LtError` 多了变体 `SymbolsDoNotMatchParams(Int32)`

**为什么**：`pack_container` 的显式校验 `verify_symbols_match_params` 需要一个
「符号与头部参数不是一对」的错误，它与 `CorruptionDetected`（收到的符号坏了）
方向相反：这个发生在写盘之前、改一个参数就好。

**迁移**：穷举 `match` 的调用方补一支；`lt_error_variant_count()` 由 `15` 变
`16`（`cmd/ltcode/error_dimension_audit_test.mbt` 的变体清单同步）。

### 0.5 新增（不破坏既有调用）

`source_block_bytes`、`encode_peak_bytes_streaming`、
`check_encode_budget_streaming`、`verify_symbols_match_params`、
`lt_error_variant_count` 的返回值变化见 0.4。


## 1. GF(256) `src/gf256.mbt`

```moonbit
pub let gf256_generator : Int                    // == 3
pub fn gf256_add(a : Int, b : Int) -> Int        // XOR
pub fn gf256_mul(a : Int, b : Int) -> Int
pub fn gf256_inv(a : Int) -> Int?                // 0 没有逆元
pub fn gf256_pow(a : Int, n : Int) -> Int

/// 无表对照实现（俄罗斯农民乘法）。存在意义是可审计性：
/// 任何人可以拿它独立复核 `gf256_mul`。
pub fn gf256_mul_peasant(a : Int, b : Int) -> Int
```

约化多项式 `0x11B`（`x^8 + x^4 + x^3 + x + 1`，AES 用的那个）。
exp/log 表由生成元 3 的连续幂**构造**，不硬编码 256 项。

### 输入域（LT-E，2026-11-10 审计后明确）

**四个运算的全部输入都按低 8 位解释**（`a & 0xFF`），与
`gf256_mul_peasant` 完全一致。这条不是可选的实现细节：

| 调用 | 结果 | 说明 |
|---|---|---|
| `gf256_mul(0x57, 0x83)` | `0xC1` | 域内，FIPS-197 锚点 |
| `gf256_mul(256, 1)` | `0` | `256 & 0xFF = 0` |
| `gf256_mul_peasant(256, 1)` | `0` | 一直如此 |
| `gf256_inv(256)` | `None` | `inv(0)` |
| `gf256_inv(257)` | `Some(1)` | `257 & 0xFF = 1` |
| `gf256_pow(0xFF, 2000000000)` | `27` | 指数先归一，见下 |
| `gf256_pow(3, -1)` | `246` | `= gf256_inv(3)`；负指数是逆元的幂 |
| `gf256_pow(a, 0)` | `1` | 对任何 `a` 成立，含 `0` 与越界值 |

`gf256_pow` 的指数先 `((n % 255) + 255) % 255` 归一到 `[0, 255)`，再算
`((log[a] % 255) * (n % 255)) % 255`。修复前写的是 `exp[la * n % 255]`：
`7 * 2000000000` 在 `Int32` 上溢出成负数，`% 255` 之后落在一个**不对应
任何代数结论**的下标上 —— `0xFF^2000000000` 返回 244 而正确值是 27。
这是**静默错值**，比 trap 危险。

**验证**：全部 65536 对 `gf256_mul(a,b) == gf256_mul_peasant(a,b)`；
**外加越界域上的一致性**（19 个值含负数与 `Int32` 端点的 361 个组合，
`src/gf256_domain_test.mbt`）；`mul(0x57, 0x83) == 0xC1`（FIPS-197 §4.2）；
`mul(a, inv(a)) == 1` 对全部 255 个非零 a；`pow(a, -1) == inv(a)` 对全部
255 个非零 a。参考值另由两套独立算法（逐次相乘 / 对数表）复算。

## 2. PRNG `src/rng.mbt`

```moonbit
pub fn splitmix64(z : UInt64) -> UInt64

pub struct Ltrng {
  priv mut s0 : UInt64
  priv mut s1 : UInt64
}

pub fn Ltrng::new(seed : UInt64) -> Ltrng
pub fn Ltrng::next_u64(self : Ltrng) -> UInt64
pub fn Ltrng::next_double(self : Ltrng) -> Double        // [0, 1)，53 位
pub fn Ltrng::next_below(self : Ltrng, n : Int) -> Int   // [0, n)，拒绝采样

/// 拒绝采样的判定逻辑，单独暴露以便**直接断言**而非统计推断。
pub fn rejection_threshold(n : Int) -> UInt64            // 2^64 mod n
pub fn map_below(v : UInt64, n : Int) -> Int?            // 落在拒绝区 → None
```

`xorshift128+`，状态 2×UInt64，种子经 splitmix64 扩展。
**同一 seed 序列固定**：前 16 个输出有测试锁定（值由独立的 Python 参考实现算出）。

`next_below` 用**拒绝采样**而不是裸取模。偏差量级是 2^-64，统计测试
根本抓不到 —— 因此验证方式是直接断言 `rejection_threshold` 的值
（例如 `n=7` 时必须是 2），而不是"跑很多次看分布"。

## 3. 度数分布 `src/distribution.mbt`

```moonbit
pub fn ideal_rho(d : Int, k : Int) -> Double
pub fn robust_r(k : Int, c : Double, delta : Double) -> Double
pub fn robust_kr_index(k : Int, c : Double, delta : Double) -> Int
pub fn robust_tau(d : Int, k : Int, c : Double, delta : Double) -> Double
pub fn robust_beta(k : Int, c : Double, delta : Double) -> Double

pub(all) struct Distribution {
  k : Int
  pmf : FixedArray[Double]     // 下标 1..k 有效
  cdf : FixedArray[Double]
}

pub fn Distribution::pdf(self : Distribution, d : Int) -> Double
pub fn Distribution::cdf_at(self : Distribution, d : Int) -> Double
pub fn Distribution::expected_degree(self : Distribution) -> Double
pub fn Distribution::sample(self : Distribution, rng : Ltrng) -> Int

pub fn distribute_from_array(k : Int, values : Array[Double]) -> Distribution
pub fn ideal_soliton(k : Int) -> Distribution
pub fn robust_distribution(k : Int, c : Double, delta : Double) -> Distribution
pub fn fixed_distribution(d0 : Int, k : Int) -> Distribution

pub fn validate_distribution(dist : Distribution) -> Result[Unit, LtError]
pub fn robust_soliton_checked(k : Int, c : Double, delta : Double) -> Result[Distribution, LtError]

/// PLAN §4 的便利入口（每次重建表，O(K)；批量请直接用 Distribution）
pub fn sample_degree(rng : Ltrng, k : Int, c : Double, delta : Double) -> Int
```

### 关于 `R` 的一个算术更正

PLAN.md 原文写「K=1000 / c=0.1 / δ=0.5 时 `R ≈ 21.7`」。**那个数字对应 δ=1.0**：

```
R = c · ln(K/δ) · sqrt(K)
δ = 1.0 :  0.1 × ln(1000)   × 31.6228 = 21.844
δ = 0.5 :  0.1 × ln(2000)   × 31.6228 = 24.036
```

PLAN 明确指定了 δ=0.5，所以实现取 **24.036**，并且测试**同时锁定两个值**
（`21.844` 与 `24.036`），避免以后有人"按 PLAN 的 21.7 去改实现"。
PLAN.md §4.2 已按此更正。

### τ 的尖峰位置

`K/R` 那一点**单独定义**：`τ(K/R) = R·ln(R/δ)/K`，值明显高于区间公式
（K=1000 时 0.0931 vs 0.0586）。少写这一条，分布就退化成近似 1/d 的尾巴，
低开销下的成功率会掉一个数量级 —— 有测试断言这两个值必须不同。

**`r = 0` 的边界（2026-11-15 审计）**：`r = c·ln(K/δ)·√K = 0` 的唯一解是
K=1 且 δ=1（此时尖峰公式是 `0·ln(0) = NaN`）。该点 τ 取 **0**（r→0⁺ 的
极限），分布退化为 μ(1)=1 —— `robust_soliton_checked(1, c, 1.0)` 因此
合法且可用，容器头的 `delta_q=100`（δ=1.00）也能正常解码。

## 4. 符号与源块 `src/symbol.mbt`

```moonbit
pub fn max_source_symbols() -> Int        // 1 << 20

pub(all) struct SourceBlock {
  k : Int
  symbol_len : Int
  sources : Array[Bytes]
}

pub fn SourceBlock::new(sources : Array[Bytes]) -> Result[SourceBlock, LtError]
pub fn SourceBlock::from_bytes(data : Bytes, k : Int) -> Result[SourceBlock, LtError]
pub fn reassemble(sources : Array[Bytes], payload_len : Int) -> Bytes

pub(all) struct Symbol { index : Int, data : Bytes } derive(Eq, Debug)
pub(all) struct ReceivedSymbol { index : Int, data : Bytes } derive(Eq, Debug)
```

`from_bytes` 会把数据切成 K 段并在末尾**补零**；`reassemble` 按
`payload_len` 截回。补零发生在这里是有意的（并且 `payload_len` 记录了
真实长度），与"解码时用假数据填缺符号"是两件事。

**手工 `SourceBlock` 也必须复核（LT28，2026-11-20）**：字段是 `public(all)`，
调用方能绕过 `new/from_bytes`。`SourceBlock::new/from_bytes`、
`Encoder::new/try_new` 与 `pack_container` 共用同一份形状检查：
`sources.length() == K` 且每个源符号长度都等于 `symbol_len`。缺源/多源报
`InvalidSourceBlock`，源长不齐报 `SymbolLengthMismatch`；负 `K`、负
`symbol_len` 与空源一样报 `EmptySource`，不会流入度数采样或数组分配。
合法手工块与构造器产生的块逐符号一致。

## 5. 编码 `src/encoder.mbt`

```moonbit
pub(all) struct Encoder {
  seed : UInt64
  block : SourceBlock
  dist : Distribution
}

pub fn Encoder::new(block : SourceBlock, seed : UInt64, c : Double, delta : Double)
  -> Result[Encoder, LtError]
/// LT12（2026-11-17 审计）：严格入口 —— 越界参数报 ParamOutOfImage，不钳位
pub fn Encoder::try_new(block : SourceBlock, seed : UInt64, c : Double, delta : Double)
  -> Result[Encoder, LtError]
pub fn Encoder::symbol(self : Encoder, index : Int) -> Symbol
pub fn Encoder::symbols(self : Encoder, first_index : Int, count : Int) -> Array[Symbol]

pub fn symbol_rng(seed : UInt64, index : Int) -> Ltrng
pub fn floyd_subset(rng : Ltrng, k : Int, d : Int) -> Array[Int]
pub fn subset_for(seed : UInt64, index : Int, k : Int, dist : Distribution) -> Array[Int]

/// PLAN §5 的入口：每次重建分布，O(K)。批量请用 Encoder。
pub fn encode_symbol(seed : UInt64, index : Int, sources : Array[Bytes]) -> Bytes raise LtError

pub fn default_seed() -> UInt64           // 0x4C54434F4445
pub fn default_c() -> Double              // 0.1
pub fn default_delta() -> Double          // 0.5
```

**子集的唯一决定因素**是 `(seed, index, K, 分布参数)` —— 任意符号可独立重算。

**`c` / `delta` 先归一到容器量化网格（2026-11-15 审计）**：`Encoder::new`
建分布前把两个参数过一遍 `quantize_param → dequantize_param`（§8）。容器头
只能存百分之一量化值，若编码端用原始浮点值、解码端用量化值，非网格参数
（如 `c=0.014` → 网格 `0.01`）会让两端算出不同的子集 —— 实测 300 个符号
里 46 个方程失效，容器「encode 成功、decode 必然失败」。归一后两端恒一致；
网格点参数（任何 `q/100` 的值，含默认 `0.1`/`0.5`）逐位不变；非有限值在入口
报 `DistributionNotNormalized`。数学层（`robust_distribution` /
`sample_degree`）不受影响，仍接受任意 `c > 0`。

**越界参数：钳位（`new`）与严格（`try_new`）两条路都成文（LT11/LT12，
2026-11-17 审计）**：

| 入口 | 越界处理 | 适用 |
|---|---|---|
| `Encoder::new` | **钳位**：`c=1000` → `c_q=255` → `2.55`；落不进 `[1,255]`（c）/ `[1,100]`（delta）时 `ParamOutOfImage` | 既有调用方（含 CLI 的默认参数路径）；钳位是 2026-11-15 容器像测试锁定的契约 |
| `Encoder::try_new` | **严格**：`round(c*100)` 必须落在 `[1,255]`，否则 `ParamOutOfImage`；绝不静默换值 | 需要「要么按我说的参数、要么报错」的调用方 |

严格域是**半开区间**：`c ∈ [0.005, 2.555)`、`delta ∈ [0.005, 1.005)`。
网格上两者逐位相同，因此 `try_new` 造的容器必然能被钳位路径的 `decode`
解开（有逐符号一致性测试）。CLI 的 `encode` 走 `try_new`。

抽样用 **Floyd 算法**，只用 O(d) 内存（不是 O(K)）。均匀性由
`encoder_test.mbt` 对 K=6/d=3 的全部 20 个子集做 200000 次穷举统计锁定。

`symbol_rng` 的混合方式见 `docs/implementation.md` 第 5 节 —— 那里记录了一个
真实缺陷：早期用 `splitmix64(seed ^ index)` 会让相邻种子的试验高度相关。

## 6. 解码 `src/decoder.mbt`

```moonbit
pub(all) enum DecodeResult {
  Complete(Array[Bytes])
  Incomplete(Array[Bytes?], Array[Int])
}

pub fn DecodeResult::is_complete(self : DecodeResult) -> Bool
pub fn DecodeResult::missing_indices(self : DecodeResult) -> Array[Int]
pub fn DecodeResult::missing_count(self : DecodeResult) -> Int

pub(all) struct DecodeStats {
  received : Int
  subset_slots : Int      // Σ degree
  resolved : Int
  xor_bytes : Int
  inconsistent : Int      // 收到的符号互相矛盾时为非 0
} derive(Eq, Debug)

**`inconsistent` 的语义（LT-67，2026-12-03 审计修正）**：它是**真的**矛盾计数器 ——
每当一条方程在只剩一个未知源 `s` 时，其累积值与该源已解出的值不同，就 +1。
修复前它恒为 0：`peel` 对 `alive[r2] == 1` 的那条方程无条件 XOR 并清零，连出队
的机会都没有，于是「同一个源上的两条独立观测」从未被比对过。实测（K=12、seed=99、
源 6 上 index 5 与 index 129，错的那条排在前面）修复前是
`Complete` + 载荷错误 + `inconsistent=0`；修复后同一输入 `inconsistent=17`。
容器路径不依赖它 —— `decode_verified` 用 `payload_hash` 抓这一类损坏；
本字段是给**直接调用库**的用户（拿不到容器头哈希时）的诊断信号。

/// PLAN §6 的签名：解不出是 Incomplete（正常返回值），错误才 raise。
pub fn decode(seed : UInt64, k : Int, symbol_len : Int, received : Array[ReceivedSymbol])
  -> DecodeResult raise LtError

pub fn decode_with_stats(seed : UInt64, k : Int, symbol_len : Int,
  received : Array[ReceivedSymbol], c : Double, delta : Double)
  -> (DecodeResult, DecodeStats) raise LtError

pub fn decode_full(seed : UInt64, k : Int, symbol_len : Int,
  received : Array[ReceivedSymbol], c : Double, delta : Double)
  -> DecodeResult raise LtError
```

**`decode` 的前置条件（2026-11-22 补写，原文只写在源码注释里）**：`decode` 恒用
默认 `c=0.1, δ=0.5` 建分布，因为 `c`/`δ` 决定**抽样**（每个符号覆盖哪些源下标），
不是性能旋钮。所以它只对「用默认参数编码」的符号成立：`Encoder::new(block, seed, c, δ)`
用非默认参数编出来的符号，再交给 `decode(...)` 解，子集会算错 —— 实测 130 例
（k ∈ {1,2,3,4,5,8,13,16,31,32,33,64,100} × 10 种子，c=δ=0.05）里有 **57 例返回
`Complete` 但载荷与原文不同**。这不是 `decode` 的缺陷（参数不匹配时它无从判断），
而是调用方的配对义务：**非默认参数必须走 `decode_full` / `decode_with_stats`，
把同一组 `c`/`δ` 传进去**。CLI 路径不受影响（参数来自容器头，恒等）。
`src/independent_sweep_test.mbt` 用配对参数跨 130 例锁住「凡声称 Complete 的必须
逐字节等于原文」。

**诚实性契约（本项目最重要的一条）**：

- `missing` 是**真实计算出来的**未解出下标，升序。
- `recovered[i] is None` **当且仅当** `i ∈ missing`。两个视图必须一致。
- 已解出的 `recovered[i]` **逐字节等于**真实源符号。
- **绝不用零字节或任何填充值补齐缺口。**

`c` / `delta` 参数与编码端对称：`decode_with_stats` 建分布前同样过
`quantize_param → dequantize_param`（2026-11-15 审计）。CLI 路径的参数
来自 `unpack_container`（已是网格值，恒等）；这条归一管的是**直接调用**
的库用户 —— 编码端用网格值采样，解码端也必须同样归一，非网格参数两端
才会一致。非有限值 raise `DistributionNotNormalized`（不会被量化钳位
静默吸成合法值）。

有测试跨 200 条种子断言"凡声称解出的，必须真的是对的"。

**复杂度**：每个解出的源符号会被消去进它出现过的每个符号，总 XOR 字节数
≈ `received · avg_degree · symbol_len`。用 `DecodeStats` 的操作计数验证
K=200 → K=400 时比值 ≈ 2（线性），不用墙钟。

## 7. 度量 `src/metrics.mbt`

```moonbit
pub(all) struct TrialOutcome { seed, received, success, missing, stats } derive(Debug)
pub(all) struct CurvePoint { overhead, received, successes, trials, rate } derive(Debug)

pub fn overhead_ratio(k : Int, received : Int) -> Double
pub fn received_count(k : Int, overhead : Double) -> Int
pub fn random_sources(seed : UInt64, k : Int, symbol_len : Int) -> Array[Bytes]

pub fn run_trial(k : Int, overhead : Double, seed : UInt64, symbol_len : Int,
  c : Double, delta : Double) -> TrialOutcome raise LtError

pub fn decode_success_rate(k : Int, overhead : Double, trials : Int, seed : UInt64,
  symbol_len : Int, c : Double, delta : Double) -> CurvePoint raise LtError

pub fn evaluate(k : Int, overheads : Array[Double], trials : Int, seed : UInt64,
  symbol_len : Int, c : Double, delta : Double) -> Array[CurvePoint] raise LtError

/// PLAN §7 最后一条：度数分布对成功率的影响
pub fn distribution_comparison(k : Int, overhead : Double, trials : Int, seed : UInt64,
  symbol_len : Int) -> Array[(String, CurvePoint)] raise LtError
pub fn ideal_success_rate(...) -> CurvePoint raise LtError
pub fn fixed_degree_success_rate(k, d0, overhead, trials, seed, symbol_len)
  -> CurvePoint raise LtError
pub fn run_with_distribution(dist, k, overhead, trials, seed, symbol_len)
  -> CurvePoint raise LtError

pub fn round3(x : Double) -> Double
pub fn format_curve_point(p : CurvePoint) -> String
pub fn format_fixed(x : Double, digits : Int) -> String
pub fn format_trial(o : TrialOutcome) -> String
```

`run_trial` 在判定成功时**逐字节比对**，不只是看 `DecodeResult` 的标签。

## 8. 容器格式 `src/container.mbt`

```moonbit
pub let container_magic : FixedArray[Byte]     // "LTC2"
pub let container_version : Int                // 2
pub fn header_len() -> Int                     // 43

pub fn quantize_param(x : Double) -> Int        // round(x*100) 钳到 [0,255]
pub fn dequantize_param(q : Int) -> Double

/// 量化网格与**两条入口的同一个闸门**：`quantize_param` 的像是 [0,255]，
/// 而 unpack 的头部域是 `c_q ∈ [1,255]`、`delta_q ∈ [1,100]`。LT29
/// （2026-11-21 审计）把「写参数的入口」收敛成一份 `quantized_pair`：
/// `Encoder::new`、`decode_with_stats` 与 `pack_container` 对任意
/// `(c, delta)` 给出**同一个**接受/拒绝结论 —— 非有限 →
/// `DistributionNotNormalized`；量化后落不进 `[1,255]`/`[1,100]` →
/// `ParamOutOfImage`（`c < 0.005`、`delta < 0.005`、`delta > 1`）；
/// 进像则钳位成网格值。修复前 `pack_container` 只过非有限闸门，越像参数
/// 会被写成「读不回的头」（`c_q = 0` / `delta_q = 101`），而同一个参数交给
/// `Encoder::new` 会当场拒绝 —— 两条入口结论相反。跨入口矩阵由
/// `src/pack_param_domain_test.mbt` 逐格锁定（每格断言两入口同结论 +
/// pack 成功的容器必须 unpack 得回来）。
///
/// **这张网格的精确形状（LT11/LT12/LT13，2026-11-17 审计）**：
/// 判据是 `round(x*100)`，进位规则 half-away-from-zero，作用在 **binary64
/// 的乘积**上而不是十进制中点上 —— `0.005*100` 恰好是 `0.5`（进到 1）、
/// `0.015*100` 恰好是 `1.5`（进到 2）、`1.005*100` 是 `100.49999999999999`
/// （落到 100），`2.555*100` 是 `255.50000000000003`（进到 256）。因此：
/// `Encoder::try_new` 的严格域是 `c ∈ [0.005, 2.555)`、
/// `delta ∈ [0.005, 1.005)`（越界 `ParamOutOfImage`）；`Encoder::new` 与
/// `pack_container` 把越界值**钳位**到网格（`c=1000` → 2.55）后才判，
/// 落不进头部域时报 `ParamOutOfImage`。

/// FNV-1a 64。抓意外损坏，不抗主动构造 —— 能力边界见 docs/implementation.md §5b。
pub fn payload_hash(data : Bytes) -> UInt64

/// 注意第二个数据参数是**原始 payload 字节**（不是 length）：
/// 长度与哈希都由它自己算，避免"长度与哈希可以对不上"。
///
/// 前置校验（`raise`；旨在「写出去必须读得回来」）：
/// - 手工构造的 `SourceBlock` 若 `K < 1` 或 `symbol_len < 1` → `EmptySource`；
///   若 `K > max_source_symbols()` → `SourceTooLarge`。字段是公开的，写侧不能
///   假设它们已经过 `SourceBlock::new/from_bytes` 校验（LT25，2026-11-19）；
/// - `sources.length() != K` → `InvalidSourceBlock`；源长不齐 →
///   `SymbolLengthMismatch`（LT28，2026-11-20）；
/// - `43 + count × (4 + symbol_len) > 1 GiB` → `ResourceLimitExceeded`，
///   在写任何符号前拒绝（LT27）；
/// - `payload.length() == 0` → `EmptySource`（与 `unpack_container` 的
///   `payload_len >= 1` 是同一个判据；LT23，2026-11-17-b）；
/// - `payload.length() > K × symbol_len` → `InvalidHeaderField`；
/// - 符号体长度 ≠ `symbol_len` → `SymbolLengthMismatch`；
/// - `c` / `delta` 非有限（`nan` / `inf`）→ `DistributionNotNormalized`；
///   量化后落不进头部域（`c_q < 1`、`delta_q < 1`、`delta_q > 100`）→
///   `ParamOutOfImage`。与 `Encoder::new` / `decode_with_stats` 是**同一个
///   函数**（`quantized_pair`），两条入口的接受/拒绝矩阵逐格一致
///   （LT24 修非有限；LT29，2026-11-21 把像域一起收敛）。
pub fn pack_container(block : SourceBlock, seed : UInt64, payload : Bytes,
  c : Double, delta : Double, symbols : Array[Symbol]) -> Bytes

pub(all) struct Container {
  k, seed, symbol_len, payload_len, payload_hash, c, delta, symbols
} derive(Debug)

pub fn unpack_container(data : Bytes) -> Container raise LtError

/// LT27（2026-11-20）：读写共用的资源算术；负值与超 Int32 标量先拒绝。
pub const CONTAINER_HEADER_BYTES : Int64 = 43
pub const MAX_CONTAINER_BYTES : Int64 = 1_073_741_824
pub const MAX_ARRAY_LENGTH : Int64 = 2_147_483_647
pub fn container_body_bytes(count : Int64, symbol_len : Int64)
  -> Int64 raise LtError             // count × (4 + symbol_len)
pub fn container_file_bytes(count : Int64, symbol_len : Int64)
  -> Int64 raise LtError             // 43 + body
pub fn check_container_budget(count : Int64, symbol_len : Int64)
  -> Unit raise LtError              // 完整 file <= 1 GiB
pub fn checked_subset_slots(running : Int64, degree : Int32)
  -> Int64 raise LtError             // 累计值 <= Int32.MAX
pub fn checked_allocation_length(name : String, value : Int64)
  -> Int32 raise LtError

/// LT30（2026-11-21）/ LT47 / LT55：encode 的**峰值工作集**轴，与容器轴共用 1 GiB。
/// 逐项：payload + (K+1) × symbol_len + 43 + 份数 × count × (4 + symbol_len)。
pub fn source_block_bytes(k : Int64, symbol_len : Int64)
  -> Int64 raise LtError             // K × symbol_len：源符号区一份
pub fn encode_peak_bytes(
  payload_len : Int64, count : Int64, symbol_len : Int64, k : Int64)
  -> Int64 raise LtError             // … + 3 × count × (4 + symbol_len)（array 路径）
pub fn encode_peak_bytes_streaming(
  payload_len : Int64, count : Int64, symbol_len : Int64, k : Int64)
  -> Int64 raise LtError             // … + 1 × count × (4 + symbol_len)（流式路径）
pub fn check_encode_budget(
  payload_len : Int64, count : Int64, symbol_len : Int64, k : Int64)
  -> Unit raise LtError              // 峰值 <= 1 GiB，在分配前调用
pub fn check_encode_budget_streaming(
  payload_len : Int64, count : Int64, symbol_len : Int64, k : Int64)
  -> Unit raise LtError
```

资源上限按**完整容器文件**计算，不是只算符号区。`pack_container` 在写符号前、
`unpack_container` 在拟合 count/读符号体前、`decode_with_stats` 在 acc/rem/CSR
分配前调用同一预算；`decode_verified` 还在返回已解码字节前检查输出长度。
CLI 的 `container_size_bytes` 为兼容旧测试仍只返回 body，真正的拒绝文案使用
`container_file_bytes`。边界测试分别锁定 `file == 1 GiB` 放行、下一个符号
拒绝，以及 `body == 1 GiB` 不能误判为合法文件。

**容器字节不是峰值（LT30，2026-11-21）**。`encode` 一次调用里同时活着
payload（输入文件）、源符号区、每个符号的 body 与最终容器，因此 CLI 的
`encode` 判据换成 `encode_peak_bytes`，
`payload + (K+1) × symbol_len + 43 + 3 × count × (4 + symbol_len)`（全 Int64），
上限仍是同一个 1 GiB。修复前只量容器，`--count 0` 把这条轴钉死在
43 字节：1.1 GiB 输入照样放行（实测峰值 2219.5 MiB、写出永远读不回的 43 字节
头）；`--symbols 1 --count 2` 配 500 MiB 输入给出「合法容器 1,048,576,051
字节」而峰值 4009.2 MiB。修复后这两档都被拒（exit 2），峰值分别降到
1108.1 / 508.1 MiB（拒绝点仍在 `SourceBlock::from_bytes` /
`Encoder::symbols` 之前）。

**源块那一份（LT55，2026-11-29）**：`(K+1) × symbol_len` 这一项是
`SourceBlock::from_bytes` 的源符号区（≈ payload）加切块工作区。它此前没被
数进去，实测 `--symbols 1000000 --count 1` 加 700 MiB 输入：旧声明 667.6 MiB、
**真实峰值 1459.6 MiB**（2.19 倍，越过预算 43%）。同一提交还修了
`3 × body` 在 Int32 上限处回绕成负数（判据反而放行）的问题。

**按写路径分档（LT-56，2026-11-29）**：`count ∈ [1, 4096]` 时末尾要做可解性
验算、符号实体必须物化，按 3 份口径（`check_encode_budget`）；其余走
`pack_container_streaming`（符号体就地写进最终容器），按 1 份口径
（`check_encode_budget_streaming`）。两条判据分成两个函数而不是加开关：
「走哪条写路径」与「用哪条峰值判据」由 CLI 里同一个谓词
（`should_verify_solvability`）决定，不存在交叉组合。实测（4000 B payload、
`--symbols 1`）：`--count 10000` 46.4 MiB（1.21× 声明值）、`--count 268164`
1031.6 MiB（1.008×，恰在 1 GiB 内侧），而 array 版同输入是 125.7 MiB
（3.29×）。`--count` 的可用上限因此从 89388 抬到 268164。

**这条轴管不到输入读取本身**：`@fs` 只有
`read_file_to_bytes`（无 size / partial-read / seek），CLI 必须先把整个
输入读进内存才拿得到 `payload_len`，所以 `decode`/`encode` 的内存下限是
「输入文件大小」（实测 `decode` 1.5 GiB 垃圾文件峰值 1544.7 MiB、只报
bad magic）。

剥皮内部的 `Σ|subset|`、CSR offsets/running 用 Int64 累加；转成
`FixedArray` 的 Int32 容量前必须经 `checked_subset_slots` /
`checked_allocation_length`。这修的是回绕成负容量，不改变公开
`DecodeStats.subset_slots` 与 `xor_bytes` 的既有 Int32 类型或后者记录性回绕契约。

### 头部的域校验（LT-A / LT-D / LT-G / LT3，2026-11-10 / 2026-11-13 审计）

头里的每个字段都是**外部输入**，而 `K` / `symbol_len` / `count` 在文件里
是无符号 u32、`payload_len` 是 u64，内部一律有符号 `Int32`。直接读取会
变负或截断，而那些坏值不会当场崩 —— 它们让后续逻辑给出**误导性的业务
状态**（最典型：`count = 0xFFFFFFFF` 变 −1 使符号全部被丢弃，解码于是
报 `INCOMPLETE: missing K of K`，调用方会去补发符号）。

因此 `unpack_container` 是这些校验的**唯一入口**，它按文件自身剩余字节
判断（不需要任何外部信息）：

| 字段 | 合法域 | 越界报 |
|---|---|---|
| `K` | `1 ..= 1<<20`（`max_source_symbols()`） | `InvalidHeaderField("K", …)` |
| `symbol_len` | `1 ..= Int32.MAX`（**只看字段自身**） | `InvalidHeaderField("symbol_len", …)` |
| `payload_len` | `1 ..= min(K × symbol_len, 2^31−1)`（LT21：编码器产不出零长载荷，`0` 只能来自手工字节） | `InvalidHeaderField("payload_len", …)` |
| `count` | `0 ..= Int32 上限`，且 `<= 剩余字节 / (4 + symbol_len)` | 超 `Int32` → `InvalidHeaderField`；**仅**超出剩余容量 → `TruncatedSymbol` |
| 完整文件 | `43 + count × (4 + symbol_len) <= 1 GiB`；在 count 拟合和符号体读取前检查 | `ResourceLimitExceeded("container_bytes", …)` |
| `c_q` | `1 ..= 255`（即 `c > 0`，量化后的像） | `InvalidHeaderField("c_q", …)` |
| `delta_q` | `1 ..= 100`（即 `0 < δ <= 1`） | `InvalidHeaderField("delta_q", …)` |
| 尾部 | 读完 `count` 个符号后必须**恰好**用完文件 | `TrailingBytes(已消费, 总长)` |

`c_q` / `delta_q` 这两个字段是 **LT3（2026-11-13）** 补上的：修复前它们是
头部里唯一没有域校验的两个，越界值被原样交给 `robust_soliton_checked`，于是
CLI 报出来的是**分布的错**：
```
$ # 合法容器的第 5 字节（c_q）改成 0
ltcode: decode error: degree distribution is not normalized: sum=0 (tolerance 1e-12)
$ # 第 6 字节（delta_q）改成 101（δ=1.01）
ltcode: decode error: degree distribution is not normalized: sum=1.01 (tolerance 1e-12)
```

文案指错了对象（用户从来没有给过「度数分布」），而且那两个 `sum=` 数字是
分布表的求和，从它们倒推不出"第 5/6 个字节坏了"。与 LT-2（魔数/版本）、
LT-G（K 变负）、LT-A（count / payload_len）、LT-D（尾部）同族：**头部字段
的问题必须按头部字段报**。修复后：

```
ltcode: not a ltcode container: invalid container header: c_q=0 is below the minimum 1
ltcode: not a ltcode container: invalid container header: delta_q=101 exceeds the maximum 100
```

副作用（好的那种）：`decode_full` 此后不会再因为**头部取值**而 raise
`DistributionNotNormalized`，那个变体恢复成它本来的含义（调用方自己构造的
分布表没归一化）。回归见 `src/header_guard_test.mbt` 的 `LT3:` 三条。

两点取舍值得说明：

- `count` 的两层判断：超过 `Int32` 上限是「头部字段离谱」（那个值转
  `Int32` 必变负），而仅超出剩余容量时更可能是**文件被截断** —— 后者对
  调用方的动作指引是「重传」，因此复用 `TruncatedSymbol` 而不是把两者
  混成一个。
- `payload_len` 的**下界是 1**（LT21，2026-11-17 审计）：域从 `0 ..=` 收到 `1 ..=`。
  零长载荷的容器编码器产不出（空输入被 `EmptySource` 拒），旧域让一份手工头
  （`payload_len=0` + `payload_hash = FNV("")`）被判 `Complete` 并写出 0 字节文件 ——
  与本轮 LT20（`pack_container` 不校验 payload vs block）是同一件事的编码/解码两侧镜像。
  零符号容器（`--count 0`）不受影响：它的 `payload_len` 是非零原长、`count` 才是 0。
- `payload_len` 的上界要**同时**钳到 `2^31−1`：`reassemble` 与
  `Container.payload_len` 都是有符号 `Int32`，不钳位就等于允许静默截断
  （`u64(2^32+5).to_int() == 5`）。
- `TrailingBytes` 与 `TruncatedSymbol` 是**两个方向**（读完还剩 / 读不到）。
  追加垃圾、`cat a.ltc b.ltc`、把 `count` 改小，三条都靠它拦住；`payload_hash`
  对第一、二种有可能通过，因此**结构自洽不能由内容哈希代劳**。

字节布局（全部大端，v2）：

```
offset  size  field
  0      4    magic = "LTC2"
  4      1    version = 2
  5      1    c_q     = round(c * 100)
  6      1    delta_q = round(delta * 100)
  7      4    K
 11      8    seed
 19      4    symbol_len
 23      8    payload_len
 31      8    payload_hash
 39      4    count
 43    ...    count × (index u32, data symbol_len bytes)
```

**自描述**：解码只需要这个文件。`c`/`delta` 量化成百分之一，且编解码
两个方向都过同一个量化函数 —— 否则两端会算出不同的子集。

**`payload_hash` 不是可选装饰**。没有它，被篡改的符号会让剥皮返回
`Complete` 但解出错误的源符号（实测 7/20 错），调用方拿到"看起来成功、
内容错误"的文件。`cmd_decode` 在写盘**之前**比对哈希，不一致就退出 3
且不写文件 —— 这是 PLAN §9 "成功时逐字节校验"的落点。

```moonbit
/// 解码 + 校验的便利入口（CLI 用它）：
/// Complete 的含义包含"哈希已核对通过"。
///
/// 对手工构造的公开 Container，先按 unpack 的同一域复核 K / symbol_len /
/// payload_len；尤其拒绝 payload_len=0 或大于 K×symbol_len，避免按非法长度
/// 裁切后用裁切结果的哈希制造 Complete 假成功（LT26，2026-11-19）。
pub fn decode_verified(container : Container) -> DecodeResult raise LtError
```

## 9. 错误 `src/error.mbt`

```moonbit
pub(all) suberror LtError {
  EmptySource
  SourceTooLarge(Int, Int)
  SymbolLengthMismatch(Int, Int)
  /// 手工 SourceBlock 的声明 K 与 sources.length() 不一致（LT28）。
  InvalidSourceBlock(String)
  InvalidDegree(Int, Int)
  DistributionNotNormalized(Double)
  TruncatedSymbol(Int, Int)
  /// 魔数不是 "LTC2" —— 不是截断，是"这根本不是 ltcode 文件"
  BadMagic
  /// 版本号本构建不支持（文件里的版本, 本构建支持的版本）
  UnsupportedVersion(Int, Int)
  /// 解码“完成”但载荷哈希不符（实际, 期望）。**不能**降级为 Incomplete：
  /// 数据不够可以再要符号；哈希不符说明数据本身坏了，再要也没用。
  CorruptionDetected(UInt64, UInt64)
  /// LT11（2026-11-17 审计）：参数越出容器头的量化网格（名字, 实际值,
  /// 下界, 上界）。修复前这类越界借 DistributionNotNormalized 的
  /// "sum=0" 说话 —— 用户给的是 c，报文却指一张他从没写过的分布表。
  ParamOutOfImage(String, Double, Double, Double)
  /// 容器头部字段超出可表示域（字段名, 实际值, 合法下界, 合法上界）。
  /// 四元组而非二元组：同一个变体既要报「超上限」（count / symbol_len /
  /// payload_len），也要报「低于下界」（K = 0），只说"超上限"会把后者描述错。
  InvalidHeaderField(String, UInt64, UInt64, UInt64)
  /// 尾部有多余字节（已消费字节数, 文件总长）。与 TruncatedSymbol 是
  /// **两个方向**：截断是"读不到"，尾部多余是"读完了还剩"。混成一个变体
  /// 会让调用方分不清该重传还是该丢弃。
  TrailingBytes(UInt64, UInt64)
  /// 分配或 I/O 前的资源需求超上限（资源名, 需求, 上限）；负需求也在此
  /// 明确拒绝，不做有符号→无符号转换（LT27）。
  ResourceLimitExceeded(String, Int64, Int64)
} derive(Eq, Debug)

pub fn error_text(e : LtError) -> String
```

`error_text` 措辞固定（有测试锁定），脚本可以按文本匹配。

`BadMagic` / `UnsupportedVersion` 的存在理由：容器"这是什么东西"的两个
判据必须与"数据被截断"分开。

| 情况 | 变体 | `error_text` | CLI 实际输出 |
|---|---|---|---|
| 文件短于头部 / 符号体不全 | `TruncatedSymbol(actual, needed)` | `truncated symbol: got N bytes, expected M bytes` | 同左 |
| `count` 声明的条数比文件装得下的多（切在**记录边界**上） | `TruncatedSymbolRecords(readable, declared)` | `truncated symbol records: got N of M symbol(s); the file ends before the count declared in the header` | 同左 |
| 魔数不是 `LTC2` | `BadMagic` | `bad magic` | `not a ltcode container: bad magic` |
| 版本号本构建不支持 | `UnsupportedVersion(found, supported)` | `unsupported container version F, this build supports S` | 同左 |
| 头部字段越界 | `InvalidHeaderField(name, v, lo, hi)` | `invalid container header: NAME=V exceeds the maximum HI`（下界方向是 `... is below the minimum LO`） | 同左 |
| 读完符号后仍有多余字节 | `TrailingBytes(used, total)` | `trailing bytes after the last symbol: USED bytes consumed of TOTAL; this is not the same file that was packed` | 同左 |

> **为什么截断分成两个变体（LT42，2026-11-28）**：`TruncatedSymbol` 的两个
> 字段**一直是字节**（7 个调用点里有 6 个传 `remaining` / `4` / `8` / `n` /
> `data.length()` / `symbol_len`）。唯独"头部声明 `count` 条、剩余字节只够
> `count_max` 条"那一处传的是**符号条数**，却被渲染成
> `got 3 bytes, expected 4` —— 同一句话里两个不同量纲的数被写成同一单位，
> 用户会按字节去算"还差多少"。所以新增 `TruncatedSymbolRecords` 承载条数
> 量纲，`TruncatedSymbol` 保持字节量纲不变（既有调用点与测试锚点都不动）。
>
> 这是一次**措辞变更（非语义）**：错误的**判定条件**（何时报错、报哪个类别的
> 故障）完全不变，变的只是那句话里的单位与主语。CLI 退出码仍是 3。

六者对调用方的**动作指引**不同：截断 / 尾部多余 → 重传或该丢弃这批数据；
魔数不符 → 换一个正确的文件；版本不符 → 换版本或升级本构建；头部字段
越界 → 这个文件不该被本构建读。旧实现把前三者混进了两个不相干的变体
（魔数并进 `TruncatedSymbol`，版本并进 `SourceTooLarge`，于是输出
"source too large: K=3 exceeds the limit of 2"，一个版本号被当成源符号数）。
LT-G 又修了一次同类错位：`K` 变负曾报 `empty source`（把"头部字段非法"
说成"输入为空"）。

`BadMagic` 的文本**不带** `not a ltcode container:` 前缀：`cmd_decode` 已经
加了那一段，重复会让实际输出变成两个前缀叠在一起。

退出码映射：`CorruptionDetected` / `InvalidHeaderField` / `TrailingBytes` /
`ResourceLimitExceeded` / `InvalidSourceBlock` 一律走 **3**（输入错误），不是 **1**。理由：退出码 1 的语义是“还差几个
符号，再给我一些就能解”（调用方的正常控制流），而这三者是“这批数据
不可用”（调用方应该丢弃并重新接收），两者对调用方的动作指引不同。

## 10. CLI `cmd/ltcode`

```
ltcode encode   --input <file> --symbols K [--seed S] [--count N] [--out <file>]
ltcode decode   --input <file> [--out <file>] [--symbols K] [--seed S]
ltcode simulate --symbols K --overhead O [--trials T] [--seed S] [--symbol-len N]
ltcode curve    --symbols K --overheads a,b,c [--trials T] [--seed S] [--symbol-len N]
ltcode distcmp  --symbols K --overhead O [--trials T] [--seed S] [--symbol-len N]
```

默认值：`encode --out` 是 `<input>.ltc`，`decode --out` 是 `decoded.bin`；
三条度量命令省略 `--trials` 时均为 100，`--symbol-len` 省略时为 4。
这些默认值均已用真实 native 命令复核（2026-11-16）。

退出码：**0** 成功 / **1** 解码失败（数据不足）/ **2** 用法错误 / **3** 输入错误
（含容器损坏）。

`decode` 的 `--symbols` / `--seed` 是**可选核对项**：给了就必须与容器一致
（不一致报用法错误），不给就从文件读。这样"解码只需要这个文件"是真的。

所有命令的 `--seed` 默认 `0x4C54434F4445`（固定常数，不是时钟）。

**`seed + t` 会在 `UInt64` 上限回绕（LT22，2026-11-17 审计）**：三条度量命令的
试验种子是 `seed, seed+1, …`，因此 `--seed 18446744073709551615 --trials 3` 的
三个试验其实是 `MAX, 0, 1` —— 「种子区间」在极值处名不副实，会重复采样。
不崩、结果仍确定（`UInt64` 加法语义），本轮只把这条写成断言与注记
（`stats_contract_test.mbt` 的 `LT22:` 那条），行为未变。

### 只接受命名参数（LT-F）

每个参数都必须是显式命名的 `--option value` / `--option=value`。
**未知选项与位置参数一律是用法错误**（exit 2），报错回显原始 token：

```moonbit
pub fn accepted_keys(cmd : String) -> Array[String]
pub fn unknown_arg_error(args : Args, cmd : String) -> String   // 空串 = 干净
```

| 子命令 | 接受的键 |
|---|---|
| `encode` | `input symbols seed count out` |
| `decode` | `input out symbols seed` |
| `simulate` / `distcmp` | `symbols overhead trials seed symbol-len` |
| `curve` | `symbols overheads trials seed symbol-len` |
| `help` | （无） |

理由不是洁癖：`decode` 的 `--symbols` / `--seed` 是**可选核对项**，一个笔误
的键（`--seed` → `--seedx`）若被静默忽略，命令仍然打印
`decoded OK ... (checksum verified)` —— 用户以为核对过了。修复前实测
`--seedx 999999` 与尾随的 `some-junk` 都是 exit 0。

`parse_args` 因此同时记 `positional`（原位 token）与 `order`（**按 argv
顺序**的键名，报错顺序稳定）。数值形态不受影响：`--seed 0x...`、
`--trials -5`（负数是**值**）、`--overheads 1.0,1.1`、`--symbol-len 40`
全部照旧通过。

### 度量参数的量级上限（LT-B / LT2）

`simulate` / `curve` / `distcmp` 的四个参数直接决定循环次数或每次迭代的
分配量，超限一律 exit 2 并写明上限：

```moonbit
pub const LT_MAX_TRIALS      : Int32 = 10_000_000
pub const LT_MAX_RECEIVED    : Int32 = 4_000_000
pub const LT_MAX_SYMBOL_LEN  : Int32 = 1 << 20
/// LT6/LT7：单点 `trials × max(K, received)` 的工作预算上限
pub const LT_MAX_WORK        : Int64 = 2_000_000
/// LT8（2026-11-17）：字节轴。每个符号操作实际处理 symbol_len 字节
/// LT32（2026-11-21）：再乘上平均度上界 —— peel 每个收到符号要过 avg_degree
/// 个子集，6e9 是**真实**字节（实测 ≈157 MB/s ⇒ 38 s）
pub const LT_MAX_WORK_BYTES  : Int64 = 6_000_000_000
/// LT32 引入、LT-66 改形（见下），钳到 [7, 64]；实测 oh=2.0 下 K=100/1000/10000
/// 的平均度是 6.82 / 9.87 / 14.98（解析值 6.38 / 10.25 / 14.50，抽样噪声内一致）
/// LT-66（2026-12-03）：旧式 `n + 6` 从 K≈5e4 起**低于**实测 E[d]（2^20 处
/// 20 对 22.94，低估 1.147x），不再称得上「上界」。改成 n = ceil(ln K)、
/// n <= 9 取 n + 6、n >= 10 取 2n - 3（钳 [7, 64]）：对 K <= 2^20 每一档都是
/// 上界（最紧两档余量 6%），而 K <= 8103 的取值逐位不变（100 → 11、1000 → 13）
pub fn degree_factor_bound(k : Int32) -> Int32
/// LT9/LT27：encode 的完整容器文件上限（43 + count x (4 + symbol_len)）
pub const LT_MAX_CONTAINER_BYTES : Int64 = 1_073_741_824
/// LT10（2026-11-17）：curve 的点数上限与整条命令的总预算
pub const LT_MAX_OVERHEAD_POINTS : Int32 = 64
pub const LT_MAX_WORK_TOTAL      : Int64 = 10_000_000
pub const LT_MAX_WORK_BYTES_TOTAL : Int64 = 20_000_000_000

pub fn guard_trials(trials : Int32) -> String                       // 空串 = 放行
pub fn guard_overhead(k : Int32, overhead : Double) -> String
pub fn guard_work(trials : Int32, k : Int32, overhead : Double,
  symbol_len : Int32) -> String
/// LT14（2026-11-17）：distcmp 按实测 1.94x 保守记账 2x
pub fn guard_work_scaled(trials : Int32, k : Int32, overhead : Double,
  symbol_len : Int32, dist_factor : Int32) -> String
pub fn guard_overhead_points(points : Int32) -> String
pub fn guard_work_total(points : Int32, trials : Int32,
  total_work : Int64, total_bytes : Int64) -> String
/// container_size_bytes 保留 body 语义；bound_msg 按完整 file 判定（LT27）。
pub fn container_size_bytes(count : Int32, symbol_len : Int32) -> Int64
pub fn container_bytes_bound_msg(count : Int32, symbol_len : Int32) -> String
pub fn guard_symbol_len(symbol_len : Int32) -> String
/// LT2：`--symbols` 的域上界（与 encode 同一个上限，文案不同）
pub fn metric_symbols_bound_msg(k : Int32) -> String
```

`guard_overhead` 的守卫量是 **`K × overhead`（收到的符号数）**，不是
overhead 本身 —— 同一个 overhead 在 K=10 时无害、K=1<<20 时致命。它也显式
挡 `nan` / `inf`（`nan > 上限` 为 false，会静默放行）。

`guard_work`（LT6/LT7）的守卫量是 **`trials × max(K, received)`**。
LT-B 的三个上限是**独立**的，乘积没有守卫：每个因子都在域内时，
`simulate --symbols 1000000 --overhead 1.2 --trials 10`（1.2e7 符号操作）
debug 构建 > 17 分钟不终止，`simulate --symbols 1000 --overhead 1.2
--trials 10000000`（1.2e10）外推 ≈ 20 小时。

LT7（2026-11-16 审计）补上 received=0 / 小数 received 的镜像缺口：每个
trial 都先执行 `random_sources(K)`，并构造编解码两侧的 O(K) 分布表；只算
`trials×received` 会把 `K=1000, overhead=0.0001, trials=10000000` 记成 0，
实际却是 1e10 次源符号初始化量级。release native 实测同一 K、received=0 时
100/1000/5000 trials 为 209/610/2876ms，按最后一点外推上限组合约 1.6 小时。
每轮取 `max(K, received)` 后，overhead≥1 的既有预算值完全不变，而 0/小数
received 不再绕过固定成本；上界±1 与 README/DEMO 的全部度量锚点均有回归。

LT32（2026-11-21 审计）补齐字节轴漏掉的**平均度**：`peel` 里每个收到的符号
要过 `avg_degree` 个子集（`acc` 的分配与每次 XOR 消去都是 `symbol_len`
字节），所以字节轴必须是 `trials × max(K, received) × symbol_len ×
degree_factor_bound(K)`。实测 `stats.subset_slots / received`（oh=2.0,
c=0.1, δ=0.5）为 K=100 → 6.82、K=1000 → 9.87、K=10000 → 14.98，旧判据
因此低估约 9 倍，下面两条被放行：

```
simulate --symbols 1000 --overhead 2.0 --trials 1000 --symbol-len 800   91.0 s
simulate --symbols 1000 --overhead 1.2 --trials 1000 --symbol-len 800   48.5 s
```

补齐后**不改时间口径**：上限从 2e9 重定为 6e9 **真实**字节（实测吞吐
≈157 MB/s ⇒ 38 s，仍是原来的「40 s 量级」）。默认 `symbol-len=4` 的全部
文档命令仍在上限的 1% 以内（DEMO 的 9 点 × 500 曲线合计 2.4e8），
`--symbol-len 1048576 --trials 4`（实测 2.9 s/trial）放行、`trials=5` 拒。

上限 `2e6` 的依据（release native 实测，单符号成本随 K 超线性：
K=1000 → 6.1 µs、K=10000 → 19.9 µs、K=100000 → 215 µs、K=1e6 →
≥1630 µs，单 trial 1961 s 未跑完）：

- 下界锚点是 README 承诺的复现命令 `simulate --symbols 1000 --overhead
  1.2 --trials 1000` = **1.2e6**（文档数字 793/1000，PLAN 指定的样本量
  —— 上限取 1e6 会把这条文档命令误伤成 exit 2）；
- README / DEMO 的全部既有命令每点 ≤ 1.2e6，放行不卡边界；上限内最坏
  组合（2e6 × 1630 µs）按实测外推 ≈ 55 分钟，不存在天级挂死的合法组合；
- 无守卫时的天文组合（1e7 trials × 4e6 received = 4e13 符号操作，
  数十万年）在用法层就报错，文案带上符号操作总量与上限。

修复前这四处都是挂死（实测 40~60 秒不终止，非报错、非退出）：`--overhead
2500000`、`--overhead 1e300`、`--trials 2147483647`、`--symbol-len
2000000000`。根因是 `received_count` 的 `.to_int()` 对 2.5e9 与 1e300 都
**饱和**到 `2147483647`，随后进入 21 亿次的逐符号编码循环。

`--symbols` 本身（LT2，2026-11-13 审计）也是这条路径上的一环，且它的越界
**不是**量级问题而是**域**问题：上界由库的 `max_source_symbols()`（`1 << 20`）
定，`encode` 早在 LT-K 就按 exit 2 拒绝了同一个值，度量侧却漏掉，于是
`simulate --symbols 1048577` 一路走到 `random_sources(k)` 的 k 次分配
（**在** `SourceBlock::new` 的 K 检查之前），最后报
`simulate failed: source too large: K=...`、exit 3 —— 一个「输入文件非法」
的措辞，而度量命令根本没有输入文件，文案也没点名 `--symbols`。
现在三个度量命令都先查这一条（`check_metric_magnitudes` 的第一个判断），
文案由 `metric_symbols_bound_msg` 给出：

```
ltcode: --symbols must be <= 1048576 (got 1048577); the degree distribution
        table and the decoding CSR index are O(K), so measure at a smaller K
        and raise --overhead instead
```

不复用 `symbols_bound_msg`（encode 那条）是因为**下一步建议不同**：那句写
「把文件切分成几段分别编码」，而度量命令不读文件。同一个上界、两种建议，
比一句话两头都不对要清楚。

`encode --count` 的默认值 `ceil(1.5K)+1` 也会触顶（K=700000 → 1050001
> `LT_MAX_COUNT`）。那处用独立文案说明「**这是默认值**，你没传 --count」：

```moonbit
pub fn default_count(k : Int32) -> Int32
pub fn default_count_overflow_msg(k : Int32) -> String   // 空串 = 没触顶
pub fn explicit_count_overflow_msg(count : Int32) -> String
pub fn symbols_bound_msg(k : Int32) -> String            // 空串 = 放行
```

`default_count` 是 `(3K+1)/2 + 1`（即 `ceil(1.5K)+1`，整数算式，K 为奇数时
不靠浮点截断）。`--symbols` 与 `--count` 同域：两者越界都是**用法错误**
（exit 2），`symbols_bound_msg` 的文案点名 `--symbols` 与上界
`max_source_symbols()`（1<<20），不再把话推到「切不开输入」上
（2026-11-11 审计，LT-K）。

`encode` **末尾的可解性验算**（2026-11-12 followup，LT1）：

```moonbit
pub const LT_VERIFY_MAX_COUNT : Int32 = 4096
pub fn should_verify_solvability(count : Int32) -> Bool
pub fn solvability_note(k : Int32, count : Int32, missing : Int32) -> String  // 空串 = 不用说话
```

`encode` 写完容器后用**同一个解码器**试解一次（内部 `verify_solvability`，
私有；它只调 `@lib.decode_full`，不另写剥皮 —— 判据只能有一个来源）。
`solvability_note` 的文本被 README 逐字引用，`missing <= 0` 时返回空串：

- 解得出 → stdout 与修复前**逐字相同**（一个字节都不多）；
- 解不出 → 多一行
  `note: these N symbols cannot recover all K source symbols (M missing); decode will report INCOMPLETE - raise --count (the default is ceil(1.5K)+1)`；
- **退出码不变（仍 0）**：容器字段自洽，只是符号不够；这一行是提示不是错误。

`should_verify_solvability` 是成本闸门：只在 `1 <= count <= 4096` 时验算。
理由是验算 = 再解一遍（同一个 `count × 平均度数 × symbol_len` XOR 量），
无条件下跑等于让每次编码慢一倍；4096 覆盖默认 count 在 `K <= 2730` 时的全部
取值（`default_count(2730) = 4096`）。**超阈值时验算完全不跑**，因此「没有打印
提示」**不等于**「已验证可解」—— 这是 best-effort，`help` 与 README 都写明。
`--count 0` 不验算（零符号必然解不出），两条 `note:` 互斥，零符号那条优先。
回归见 `cmd/ltcode/solvability_note_wbtest.mbt`。

`encode --count 0` 是**合法但无意义**的组合：产出只有 43 字节头部、0 个编码
符号的容器（`entropy=0` 的合法容器），`decode` 对它如实报
`INCOMPLETE: missing K of K`、退出码 1。不拒绝是因为它本身结构完好
（可再补符号后解码），拒绝它会让"先建容器、后按需补符号"的用法无处落脚；
但别把它当"空文件编码" —— 空输入早在 `SourceBlock::from_bytes` 就被
`EmptySource` 拒掉了。

### `decode` 的缺失下标行有界（LT35，2026-11-24）

```moonbit
/// 最多列出多少个缺失下标
pub const LT_MAX_LISTED_MISSING : Int32 = 64
/// 有界渲染：返回 (选出的文本, 省略个数)，省略数由调用方如实说出
pub fn missing_preview(missing : Array[Int32], limit : Int32) -> (String, Int32)
```

`Incomplete` 的 `missing` 长度域是 `K`（上界 `max_source_symbols()` = `1 << 20`），
而 `decode` 原来把整份列表铺成一行。`--symbols 1048576 --count 0` 写出的
容器只有 **43 字节**（上一条明确承认它合法），修复前 `decode` 对它输出
**7,277,598 字节** stdout、单行 6,888,889 字符 —— 输入规模映射成控制台输出的
路径没有上界，与 LT33 / lincheck LC-31 同族。修复后只列前
`LT_MAX_LISTED_MISSING` 项并追加一行
`(N more indices not listed; this line is capped at 64 entries ...)`，
同一输入 379 字节。上限取 64 的理由：README / DEMO 逐字引用的 `K=100`
例子有 51 个缺失下标，必须保持逐字节不变。回归见
`cmd/ltcode/missing_preview_wbtest.mbt`。

`unpack_container` 对 `symbol_len` 的域校验只看字段自身
（`1 <= symbol_len <= Int32.MAX`），**不再**用「文件总长度」当上界：零符号
容器没有符号体，43 字节的头部长度会把 `symbol_len > 43` 的合法头部判死
（对 4000 字节 payload 即 K <= 93），于是编码端写得出、解码端读不回。
「不许为符号体做超长分配」由 `count` 一侧的剩余字节检查负责：每个符号占
`4 + symbol_len` 字节，`count >= 1` 时必然被卡住，`count == 0` 时不读任何
符号体。回归见 `count_zero_symbol_len_test.mbt`（2026-11-11 审计，LT-I）。

### 数值参数的三态与报错

数值参数**不再用 `T?`** 表示（`None` 无法区分"没给"和"给了垃圾"）。
`Args::int` / `uint64` / `double` 返回 `ArgNum[T]`：

```moonbit
pub(all) enum ArgNum[T] {
  Absent          // 这个参数没出现 → 用默认值，合法
  Present(T)      // 拿到了一个真值
  Invalid(String) // 出现了，但不是数 → 用法错误，exit 2；带原始 token 回显
}
```

规则（每一条都由 `cmd/ltcode/cli_test.mbt` 锁定）：

- **整数**：严格十进制，可有一个前导 `-`，必须在 `Int32` 范围内。
  `abc`、`1.5`、`2147483648`、`0x10` 全部是 `Invalid`。
- **种子**：十进制，或**显式 `0x` / `0X` 前缀**的十六进制（`0xabc` = 2748）。
  裸字母串 `abc` 是 `Invalid` —— 它**不是** `0xABC`。负号也是 `Invalid`，
  不会被悄悄归零。
- **浮点**：`@strconv` 负责词法，非有限值（`nan` / `inf` / `-inf`）判 `Invalid`。
- 报错文本统一由 `num_error(key, kind, raw)` 生成：
  `--symbols needs an integer, got 'abc'`（**带上用户写的原文**）。

> 为什么不用 `@strconv.parse_int` / `parse_int64(base=16)`：
> 前者会替调用方推断进制（`parse_int("0x10")` = 16），后者的
> `parse_int64("abc", base=16)` 合法返回 2748。参数层不能猜 ——
> 一个 token 的进制只能由它自己用 `0x` 前缀声明。

### `--overheads` 的列表语义

`parse_overheads_strict(spec) -> Result[Array[Double], String]` 是 `curve`
的入口，**任何一项非法都让整条命令失败**（exit 2，报错回显原始片段）：

```
ltcode: --overheads 'abc' is not a positive number
```

旧实现（`parse_overheads`，仍然保留）会静默丢弃非法项，于是
`--overheads 1.0,abc,1.5` 只跑两行、exit 0 —— 用户以为曲线覆盖三个点，
实际只有两个。度量工具悄悄缩小自己的工作范围比报错更糟，所以子命令
一律走严格入口。空段（`1.0,,1.5`）、非正数（`0` / `-1`）、`nan` / `inf`
同样被拒绝。
