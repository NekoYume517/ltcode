///|
test "LT60: pack_container rejects negative symbol index" {
  let data = Bytes::make(10, b'\x31')
  let block = match SourceBlock::from_bytes(data, 1) {
    Ok(b) => b
    Err(e) => abort("from_bytes: \{error_text(e)}")
  }
  let bad : Array[Symbol] = [
    Symbol::{ index: -1, data: Bytes::make(10, b'\x00'), },
  ]
  let outcome = try {
    let _ = pack_container(block, 1UL, data, 0.1, 0.5, bad)
    "accepted"
  } catch {
    LtError::ResourceLimitExceeded(name, value, limit) =>
      "limit:\{name}/\{value}/\{limit}"
    e => "other:\{error_text(e)}"
  }
  inspect(outcome, content="limit:symbol_index/-1/2147483647")
}
