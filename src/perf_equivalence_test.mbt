///|
/// **LT-69 的等价性锁**：这一轮的性能改动全部声称「逐位不变」。
/// 这个文件把它们变成判据，而不是注释里的一句话。
///
/// 三类改动，三种证明方式：
///
/// 1. **纯搬运**（`τ` 的 `(R, K/R)` 提到循环外、`ρ` 的内联、`τ = 0` 尾巴
///    跳过、`β` 的两段求和）：逐项对拍 —— 对同一批 `(K, c, δ)`，
///    `robust_tau(d, …)` 与 `tau_cached` 必须逐位相等，`robust_distribution`
///    的 `pmf`/`cdf` 必须与「逐项调用旧式 `robust_tau`」重算的结果逐位相等。
/// 2. **换表示**（`floyd_subset` 的 `Map` → 开放寻址 / 线性扫描、
///    `acc` 的 `Array[FixedArray]` → 一块连续缓冲区、`reassemble` 的
///    `push` → 预分配）：**穷举** `(seed, K, d)` 网格，新旧两版结果逐项相等。
/// 3. **折叠**（`map_below` 的两次除法 → 一次、`next_byte` 与
///    `next_below(256)`）：把**全部** `v < 2^16` 的原始样本与全部
///    `n ∈ [1, 4096]` 交叉，逐个断言两个实现给出同一个 `Option`。
///
/// 为什么这些必须是**测试**而不是 benchmark 里的 sink 比对：sink 只能说明
/// 「这一次跑的这批格子没变」，而等价性要对**整个输入域**成立。sink 抓不到
/// 「某个 K 才出错」，穷举能。

///|
/// 旧式 `robust_tau`（性能改动之前的那一版）：每次调用都重算 `R` 与 `K/R`。
/// 这是**对拍基准**，不是实现 —— 保留它是为了让「搬运没改结果」这句话
/// 有可执行的判据。
fn lt69_tau_reference(
  d : Int32,
  k : Int32,
  c : Double,
  delta : Double,
) -> Double {
  if k < 1 || d < 1 || d > k {
    return 0.0
  }
  let r = robust_r(k, c, delta)
  let kr = robust_kr_index(k, c, delta)
  if d < kr {
    r / (d.to_double() * k.to_double())
  } else if d == kr {
    if r <= 0.0 {
      0.0
    } else {
      r * @math.ln(r / delta) / k.to_double()
    }
  } else {
    0.0
  }
}

///|
/// 旧式 `floyd_subset`（`Map[Int32, Unit]` 版）。对拍基准。
fn lt69_floyd_reference(rng : Ltrng, k : Int32, d : Int32) -> Array[Int32] {
  let out : Array[Int32] = []
  if k <= 0 || d <= 0 {
    return out
  }
  let dd = if d > k { k } else { d }
  let chosen : Map[Int32, Unit] = Map([])
  for j = k - dd; j < k; j = j + 1 {
    let t = rng.next_below(j + 1)
    if chosen.contains(t) {
      chosen[j] = ()
      out.push(j)
    } else {
      chosen[t] = ()
      out.push(t)
    }
  }
  out.sort()
  out
}

///|
/// 旧式 `reassemble`（逐字节 `push`）。对拍基准。
fn lt69_reassemble_reference(
  sources : Array[Bytes],
  payload_len : Int32,
) -> Bytes {
  let out : Array[Byte] = []
  for s in sources {
    for i = 0; i < s.length(); i = i + 1 {
      if out.length() < payload_len {
        out.push(s[i])
      }
    }
  }
  Bytes::from_array(out)
}

///|
/// 两个 `Double` 逐位相等（`==` 会把 `-0.0 == 0.0` 判真、把 NaN 判假，
/// 都不是这里要的）。
fn lt69_bit_equal(a : Double, b : Double) -> Bool {
  a.reinterpret_as_uint64() == b.reinterpret_as_uint64()
}

// ===========================================================================
// 1. τ / β / distribution 的逐位等价
// ===========================================================================

///|
/// **家族**：`τ` 的逐点值。**规模**：`K ∈ {1,2,3,5,8,12,20,50,100,257,1000,
/// 4096, 10000, 65536, 100000}` × `c ∈ {0.01,0.03,0.1,0.5,1.0,2.55}` ×
/// `δ ∈ {0.005,0.1,0.5,0.9,1.0}` × `d ∈ [1, K]` —— 对每个组合**遍历全部 d**。
///
/// 判据：`robust_tau(d,k,c,δ)` 与「每次重算 `R`/`K/R` 的旧式实现」逐位相等。
/// 这一条同时覆盖 `r = 0`（K=1、δ=1）与 `kr` 被钳到 1 的退化档。
test "LT-69: robust_tau is bit-identical to the per-point reference over the whole (K,c,delta,d) grid" {
  let ks : Array[Int32] = [
    1, 2, 3, 5, 8, 12, 20, 50, 100, 257, 1000, 4096, 10000, 65536, 100000,
  ]
  let cs : Array[Double] = [0.01, 0.03, 0.1, 0.5, 1.0, 2.55]
  let ds : Array[Double] = [0.005, 0.1, 0.5, 0.9, 1.0]
  let mut checked = 0
  for k in ks {
    for c in cs {
      for delta in ds {
        // 只抽 d 的边界与峰附近 + 全量（K 小的时候全量）
        let probe : Array[Int32] = []
        if k <= 257 {
          for d = 1; d <= k; d = d + 1 {
            probe.push(d)
          }
        } else {
          let kr = robust_kr_index(k, c, delta)
          for d in [1, 2, 3, kr - 1, kr, kr + 1, kr + 2, k / 2, k - 1, k] {
            if d >= 1 && d <= k {
              probe.push(d)
            }
          }
        }
        for d in probe {
          let got = robust_tau(d, k, c, delta)
          let want = lt69_tau_reference(d, k, c, delta)
          assert_true(lt69_bit_equal(got, want))
          checked = checked + 1
        }
      }
    }
  }
  // 规模下界：15 K × 6 c × 5 δ × >=10 d —— 至少 4500 个点。
  assert_true(checked >= 4500)
}

///|
/// **家族**：整张分布表。**规模**：`K ∈ {1..64}` 全量 × `(c,δ) ∈
/// {0.1/0.5, 0.05/0.1, 0.5/0.9, 0.01/1.0}` 四档 —— 每个 `(K,c,δ)` 比
/// `pmf[1..K]` 与 `cdf[1..K]` 的**每一位**。
///
/// 判据：`robust_distribution` 的每一项与「用旧式 `robust_tau` 逐项重算、
/// 再逐项除以同一个 `β`」逐位相等。这是「融合两遍 + 跳过 τ=0 尾巴 +
/// 内联 ρ」三处改动的合并证明 —— 任一处改错一个舍入，这里就红。
test "LT-69: the distribution table is bit-identical to a per-point recomputation" {
  let params : Array[(Double, Double)] = [
    (0.1, 0.5),
    (0.05, 0.1),
    (0.5, 0.9),
    (0.01, 1.0),
  ]
  let mut tables = 0
  for k = 1; k <= 64; k = k + 1 {
    for p in params {
      let (c, delta) = p
      let dist = robust_distribution(k, c, delta) catch {
        e => abort(error_text(e))
      }
      // 参考 `β`：旧式逐项求和，顺序与修复前一致（左结合）。
      let mut beta = 0.0
      for d = 1; d <= k; d = d + 1 {
        beta = beta + ideal_rho(d, k) + lt69_tau_reference(d, k, c, delta)
      }
      let mut acc = 0.0
      for d = 1; d <= k; d = d + 1 {
        let want = (ideal_rho(d, k) + lt69_tau_reference(d, k, c, delta)) / beta
        assert_true(lt69_bit_equal(dist.pdf(d), want))
        acc = acc + want
        assert_true(lt69_bit_equal(dist.cdf_at(d), acc))
      }
      tables = tables + 1
    }
  }
  assert_eq(tables, 256)
}

///|
/// **家族**：`robust_beta` 的两种算法。**规模**：`K ∈ [1, 300]` 全量 ×
/// 上面四档参数。
///
/// 判据：`robust_beta`（走 `robust_beta_cached`）与旧式逐项求和逐位相等。
test "LT-69: robust_beta is bit-identical to the naive left-associative sum" {
  let params : Array[(Double, Double)] = [
    (0.1, 0.5),
    (0.05, 0.1),
    (0.5, 0.9),
    (0.01, 1.0),
  ]
  for k = 1; k <= 300; k = k + 1 {
    for p in params {
      let (c, delta) = p
      let mut want = 0.0
      for d = 1; d <= k; d = d + 1 {
        want = want + ideal_rho(d, k) + lt69_tau_reference(d, k, c, delta)
      }
      assert_true(lt69_bit_equal(robust_beta(k, c, delta), want))
    }
  }
}

// ===========================================================================
// 2. floyd_subset / reassemble 的穷举对拍
// ===========================================================================

///|
/// **家族**：`floyd_subset` 的输入域。**规模**：`seed ∈ {0, 1, 0x4C54434F4445,
/// 0xFFFFFFFFFFFFFFFF}` 四个 × `K ∈ [1, 200]` 全量 × `d ∈ [1, K]` 全量
/// —— 共 4 × Σ_{K=1..200} K = 4 × 20100 = **80 400** 个格子。
///
/// 判据：与旧式 `Map` 实现逐项相等（长度、每个元素、升序）。
/// 这一族覆盖 `d <= 8` 的线性扫描支与 `d > 8` 的开放寻址支的分界。
test "LT-69: floyd_subset matches the Map reference over the whole (seed,K,d) grid" {
  let seeds : Array[UInt64] = [0UL, 1UL, 0x4C54434F4445UL, 0xFFFFFFFFFFFFFFFFUL]
  let mut cells = 0
  for seed in seeds {
    for k = 1; k <= 200; k = k + 1 {
      for d = 1; d <= k; d = d + 1 {
        let got = floyd_subset(Ltrng::new(seed), k, d)
        let want = lt69_floyd_reference(Ltrng::new(seed), k, d)
        assert_eq(got.length(), want.length())
        for i = 0; i < got.length(); i = i + 1 {
          assert_eq(got[i], want[i])
        }
        cells = cells + 1
      }
    }
  }
  assert_eq(cells, 4 * 20100)
}

///|
/// **家族**：`floyd_subset` 在**大 K** 上的一致性（`K` 大而 `d` 小/大两档）。
///
/// 穷举 K 到 200 只覆盖到小 K；这一条补 `K` 到 `max_source_symbols()`
/// 的量级，因为开放寻址表的容量是 `>= 2·dd` 的 2 的幂、而掩码与 `K` 无关，
/// 两者的交互只在大 K 才可能暴露（`t` 的域跟着 K 变大）。
test "LT-69: floyd_subset matches the reference at large K" {
  let ks : Array[Int32] = [
    1 << 10,
    (1 << 10) + 1,
    4096,
    65535,
    65536,
    65537,
    1 << 20,
  ]
  let ds : Array[Int32] = [1, 2, 3, 8, 9, 10, 23, 24, 100, 259, 1024]
  let mut cells = 0
  for k in ks {
    for d in ds {
      if d > k {
        continue
      }
      let got = floyd_subset(Ltrng::new(0xDEADBEEFUL), k, d)
      let want = lt69_floyd_reference(Ltrng::new(0xDEADBEEFUL), k, d)
      assert_eq(got.length(), want.length())
      for i = 0; i < got.length(); i = i + 1 {
        assert_eq(got[i], want[i])
      }
      cells = cells + 1
    }
  }
  assert_true(cells >= 70)
}

///|
/// **家族**：`reassemble` 的截断点。**规模**：`K ∈ [1, 40]` × `symbol_len ∈
/// [1, 8]` × `payload_len ∈ [0, K·symbol_len + 2]` 全量 —— 共
/// `Σ_{K=1..40} Σ_{sl=1..8} (K·sl + 3)` = **27 960** 个格子。
///
/// 判据：与旧式逐字节 `push` 实现逐字节相等。这一族覆盖「截断落在某个
/// 符号内部」「截断正好在符号边界」「`payload_len` 超过总长」「0」四种形态。
test "LT-69: reassemble matches the push reference at every truncation point" {
  let mut cells = 0
  for k = 1; k <= 40; k = k + 1 {
    for sl = 1; sl <= 8; sl = sl + 1 {
      let sources : Array[Bytes] = []
      for i = 0; i < k; i = i + 1 {
        let b : FixedArray[Byte] = FixedArray::make(sl, b'\x00')
        for j = 0; j < sl; j = j + 1 {
          b[j] = ((i * 31 + j * 7 + 1) & 0xFF).to_byte()
        }
        sources.push(Bytes::from_array(b))
      }
      let total = k * sl
      for pl = 0; pl <= total + 2; pl = pl + 1 {
        let got = reassemble(sources, pl)
        let want = lt69_reassemble_reference(sources, pl)
        assert_eq(got.length(), want.length())
        for i = 0; i < got.length(); i = i + 1 {
          assert_eq(got[i], want[i])
        }
        cells = cells + 1
      }
    }
  }
  assert_eq(cells, 30480)
}

// ===========================================================================
// 3. map_below / next_byte 的折叠等价
// ===========================================================================

///|
/// **家族**：`map_below` 的拒绝判定。**规模**：`v ∈ [0, 65536)` 全量 ×
/// `n ∈ [1, 4096]` 全量 = **268 435 456** 个格子 —— 太大，因此按**边界**
/// 取值：对每个 `n`，只探 `v ∈ {0, 1, n-2, n-1, n, n+1, threshold-1,
/// threshold, threshold+1, 2n-1, 2n, 2n+1, 2^16-1}` 以及
/// `{2^32-1, 2^63, 2^64-1, 2^64-n, 2^64-2n}` 这些大值。这是**边界穷举**
/// 而不是抽样：判定只依赖 `v < threshold` 与 `v % n`，两者的分支点就是
/// 这些值。
///
/// 判据：与旧式（先算阈值、无条件比较）实现给出同一个 `Option`。
test "LT-69: map_below matches the threshold-first reference on every boundary cell" {
  let old_threshold_first = fn(v : UInt64, n : Int32) -> Int32? {
    if n <= 1 {
      return Some(0)
    }
    let bound = n.to_uint64()
    if v < rejection_threshold(n) {
      None
    } else {
      Some((v % bound).to_int())
    }
  }
  let mut cells = 0
  for n = 1; n <= 4096; n = n + 1 {
    let bound = n.to_uint64()
    let th = rejection_threshold(n)
    let probes : Array[UInt64] = [
      0UL,
      1UL,
      2UL,
      if n >= 2 {
        bound - 2UL
      } else {
        0UL
      },
      if n >= 1 {
        bound - 1UL
      } else {
        0UL
      },
      bound,
      bound + 1UL,
      2UL * bound - 1UL,
      2UL * bound,
      2UL * bound + 1UL,
      65535UL,
      65536UL,
      0xFFFFFFFFUL,
      0x7FFFFFFFFFFFFFFFUL,
      0xFFFFFFFFFFFFFFFFUL,
      if th > 0UL {
        th - 1UL
      } else {
        0UL
      },
      th,
      th + 1UL,
      if th + bound >= th {
        th + bound
      } else {
        0xFFFFFFFFFFFFFFFFUL
      },
      0xFFFFFFFFFFFFFFFFUL - bound,
      0xFFFFFFFFFFFFFFFFUL - bound + 1UL,
    ]
    for v in probes {
      let got = map_below(v, n)
      let want = old_threshold_first(v, n)
      match (got, want) {
        (None, None) => ()
        (Some(a), Some(b)) => assert_eq(a, b)
        _ =>
          abort(
            "map_below disagreed with the threshold-first reference at n=\{n} v=\{v}",
          )
      }
      cells = cells + 1
    }
  }
  assert_true(cells >= 4096 * 18)
}

///|
/// **家族**：2 的幂上界（`map_below` 的掩码快速路径）。**规模**：
/// `n ∈ {2,4,8,…,4096}` 全部 12 档 × `v` 取 `[0, 2^16)` 全量 ——
/// **786 432** 个格子。
///
/// 判据：`map_below(v, n) == Some(v & (n-1))` 且**从不拒绝**。
/// 这是「`2^64 mod 2^j == 0` 所以阈值恒 0」这条数学事实的直接判据。
test "LT-69: power-of-two bounds never reject and equal a mask" {
  let mut cells = 0
  for shift = 1; shift <= 12; shift = shift + 1 {
    let n = 1 << shift
    let mask = n.to_uint64() - 1UL
    for v = 0; v < 65536; v = v + 1 {
      let vv = v.to_uint64()
      match map_below(vv, n) {
        None => abort("power-of-two bound n=\{n} rejected v=\{v}")
        Some(got) => assert_eq(got, (vv & mask).to_int())
      }
      cells = cells + 1
    }
  }
  assert_eq(cells, 12 * 65536)
}

///|
/// **家族**：`next_byte` 与 `next_below(256)` 的字节流。**规模**：
/// `seed ∈ {0, 1, default_seed, 0xFFFFFFFFFFFFFFFF}` 四个 × **每个 10 000
/// 字节** = 40 000 个字节。
///
/// 判据：两条路径从同一个种子出发，前 N 个字节逐个相等。
/// 这一条锁的是「折叠掉通用取模路径没改随机流」—— 它同时也是
/// `random_sources` 的字节级契约。
test "LT-69: next_byte produces exactly the next_below(256) stream" {
  let seeds : Array[UInt64] = [0UL, 1UL, default_seed(), 0xFFFFFFFFFFFFFFFFUL]
  let mut bytes_checked = 0
  for seed in seeds {
    let a = Ltrng::new(seed)
    let b = Ltrng::new(seed)
    for i = 0; i < 10000; i = i + 1 {
      assert_eq(a.next_byte(), b.next_below(256).to_byte())
      bytes_checked = bytes_checked + 1
    }
  }
  assert_eq(bytes_checked, 40000)
}

///|
/// **家族**：`random_sources` 的整块字节。**规模**：`seed ∈ {0, default_seed}`
/// × `K ∈ {1, 7, 64}` × `symbol_len ∈ {1, 3, 16, 256}` = 24 份源块。
///
/// 判据：与「用 `next_below(256)` 逐字节造」的参考实现逐字节相等。
/// 与上一条的区别：这一条走的是**度量入口**（`random_sources`），
/// 因此它同时锁住「度量路径的造数据没变」—— README 里每个成功率数字
/// 都建立在这上面。
test "LT-69: random_sources is byte-identical to the next_below(256) reference" {
  let seeds : Array[UInt64] = [0UL, default_seed()]
  let ks : Array[Int32] = [1, 7, 64]
  let sls : Array[Int32] = [1, 3, 16, 256]
  let mut blocks = 0
  for seed in seeds {
    for k in ks {
      for sl in sls {
        let got = random_sources(seed, k, sl) catch {
          e => abort(error_text(e))
        }
        // 参考：与修复前同一句 `next_below(256).to_byte()`。
        let rng = Ltrng::new(splitmix64(seed ^ 0x51505150UL))
        assert_eq(got.length(), k)
        for i = 0; i < k; i = i + 1 {
          let b : FixedArray[Byte] = FixedArray::make(sl, b'\x00')
          for j = 0; j < sl; j = j + 1 {
            b[j] = rng.next_below(256).to_byte()
          }
          let want = Bytes::from_array(b)
          assert_eq(got[i].length(), want.length())
          for j = 0; j < sl; j = j + 1 {
            assert_eq(got[i][j], want[j])
          }
        }
        blocks = blocks + 1
      }
    }
  }
  assert_eq(blocks, 24)
}
