///|
/// **LT-64**：把流式打包的网格产物做成**可读的黄金摘要**（`inspect` 而不是断言）。
///
/// 为什么再写一遍网格：`src/pack_streaming_test.mbt` 判的是「两条路径彼此
/// 相等」，那只锁住**相对**一致 —— 两条路径一起漂（比如头部字段顺序换了、
/// PRNG 常量改了、分布公式改了）它照样全绿，因为它两边都变。这里锁的是
/// **绝对字节**：把每个 `(len, K)` 组合下 10 个容器（`count ∈ {0,1,2,5,9}` ×
/// `first_index ∈ {0,7}`）串起来算一个 FNV-1a 64 摘要，整张表作为
/// `inspect` 的黄金值放在测试文件里。
///
/// 好处：格式一变，`moon test -u` 会给出**一行行**的 diff（哪些 `(len, K)`
/// 变了），而不是只报「某处字节不等」。坏处：改公式时必须人工确认每一行
/// 都该变 —— 这正是想要的那道人工关口。
///
/// 判据里不放时间、不放内存：只放字节。
fn lt64_payload(len : Int32) -> Bytes {
  let b : FixedArray[Byte] = FixedArray::make(len, b'\x00')
  for i = 0; i < len; i = i + 1 {
    b[i] = ((i * 37 + 11) % 251).to_byte()
  }
  Bytes::from_array(b)
}

///|
test "LT-64: streaming pack grid, absolute-byte golden summary" {
  let lens = [1, 5, 17, 64, 257, 1000, 4000]
  let ks = [1, 2, 3, 7, 16, 100]
  let counts = [0, 1, 2, 5, 9]
  let firsts = [0, 7]
  let report = StringBuilder()
  let mut cells = 0
  for len in lens {
    let payload = lt64_payload(len)
    for k in ks {
      let block = match @src.SourceBlock::from_bytes(payload, k) {
        Ok(b) => b
        Err(e) => abort(@src.error_text(e))
      }
      let enc = match @src.Encoder::new(block, 42UL, 0.1, 0.5) {
        Ok(e) => e
        Err(e) => abort(@src.error_text(e))
      }
      let joined : Array[Byte] = []
      for count in counts {
        for first in firsts {
          let packed = @src.pack_container_streaming(enc, payload, first, count) catch {
            e => abort(@src.error_text(e))
          }
          for i = 0; i < packed.length(); i = i + 1 {
            joined.push(packed[i])
          }
          cells = cells + 1
        }
      }
      let bytes = Bytes::from_array(joined)
      report.write_string(
        "len=\{len} K=\{k}: hash=\{@src.payload_hash(bytes)} bytes=\{bytes.length()}",
      )
      report.write_string("\n")
    }
  }
  assert_eq(cells, 420)
  inspect(
    report.to_string(),
    content=(
      #|len=1 K=1: hash=7477194572087858388 bytes=600
      #|len=1 K=2: hash=14264141035702619777 bytes=600
      #|len=1 K=3: hash=5688461391213932438 bytes=600
      #|len=1 K=7: hash=8191763655226502377 bytes=600
      #|len=1 K=16: hash=7893666890223744555 bytes=600
      #|len=1 K=100: hash=15511781597558132684 bytes=600
      #|len=5 K=1: hash=2947687785548715504 bytes=736
      #|len=5 K=2: hash=1825385148603965355 bytes=668
      #|len=5 K=3: hash=14564829191439041234 bytes=634
      #|len=5 K=7: hash=1998164071792487786 bytes=600
      #|len=5 K=16: hash=1487160249731235983 bytes=600
      #|len=5 K=100: hash=2731654374664293674 bytes=600
      #|len=17 K=1: hash=17418170158522915652 bytes=1144
      #|len=17 K=2: hash=7700346860012331460 bytes=872
      #|len=17 K=3: hash=10353314043485742811 bytes=770
      #|len=17 K=7: hash=3705939591424159776 bytes=668
      #|len=17 K=16: hash=6403805566947683606 bytes=634
      #|len=17 K=100: hash=13588084369959983403 bytes=600
      #|len=64 K=1: hash=17646444738939535298 bytes=2742
      #|len=64 K=2: hash=7087451354676595909 bytes=1654
      #|len=64 K=3: hash=8622838591621168900 bytes=1314
      #|len=64 K=7: hash=2444698872558753529 bytes=906
      #|len=64 K=16: hash=11124081456144537101 bytes=702
      #|len=64 K=100: hash=11443299858917288503 bytes=600
      #|len=257 K=1: hash=5870002116156207960 bytes=9304
      #|len=257 K=2: hash=3157104957944084424 bytes=4952
      #|len=257 K=3: hash=18322002026091335365 bytes=3490
      #|len=257 K=7: hash=4180515499516662555 bytes=1824
      #|len=257 K=16: hash=8171823888867895110 bytes=1144
      #|len=257 K=100: hash=6788913115919012025 bytes=668
      #|len=1000 K=1: hash=8418791259738320440 bytes=34566
      #|len=1000 K=2: hash=7113678366368145144 bytes=17566
      #|len=1000 K=3: hash=6984516572095984503 bytes=11922
      #|len=1000 K=7: hash=15950676555254816639 bytes=5428
      #|len=1000 K=16: hash=5041833942364818749 bytes=2708
      #|len=1000 K=100: hash=284448733151431013 bytes=906
      #|len=4000 K=1: hash=1540459036815717504 bytes=136566
      #|len=4000 K=2: hash=14101735178434034826 bytes=68566
      #|len=4000 K=3: hash=3403949801212131204 bytes=45922
      #|len=4000 K=7: hash=13330802511779739490 bytes=20014
      #|len=4000 K=16: hash=14601731367954488705 bytes=9066
      #|len=4000 K=100: hash=78816994619121602 bytes=1926
      #|
    ),
  )
}
