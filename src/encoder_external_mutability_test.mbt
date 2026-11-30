///|
test "LT-60: exported Encoder fields cannot be changed independently" {
  let data = Bytes::make(100, b'\x42')
  let block = match @src.SourceBlock::from_bytes(data, 10) {
    Ok(b) => b
    Err(e) => abort("block: \{@src.error_text(e)}")
  }
  let enc = match @src.Encoder::new(block, 0x5AUL, 0.1, 0.5) {
    Ok(e) => e
    Err(e) => abort("encoder: \{@src.error_text(e)}")
  }
  // External API regression: private fields are absent from the imported package
  // interface (and therefore cannot be updated with `{ ..enc, c_q: 200 }`).
  assert_eq(enc.parameter_c(), 10)
  assert_eq(enc.parameter_delta(), 50)
  let bytes = @src.pack_container_streaming(enc, data, 0, 80) catch {
    e => abort(@src.error_text(e))
  }
  let container = @src.unpack_container(bytes) catch { _ => abort("unpack") }
  match @src.decode_verified(container) {
    @src.Complete(_) => ()
    @src.Incomplete(_, missing) => abort("missing \{missing.length()}")
  }
}
