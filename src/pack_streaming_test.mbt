///|
/// LT-53：`pack_container_streaming` 与 `pack_container` 的**逐字节等价**判据。
///
/// ## 为什么这条判据必须是网格，而不是一个样本
///
/// 两版实现的差别集中在三处：头部（共享 `write_header`，靠结构一致）、
/// 每个符号的 `index`（`put_u32` vs `put_u32_at`）、符号体（`@src.Encoder::symbol`
/// 的 `Bytes` 出参 vs `@src.Encoder::write_symbol_body` 就地 XOR）。这三处轴向
/// 互相独立，单点等价挡不住任何一轴的漂移：
///
/// - `K` 决定 `symbol_len = ceil(len / K)` 与 `subset_for` 的抽样域；
/// - `count` 决定符号区长度与「零符号容器」这条边界；
/// - `symbol_len` 决定每个符号体的字节数（`K=1` 时它等于整个 payload）；
/// - `first_index` 决定序号轴的起点（`put_u32_at` 的入参，array 版从
///   `Symbol.index` 来）。
///
/// 因此用 `K × count × symbol_len` 三轴乘积跑网格，`first_index` 再乘两档。
/// 判据是**逐字节相等**（整份容器，含 43 字节头），不是「长度相等」或
/// 「解出来一样」—— 后者允许头部字段漂移，而头部漂移正是 `unpack_container`
/// 会当场拒绝的那一类（「写得出、读不回」）。
///
/// ## 覆盖不到的部分（诚实标注）
///
/// - 越界输入的**错误**等价：逐字节判据只覆盖合法输入，那部分由
///   `LT-53: streaming 与 array 在越界输入上报同一个错误` 覆盖；
/// - 1 GiB 量级的真实分配：网格里最大的格子是 4 KB payload × 64 符号
///   （约 256 KB 容器），大内存行为由 native 峰值测量回路（见 HANDOVER
///   第 34 节 LT-53 条目）负责，不在 `moon test` 里做。

///|
/// 确定性载荷：同一 `len` 恒定生成同一串字节，网格可复现。
fn stream_probe_payload(len : Int32) -> Bytes {
  let b : FixedArray[Byte] = FixedArray::make(len, b'\x00')
  for i = 0; i < len; i = i + 1 {
    b[i] = ((i * 37 + 11) % 251).to_byte()
  }
  Bytes::from_array(b)
}

///|
/// 造一对 `(block, encoder)`；构造失败在本文件里就是判据失败（用 abort，
/// 不把错误吞成 false）。
fn stream_probe_encoder(
  payload : Bytes,
  k : Int32,
  seed : UInt64,
) -> (@src.SourceBlock, @src.Encoder) {
  let block = match @src.SourceBlock::from_bytes(payload, k) {
    Ok(b) => b
    Err(e) =>
      abort(
        "from_bytes(K=\{k}, len=\{payload.length()}): \{@src.error_text(e)}",
      )
  }
  let enc = match @src.Encoder::new(block, seed, 0.1, 0.5) {
    Ok(e) => e
    Err(e) => abort("encoder(K=\{k}): \{@src.error_text(e)}")
  }
  (block, enc)
}

///|
fn stream_bodies_differ_at(a : Bytes, b : Bytes) -> Int32 {
  let n = if a.length() < b.length() { a.length() } else { b.length() }
  let mut i = 0
  while i < n {
    if a[i] != b[i] {
      return i
    }
    i = i + 1
  }
  // 前缀相同：长度差本身就是第一处差异
  i
}

///|
test "LT-53: streaming 与 array 逐字节等价（K × count × symbol_len 网格）" {
  let lens = [1, 5, 17, 64, 257, 1000, 4000]
  let ks = [1, 2, 3, 7, 16, 100]
  let counts = [0, 1, 2, 5, 9]
  let firsts = [0, 7]
  let mut cells = 0
  for len in lens {
    let payload = stream_probe_payload(len)
    for k in ks {
      let (block, enc) = stream_probe_encoder(payload, k, 42UL)
      for count in counts {
        for first in firsts {
          let arrayed = @src.pack_container(
            block,
            42UL,
            payload,
            0.1,
            0.5,
            enc.symbols(first, count),
          ) catch {
            _ => abort("array pack raised (len=\{len}, K=\{k}, count=\{count})")
          }
          let streamed = @src.pack_container_streaming(
            enc, payload, 0.1, 0.5, first, count,
          ) catch {
            _ =>
              abort(
                "streaming pack raised (len=\{len}, K=\{k}, count=\{count})",
              )
          }
          assert_eq(streamed.length(), arrayed.length())
          let at = stream_bodies_differ_at(streamed, arrayed)
          if at != streamed.length() {
            abort(
              "byte \{at} differs (len=\{len}, K=\{k}, symbol_len=\{block.symbol_len}, count=\{count}, first=\{first})",
            )
          }
          cells = cells + 1
        }
      }
    }
  }
  // 7 × 6 × 5 × 2 = 420 格；写成断言是为了让「有人把网格删成单点」当场红
  assert_eq(cells, 420)
}

///|
test "LT-53: streaming 产出的容器能被自己的解码器读回（端到端）" {
  // 网格判据保证「streaming == array」，端到端判据保证「array 那套语义真的
  // 能解」—— 两条一起才排除「两条路径一起错成同一份坏容器」。
  let payload = stream_probe_payload(257)
  let (_, enc) = stream_probe_encoder(payload, 16, 99UL)
  let packed = @src.pack_container_streaming(enc, payload, 0.1, 0.5, 0, 80) catch {
    _ => abort("streaming pack raised")
  }
  let container = @src.unpack_container(packed) catch {
    _ => abort("unpack raised")
  }
  assert_eq(container.k, 16)
  assert_eq(container.payload_len, 257)
  assert_eq(container.symbols.length(), 80)
  assert_eq(container.symbols[0].index, 0)
  assert_eq(container.symbols[79].index, 79)
  match @src.decode_verified(container) {
    Complete(sources) => assert_eq(@src.reassemble(sources, 257), payload)
    Incomplete(_, missing) => abort("缺 \{missing.length()} 个符号")
  }
}

///|
test "LT-53: streaming 与 array 在越界输入上报同一个错误" {
  let payload = stream_probe_payload(40)
  let (block, enc) = stream_probe_encoder(payload, 4, 7UL)
  // 同一批坏输入分别喂给两条路径，错误必须逐条相同（`@src.LtError` 有 `Eq`）。
  // 空载荷、参数越界（c 太小 / delta 太大 / 非有限）走的是**共享**前置校验，
  // 这一条就是在锁「共享」本身：谁把某段校验只留在旧路径里，这里立刻红。
  let cases : Array[(Bytes, Double, Double)] = [
    (Bytes::make(0, b'\x00'), 0.1, 0.5),
    (payload, 0.004, 0.5),
    (payload, 0.1, 1.01),
    (payload, 0.1, 0.0),
  ]
  for (bad, c, delta) in cases {
    let arrayed = try {
      let _ = @src.pack_container(block, 7UL, bad, c, delta, enc.symbols(0, 2))
      None
    } catch {
      e => Some(e)
    }
    let streamed = try {
      let _ = @src.pack_container_streaming(enc, bad, c, delta, 0, 2)
      None
    } catch {
      e => Some(e)
    }
    assert_eq(streamed, arrayed)
    let raised = streamed is Some(_)
    assert_true(raised)
  }
  // 载荷超域（payload > K × symbol_len）走的是另一段共享校验。
  let long = stream_probe_payload(41)
  let arrayed_long = try {
    let _ = @src.pack_container(block, 7UL, long, 0.1, 0.5, enc.symbols(0, 2))
    None
  } catch {
    e => Some(e)
  }
  let streamed_long = try {
    let _ = @src.pack_container_streaming(enc, long, 0.1, 0.5, 0, 2)
    None
  } catch {
    e => Some(e)
  }
  assert_eq(streamed_long, arrayed_long)
  // 负 `count` 是**两条路径的形状差异**，不是共享校验能覆盖的那类：
  // array 版的 `count` 就是 `symbols.length()`，`enc.symbols(0, -1)` 给空数组，
  // 于是它写出一个 count=0 的 43 字节容器（合法，README 的 `--count 0` 契约）；
  // streaming 版的 count 是显式入参，负值必须自己拒 —— 否则头部会写进
  // 4294967295 而符号区一个都没有，正是「写得出、读不回」。这条差异在这里
  // 写成成对判据：array 版放行、streaming 版拒绝。
  let arrayed_neg = try {
    let _ = @src.pack_container(
      block,
      7UL,
      payload,
      0.1,
      0.5,
      enc.symbols(0, -1),
    )
    None
  } catch {
    e => Some(e)
  }
  let streamed_neg = try {
    let _ = @src.pack_container_streaming(enc, payload, 0.1, 0.5, 0, -1)
    None
  } catch {
    e => Some(e)
  }
  assert_eq(arrayed_neg, None)
  match streamed_neg {
    Some(@src.LtError::ResourceLimitExceeded(name, value, _)) => {
      assert_eq(name, "count")
      assert_eq(value, -1L)
    }
    Some(e) => abort("错误的错误: \{@src.error_text(e)}")
    None => abort("负 count 被写进了容器")
  }
}

///|
test "LT-53: 序号轴越界的容器不许写得出来" {
  let payload = stream_probe_payload(40)
  let (_, enc) = stream_probe_encoder(payload, 4, 7UL)
  // 负起点：写进去会被解码端读成 4294967295，重建出一个不存在的子集
  // （`subset_for` 对任何非负 UInt64 都能算，所以它不会报错，只会解错）。
  let neg = try {
    let _ = @src.pack_container_streaming(enc, payload, 0.1, 0.5, -1, 1)
    None
  } catch {
    e => Some(e)
  }
  match neg {
    Some(@src.LtError::ResourceLimitExceeded(name, _, _)) =>
      assert_eq(name, "symbol_index")
    Some(e) => abort("错误的错误: \{@src.error_text(e)}")
    None => abort("负序号被写进了容器")
  }
  // 末序号越过 Int32 上限：同样的域，报的是末序号而不是起点。
  let tail = try {
    let _ = @src.pack_container_streaming(
      enc, payload, 0.1, 0.5, 2_147_483_646, 4,
    )
    None
  } catch {
    e => Some(e)
  }
  match tail {
    Some(@src.LtError::ResourceLimitExceeded(name, value, high)) => {
      assert_eq(name, "symbol_index")
      assert_eq(value, 2_147_483_649L)
      assert_eq(high, 2_147_483_647L)
    }
    Some(e) => abort("错误的错误: \{@src.error_text(e)}")
    None => abort("越界末序号被写进了容器")
  }
  // 边界内（末序号正好等于上限）必须放行 —— 拒绝域是闭区间。
  let ok = try {
    let _ = @src.pack_container_streaming(
      enc, payload, 0.1, 0.5, 2_147_483_647, 1,
    )
    None
  } catch {
    e => Some(e)
  }
  assert_eq(ok, None)
}
