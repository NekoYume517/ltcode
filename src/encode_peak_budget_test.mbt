///|
/// LT30（2026-11-21 审计）：`encode` 的峰值预算算术。
///
/// 这里的用例只跑标量与抛错，不申请任何大 buffer：判据必须在
/// `SourceBlock::from_bytes` / `Encoder::symbols` / `pack_container`
/// 之前就给出结论，这正是它的价值。
///
/// **LT47（2026-11-27）改过公式**：原来的 `payload + container_file_bytes`
/// 只数了一份符号区，实测峰值是它的 3.06 倍。**LT55（2026-11-29）又加了
/// 源符号区**：`SourceBlock::from_bytes` 把输入拷成 K 个等长源符号（外加
/// 一块 `work`），与 `payload` 同时活着，而公式只数了 `payload`。现在的形状是
///
/// ```text
///   payload + (K + 1) × symbol_len + 43 + 3 × count × (4 + symbol_len)
/// ```
///
/// 下面这些数值随公式一起更新 —— 它们不是"放宽到能过"，而是**新公式下的
/// 精确值**（元素都写出来，读者可以自己按公式核一遍）。
test "LT30/LT47/LT55: encode peak = payload + (K+1)·sl + 43 + 3 copies" {
  assert_eq(@src.encode_peak_bytes(0L, 0L, 1L, 1L), 45L)
  // 4000 + 101×40 + 43 + 3×300×44 = 4000 + 4040 + 43 + 39600
  assert_eq(@src.encode_peak_bytes(4000L, 300L, 40L, 100L), 47_683L)
  // 零符号：只剩固定项 4000 + 4040 + 43
  assert_eq(@src.encode_peak_bytes(4000L, 0L, 40L, 100L), 8_083L)
  // 与容器轴的差：固定项里比容器多出 `payload + (K+1)×sl`，再加两份符号区
  // （work/出参 + out 各一份）。
  assert_eq(
    @src.encode_peak_bytes(1_000L, 16L, 250L, 4L) -
    @src.container_file_bytes(16L, 250L),
    1_000L + 5L * 250L + 2L * 16L * 254L,
  )
}

///|
/// LT55（2026-11-29 审计）：两处结构性修正 —— 源符号区一份、以及
/// `3 × body` 的 Int64 回绕。
///
/// ## 源符号区（实测）
///
/// `--symbols 1000000 --count 1` 加 700 MiB 输入（`K=1e6` → `symbol_len=735`）：
///
/// ```text
///   旧公式声明  700,002,260 B（667.6 MiB）→ 闸门放行
///   真实峰值    1,459.6 MiB（OS PeakWorkingSetSize，3 次重复 stddev 0.01 MiB）
///   2.19 倍，且 1459.6 MiB > 1 GiB —— 闸门放行了一个越过自己预算 43% 的分配
/// ```
///
/// 根因：`SourceBlock::from_bytes` 的 `sources` 总和 ≈ payload（切块后
/// `∈ [payload, payload + K)`），再加上切块时那块 `work: FixedArray[symbol_len]`。
/// 小 `count` 时 `3 × body` 项趋近于 0，公式就只剩「一份 payload」，漏掉的
/// 正是这两块。
///
/// ## Int64 回绕
///
/// `count` 与 `symbol_len` 同时取 Int32 上限时 `3 × body = 1.38e19 > 9.22e18`。
/// 旧实现直接乘，回绕成**负数**，于是「峰值越大越容易通过闸门」——
/// 这是这条判据最坏的失效方向（放行而不是误拒）。
test "LT55: source block is counted, and 3 x body no longer wraps" {
  // 形状：多出来的正好是 (K+1)×symbol_len
  let peak = @src.encode_peak_bytes(4000L, 10L, 40L, 100L) catch {
    e => abort("encode_peak_bytes failed: \{@src.error_text(e)}")
  }
  assert_eq(peak - (4000L + 43L + 3L * 10L * 44L), 101L * 40L)
  // 实测爆点：700 MiB 输入、K=1e6、一个符号
  let payload : Int64 = 734_003_200L
  let k : Int64 = 1_000_000L
  let symbol_len : Int64 = 735L
  let declared = @src.encode_peak_bytes(payload, 1L, symbol_len, k) catch {
    e => abort("encode_peak_bytes failed: \{@src.error_text(e)}")
  }
  assert_eq(declared, payload + 1_000_001L * 735L + 43L + 3L * 739L)
  // 1,469,000,000 B 量级：必须被闸门拒绝（旧公式 700,002,260 放行）
  assert_true(declared > 1_073_741_824L)
  let rejected = Ok(@src.check_encode_budget(payload, 1L, symbol_len, k)) catch {
    e => Err(e)
  }
  assert_true(rejected is Err(_))
  // 溢出：不再回绕成负数，也不再饱和，而是报错
  let overflow = Ok(
    @src.encode_peak_bytes(0L, 2_147_483_647L, 2_147_483_647L, 1L),
  ) catch {
    e => Err(e)
  }
  match overflow {
    Ok(v) => abort("Int64 溢出没有报错，返回了 \{v}")
    Err(@src.ResourceLimitExceeded(name, _, _)) =>
      assert_eq(name, "encode_peak_bytes")
    Err(other) => abort("wrong error: \{@src.error_text(other)}")
  }
}

///|
test "LT30: check_encode_budget accepts the documented encode commands" {
  @src.check_encode_budget(4000L, 300L, 40L, 100L)
  @src.check_encode_budget(4000L, 0L, 40L, 100L)
  @src.check_encode_budget(4000L, 151L, 40L, 100L)
  @src.check_encode_budget(0L, 0L, 1L, 1L)
}

///|
test "LT30: check_encode_budget rejects both measured blowups" {
  // encode --count 0 --input <1.1 GiB>（修复前放行，峰值 2219.5 MiB）
  let result = Ok(
    @src.check_encode_budget(1_153_433_600L, 0L, 11_534_336L, 100L),
  ) catch {
    e => Err(e)
  }
  match result {
    Ok(_) => abort("1.1 GiB payload with --count 0 accepted")
    Err(e) =>
      match e {
        @src.ResourceLimitExceeded(name, actual, limit) => {
          assert_eq(name, "encode_peak_bytes")
          // 1_153_433_600 + 101 × 11_534_336 + 43 + 3 × 0 × sl
          assert_eq(actual, 2_318_401_579L)
          assert_eq(limit, 1_073_741_824L)
        }
        other => abort("wrong error: \{@src.error_text(other)}")
      }
  }
  // encode --symbols 1 --count 2 --input <500 MiB>（修复前放行，峰值 4009.2 MiB）
  let result = Ok(@src.check_encode_budget(524_288_000L, 2L, 524_288_000L, 1L)) catch {
    e => Err(e)
  }
  assert_true(result is Err(_))
}

///|
/// LT30 / LT47 / LT55：峰值闸门的边界精确且双向。
///
/// 取 `count = 1, symbol_len = 1, K = 1`（固定项 `2 × 1`，符号区 `3 × 5`），
/// `payload = limit - 43 - 2 - 15` 时**恰好**等于上限 → 放行；
/// `payload + 1` → 拒绝。
test "LT30/LT47/LT55: encode peak boundary is exact and bidirectional" {
  let limit = 1_073_741_824L
  let exact_payload = limit - 43L - 2L - 15L
  assert_eq(
    @src.encode_peak_bytes(exact_payload, 1L, 1L, 1L) catch {
      e => abort("encode_peak_bytes failed: \{@src.error_text(e)}")
    },
    limit,
  )
  @src.check_encode_budget(exact_payload, 1L, 1L, 1L)
  let result = Ok(@src.check_encode_budget(exact_payload + 1L, 1L, 1L, 1L)) catch {
    e => Err(e)
  }
  assert_true(result is Err(_))
}

///|
test "LT30: encode peak rejects negative and out-of-Int32 scalars" {
  for
    input in [
      (-1L, 1L, 1L, 1L), // payload_len < 0
      (0L, -1L, 1L, 1L), // count < 0
      (0L, 1L, 0L, 1L), // symbol_len < 1
      (0L, 2_147_483_648L, 1L, 1L), // count 出 Int32
      (2_147_483_648L, 0L, 1L, 1L), // payload_len 出 Int32
      (0L, 1L, 1L, 0L), // K < 1（源块域与 SourceBlock 一致）
      (0L, 1L, 1L, 2_147_483_648L), // K 出 Int32
      (0L, 1L, 1L, 1_048_577L), // K 过 max_source_symbols（2^20 + 1）
    ] {
    let result = Ok(
      @src.check_encode_budget(input.0, input.1, input.2, input.3),
    ) catch {
      e => Err(e)
    }
    assert_true(result is Err(_))
  }
}
