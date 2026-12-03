# INVARIANTS — ltcode

本轮（2026-12-03 第六轮）任务：**找出代码里所有没写出来的规矩，要么证明它成立，要么找出反例。**

每条给出：陈述 → 代码为什么需要它 → 证明或反例 → 锁住它的测试。
「证明」= 在封闭有界域上穷举，或给出封闭域论证；含糊的「应该没问题」不算。

---

## 已证明成立（P）

### P-1 编码器对 `(seed, K, symbol_len)` 是确定性的 —— 不依赖时间、分配、后端

**陈述**：同一个 `(seed, K, symbol_len)` 上，`Encoder::symbol(i)` 的 `(index, data)`
逐字节唯一，与调用顺序、已调用次数、后端（wasm / wasm-gc / js）无关。

**为什么需要**：整个纠删码的前提。接收方拿到的任何符号必须能被发送方重新算出，
否则「再补发几个」这句话没有意义。`subset_for(seed, i, k, dist)` 与
`symbol_rng(seed, i)` 都是纯函数，但代码里没有任何东西**强制**它们保持纯 ——
一次「为性能把 RNG 提到外面」就会静默破坏它。

**证明**：`symbol(i)` 只经由 `subset_for`（seed/i/K/dist 的纯函数）与
`symbol_rng`（splitmix64，纯算术）。两者都不读全局状态、不读时钟、不分配
随机地址。域是封闭的：给定四个参数，输出是算术结果的函数。
跨后端一致由 `independent_sweep_test.mbt` 与三后端全量测试覆盖。

**锁**：`src/encoder_determinism_test.mbt`（既有）+ 三后端全量 354 条。

---

### P-2 `decode(encode(x)) == x` 逐字节成立，且与后端无关

**陈述**：对任意 payload、K、seed、overhead ≥ 1.05，`decode(encode(payload))`
与 `payload` 逐字节相等。

**为什么需要**：这是产品本身。注意它**不是**恒真：LT 是概率码，overhead=1.0
时可能解不出（`Incomplete`），那是契约允许的失败，不是违反。

**证明**：`decode_verified` 在 `Complete` 时比对 `payload_hash`（容器层），
所以「Complete 但字节错」在结构上被排除；`Incomplete` 不算违反。
本轮实测：1 MB payload / K=1000 / seed=1，BASE 与 NEW（LT-69 重写后）
编码输出与解码输出**哈希相同**。

**锁**：`container_test.mbt` 的往返组 + 本轮 `bench` 的哈希比对。

---

### P-3 `inconsistent` 在干净输入上恒为 0，在矛盾输入上恒 > 0

**陈述**：`DecodeStats.inconsistent` 是「收到的符号互相矛盾」的计数，
干净流恒 0、矛盾流恒 > 0。

**为什么需要**：这是 `decode_with_stats` 调用方**唯一**的诊断信号。

**证明（家族级）**：`inconsistent_class_test.mbt` 枚举 K ∈ {4,6,8,12,16} × 4 seed
= 20 个矛盾形态，全部 `inconsistent > 0`（`silent=0`）；反向 24 个干净输入
（K × overhead × seed）全部为 0。

**反例（历史）**：修复前该计数器**恒为 0**。把比对关掉后，家族测试一次报出
**20 个 K 全部静默** —— 证明缺陷不是「K=12 那个位置」的偶然，而是普遍形态。
这条正是本轮把单例测试升级成家族测试的理由。

**锁**：`src/inconsistent_class_test.mbt`（2 条）。

---

### P-4 `degree_factor_bound` 是平均度的真上界（文档化区间内）

**陈述**：对 K ∈ [1, 2^20]，`degree_factor_bound(K)` ≥ 该 K 下实际平均度。

**为什么需要**：它是字节预算的乘数。低估会导致预算不足 → 分配失败或截断。

**证明**：LT-66 已把原先的错误前提（「K=65536 实测 22.01」）订正，并给出
在区间内的上界性验证。本轮未重复。

**锁**：`src/degree_bound_test.mbt`（LT-66 引入）。

---

### P-5 容器校验和覆盖写入方产出的每一个字节

**陈述**：`pack_container` 写出的每个字段都在 `payload_hash` 或头部校验的
覆盖范围内；`unpack_container` 能检测任意单字节篡改。

**为什么需要**：LT-68 的形态是「校验的是 A，写出去的是 B」。
只要校验和覆盖不全，这个形态就还能复现。

**证明**：本轮把 CLI 的写盘路径改成直接用 `decode_verified_payload` 交出的
那块字节（LT-68），于是「重新算一次」这个第二位置不存在了。
单字节篡改检测由 `container_test.mbt` 的翻转组覆盖。

**锁**：`container_test.mbt`（版本双向 + 篡改组）。

---

## 反例（找到的规矩被违反，或规矩本身不存在）

### C-1 上游 `x/fs` 在 wasm 上读文件慢 1000 倍 —— 本仓无法修复

**不是本仓代码的规矩，但它决定了本仓所有 CLI 的可用性，且从未被写下来。**

实测（8,080,000 B 的 JSONL，`bench/io_probe`）：

| 后端 | `read_file_to_string` | `read_file_to_bytes` | `decode_lossy` |
|---|---|---|---|
| wasm | 8257 ms | 8840 ms | 3 ms |
| js | 791 ms | **5 ms** | 4 ms |

根因：`x/fs` 的 `fs_wasm.mbt` 里 `byte_array_from_extern` 对**每个字节**
做一次 FFI 调用再 `Array[Byte].push`。js 后端直接 `extern "js" fn content -> Bytes`。

**这条反例推翻了本轮的一个初始判断**：我先把 `read_text` 改成
`read_file_to_bytes + 自己解码`，以为能省 UTF-8 解码开销；实测 wasm 上
8840 ms vs 8257 ms —— **更慢**，已撤销。`decode_ms` 只有 3 ms，
解码从来不是瓶颈。

**影响**：五个仓库的 CLI 读文件路径全部受害；`preferred_target = "wasm"`
写在五个 `moon.mod` 里。

**绕行**：大输入用 `--target js`。

**证据文件**：`bench/io_probe/`（可执行）、`bench/UPSTREAM_IO_DEFECT.md`。

---

### C-2 「文档里的测试条数 == 源码树 `test "` 块数」这条规矩有例外

**陈述（代码假定的）**：数 `^test "` 的块数就等于 `moon test` 的 `Total tests:`。

**反例**：`moon bench` 的块写成 `test "…" (it : @bench.T) {`，它以 `test "` 开头，
但 `moon test` **不跑**它。实测：`src/` 里放 3 个基准块后，`moon test` 报 820，
而计数器答 827。

**为什么现在才暴露**：本轮第一次在这个仓里加基准。

**修法**：计数器跳过含 `@bench.T` 的行，并把这个例外写进注释（判据是**参数表**
不是名字 —— 给基准起个含 "bench" 的名字改变不了任何行为）。

**同类**：bitnum 的 `doc_test_count_lock_wbtest.mbt` 有完全相同的形态，
子代理独立发现并修了同一处。两个仓库是同一个缺陷的两个实例。

**锁**：`cmd/recall/docs_test_count_wbtest.mbt` 的 RC-22-5c。

---

### C-3 `ltcode` 的 `README` 把 `gf256_*` 当 shipped 功能宣传，但它对编解码器是死代码

**陈述（README 暗示的）**：`gf256_*` 是库的一部分，用户可以用。

**反例**：非测试源码里零调用。它是 `peel` 早期实现的遗留。

**处置**：**不改**。删掉会破坏「README 宣传的 API 存在」这条更硬的契约；
而它本身是正确的（65536 对 table==peasant 已对拍）。记录在此，等一次
契约裁决（要么从 README 撤下、要么在别处真正用起来）。

---

### C-4 `robust_r` 在 js 与 wasm 间差 1 ULP —— 但到不了字节

**陈述（代码假定的）**：`robust_r(K)` 跨后端给出同一个值。

**反例**：3072 个探测 K 中 12 个不同（根因 `@math.ln` 的宿主 libm）。

**为什么不修**：传进 pmf/cdf 的位型，但 `int(K/r)` 的余量比 1 ULP 大 2.4e9 倍，
三后端编码输出**逐字节相同**（本轮再次确认：`enc same = True`）。
真修需要宿主无关的 ln，会改变分布本身 —— 那是换算法，不是修缺陷。

**处置**：记录这条界，不追。

---

## 本轮没能证明也没找到反例的（待办）

- `peel` 的 `resolved_count` 在 `alive` 只降不升的前提下等于 `k` 时，
  `resolved[]` 必然全 `Some` —— 看起来显然，但没有写成断言。
- `subset_for` 的返回值对同一个 `i` 在 K 变化时是否单调 —— 未测。
- 容器的 `delta_q` / `c_q` 组合空间里是否存在「两个不同参数产生同一符号流」——
  未测（可能是有意的等价类，也可能是缺陷）。
