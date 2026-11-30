///|
/// **LT-59**：容器头里的 `(c, delta)` 只能有一个来源 —— `Encoder` 自己。
///
/// ## 现象（修复前）
///
/// `pack_container_streaming` 当时是
/// `(enc, payload, c, delta, first, count)`，而 `Encoder` 只记 `seed` /
/// `block` / `dist`，**不记得自己用哪对参数建的分布**。于是可以
///
/// ```text
///   enc = Encoder::new(block, seed, 0.1, 0.5)          // 按 c=0.1 抽样
///   bytes = pack_container_streaming(enc, payload, 2.0, 0.5, 0, 40)   // 头写 c=2.0
/// ```
///
/// 打包成功、`unpack_container` 成功、`decode` 报
/// `payload checksum mismatch: got 0xe90db070cba232b2, expected 0x8cce6bbd436d68df`。
/// 同一段文档还写着「不存在自相矛盾的输入」—— 对 `seed` 成立、对 `c`/`delta`
/// 不成立，坑被自己的注释声明为不存在。
///
/// ## 判据
///
/// 1. `Encoder` 记的是**量化值**（头里那两个字节），且与 `quantize_param`
///    对原始入参的结果一致 —— 存原始值会在非网格参数上重演 LT5
///    （编码端用 `c`、解码端用量化像，实测 300 个符号里 46 个方程失效）。
/// 2. 流式入口的签名里**没有** `c`/`delta` 可传，头里的值恒等于编码器的值；
///    对 `c=1000`（钳位到 2.55）这种「原始入参 ≠ 实际采用值」的输入，
///    产物必须与「用 2.55 亲手打包」逐字节相同。
/// 3. 老入口 `pack_container` 仍可被喂一组不匹配的符号（它是序列化器），
///    但它产出的容器**必然读不回** —— 这条把缺陷的症状钉住，同时证明
///    `verify_symbols_match_params` 抓的是真问题。
/// 4. 「只抽查 `symbols[0]`」不够：参数只差一格时 K=4 的 256 个种子里
///    index 0 **全部**相同（100% 漏检）。这是选择全量核对的实测依据。
fn lt59_payload(len : Int32) -> Bytes {
  let b : FixedArray[Byte] = FixedArray::make(len, b'\x00')
  for i = 0; i < len; i = i + 1 {
    b[i] = ((i * 37 + 11) % 251).to_byte()
  }
  Bytes::from_array(b)
}

///|
test "LT-59: Encoder remembers the quantized (c, delta) it actually used" {
  let block = match @src.SourceBlock::from_bytes(lt59_payload(400), 4) {
    Ok(b) => b
    Err(e) => abort(@src.error_text(e))
  }
  // 网格点：原样记住
  let grid = match @src.Encoder::new(block, 1UL, 0.1, 0.5) {
    Ok(e) => e
    Err(e) => abort(@src.error_text(e))
  }
  assert_eq(grid.parameter_c(), 10)
  assert_eq(grid.parameter_delta(), 50)
  // 非网格点：记的是**量化后**的值（0.014 → 1 → 0.01），不是原始入参
  let off_grid = match @src.Encoder::new(block, 1UL, 0.014, 0.5) {
    Ok(e) => e
    Err(e) => abort(@src.error_text(e))
  }
  assert_eq(off_grid.parameter_c(), 1)
  assert_eq(@src.dequantize_param(off_grid.parameter_c()), 0.01)
  // 越像但可钳位的：c=1000 → 255（= 2.55），与 LT5/LT11 的钳位契约同源
  let clamped = match @src.Encoder::new(block, 1UL, 1000.0, 0.5) {
    Ok(e) => e
    Err(e) => abort(@src.error_text(e))
  }
  assert_eq(clamped.parameter_c(), 255)
  assert_eq(@src.dequantize_param(clamped.parameter_c()), 2.55)
}

///|
test "LT-59: streaming header always carries the encoder's own parameters" {
  let payload = lt59_payload(4000)
  let block = match @src.SourceBlock::from_bytes(payload, 4) {
    Ok(b) => b
    Err(e) => abort(@src.error_text(e))
  }
  // 原始入参 1000 与「实际采用」2.55 不是一个数：头里必须是后者。
  let enc = match @src.Encoder::new(block, 42UL, 1000.0, 0.5) {
    Ok(e) => e
    Err(e) => abort(@src.error_text(e))
  }
  let streamed = @src.pack_container_streaming(enc, payload, 0, 40) catch {
    e => abort(@src.error_text(e))
  }
  let container = @src.unpack_container(streamed) catch { _ => abort("unpack") }
  assert_eq(container.c, 2.55)
  assert_eq(container.delta, 0.5)
  // 与「亲手按 2.55 打包」逐字节相同 —— 头里的值来自编码器，不是调用方
  let arrayed = @src.pack_container(
    block,
    42UL,
    payload,
    2.55,
    0.5,
    enc.symbols(0, 40),
  ) catch {
    e => abort(@src.error_text(e))
  }
  assert_eq(streamed.length(), arrayed.length())
  assert_true(streamed == arrayed)
  // 端到端：读得回、逐字节还原
  let decoded = Ok(@src.decode_verified(container)) catch { e => Err(e) }
  match decoded {
    Ok(Complete(sources)) =>
      assert_true(@src.reassemble(sources, 4000) == payload)
    Ok(Incomplete(_, missing)) => abort("missing \{missing.length()}")
    Err(e) => abort(@src.error_text(e))
  }
}

///|
test "LT-59: mismatched parameters produce a container that cannot be decoded" {
  // 老入口仍能构造这个状态（它是序列化器）；后果必须被如实记录：
  // 打包成功、读头成功、解码报 CorruptionDetected。
  let payload = lt59_payload(40)
  let block = match @src.SourceBlock::from_bytes(payload, 4) {
    Ok(b) => b
    Err(e) => abort(@src.error_text(e))
  }
  let enc = match @src.Encoder::new(block, 7UL, 0.1, 0.5) {
    Ok(e) => e
    Err(e) => abort(@src.error_text(e))
  }
  let symbols = enc.symbols(0, 40)
  // 符号按 c=0.1 生成，头写 c=2.0
  let packed = @src.pack_container(block, 7UL, payload, 2.0, 0.5, symbols) catch {
    e => abort(@src.error_text(e))
  }
  let container = @src.unpack_container(packed) catch { _ => abort("unpack") }
  let decoded = Ok(@src.decode_verified(container)) catch { e => Err(e) }
  match decoded {
    Err(@src.CorruptionDetected(_, _)) => ()
    Err(e) => abort("wrong error: \{@src.error_text(e)}")
    Ok(Complete(_)) =>
      abort(
        "解码居然成功了 —— 这个组合本该报 checksum mismatch",
      )
    Ok(Incomplete(_, _)) => abort("INCOMPLETE 而不是 checksum mismatch")
  }
  // 显式校验能在这个状态**写盘之前**抓住它：同一个 symbols 换成真参数就过
  let bad = Ok(@src.verify_symbols_match_params(block, 7UL, 2.0, 0.5, symbols)) catch {
    e => Err(e)
  }
  match bad {
    Ok(_) => abort("verify_symbols_match_params 没抓到参数不一致")
    // seed=7、K=4 恰好落在「index 0 的两套参数符号体相同」的 78/256 里
    // （见本文件最后一条用例）：抽查会放过它，全量核对报的是更靠后的符号。
    Err(@src.SymbolsDoNotMatchParams(index)) => assert_eq(index, 1)
    Err(e) => abort("wrong error: \{@src.error_text(e)}")
  }
  let good = Ok(@src.verify_symbols_match_params(block, 7UL, 0.1, 0.5, symbols)) catch {
    e => Err(e)
  }
  match good {
    Ok(_) => ()
    Err(e) => abort("一致的一组被判不一致: \{@src.error_text(e)}")
  }
  let empty = Ok(@src.verify_symbols_match_params(block, 7UL, 2.0, 0.5, [])) catch {
    e => Err(e)
  }
  assert_true(empty is Ok(_))
}

///|
/// 「只抽查第一个符号」为什么不够 —— 把实测的漏检率钉住。
///
/// 判据：两套参数下 `index 0` 的符号体逐字节相同的种子数。相同 = 抽查漏检。
/// 参数只差一格（`0.1` vs `0.11`）时 K=4 是 **256/256 全同**，也就是抽查
/// 对这种最容易犯的错**完全无效**；K=100 也有 204/256。所以 `pack_container`
/// 的显式校验选的是全量，而不是抽查。
test "LT-59: a symbol-0 spot check would miss most mismatches" {
  let payload = lt59_payload(4000)
  let cases : Array[(Int32, Double, Double, Int32)] = [
    (4, 0.1, 2.0, 78),
    (4, 0.1, 0.11, 256),
    (100, 0.1, 2.0, 16),
    (100, 0.1, 0.11, 204),
  ]
  for (k, c1, c2, want_same) in cases {
    let block = match @src.SourceBlock::from_bytes(payload, k) {
      Ok(b) => b
      Err(e) => abort(@src.error_text(e))
    }
    let mut same = 0
    for s = 0; s < 256; s = s + 1 {
      let seed = s.to_uint64()
      let e1 = match @src.Encoder::new(block, seed, c1, 0.5) {
        Ok(e) => e
        Err(e) => abort(@src.error_text(e))
      }
      let e2 = match @src.Encoder::new(block, seed, c2, 0.5) {
        Ok(e) => e
        Err(e) => abort(@src.error_text(e))
      }
      if e1.symbol(0).data == e2.symbol(0).data {
        same = same + 1
      }
    }
    assert_eq(same, want_same)
  }
}
