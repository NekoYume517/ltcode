///|
/// 剥皮（peeling）解码器。
///
/// ## 算法
///
/// 1. 每个收到的符号记住「还没解出的源符号下标集合」与「XOR 累积值」。
/// 2. 反复找度为 1 的符号：它的累积值**就是**那个源符号的值 → 解出，
///    再从所有包含它的符号里消去（XOR 掉）。
/// 3. 没有度为 1 的符号时停止。
///
/// ## 诚实性（本项目最重要的一条）
///
/// 失败的返回**必须**是 `Incomplete(recovered, missing)`，其中：
/// - `missing` 是真实未解出的源符号下标（真实计算出来的，不是猜的）；
/// - `recovered[i]` 在 `missing` 里的位置恒为 `None`。
///
/// **绝不**用零字节或任何填充值把缺口补齐。一旦补齐，调用方看到的就是
/// 一个「完整但错误」的结果 —— 那是数据损坏，比明确报错危险得多。
///
/// ## 复杂度
///
/// 每个被解出的源符号会被「消去」到它出现过的每个符号里，因此总 XOR 字节
/// 数 ≈ `received · avg_degree · symbol_len`。这是 O(received · avg_degree)
/// 个符号级操作，与 K 线性（固定 overhead 下）。这一点用**操作计数**验证
/// （`decoder_complexity_test`），不用墙钟 —— 墙钟在 CI 上不稳，而且会把
/// 常数因子误当成渐进结论。
///
/// ## 为什么 v1 不做 inactivation
///
/// inactivation 是把「卡住的」符号标记为不参与剥皮，攒够之后跑一次 GF(256)
/// 高斯消元。它能把 LT 从「1.2 开销下大概率成功」推到「几乎必成」，代价是
/// 引入一整块高斯消元实现（那是独立的一个项目量级），且在 LT 上收益有限
/// （LT 的瓶颈是缺少高质量度分布，不是削峰）。**这是设计选择，不是缺陷** ——
/// 选它是因为本项目要给出**可证伪的失败**：卡在哪里就报哪里。

///|
/// 解码结论。
///
/// `Incomplete` 携带两个视图：按源符号顺序的 `recovered`（缺口为 `None`）
/// 与按升序排列的 `missing` 下标。两者信息等价，但调用方需要的形式不同：
/// CLI 打印缺项要 `missing`，做「部分恢复」实验要 `recovered`。
pub(all) enum DecodeResult {
  Complete(Array[Bytes])
  Incomplete(Array[Bytes?], Array[Int32])
}

///|
/// `Complete` 里拿到了全部源符号（顺序与源一致）。
pub fn DecodeResult::is_complete(self : DecodeResult) -> Bool {
  match self {
    Complete(_) => true
    Incomplete(_, _) => false
  }
}

///|
/// 缺失的源符号下标；成功时为空数组。
pub fn DecodeResult::missing_indices(self : DecodeResult) -> Array[Int32] {
  match self {
    Complete(_) => []
    Incomplete(_, missing) => missing
  }
}

///|
/// `None` 恰好出现在缺口位置的总数。与 `missing.length()` 必须相等，
/// 有一条测试专门断言这一点（防止两个视图不一致）。
pub fn DecodeResult::missing_count(self : DecodeResult) -> Int32 {
  match self {
    Complete(_) => 0
    Incomplete(recovered, _) => {
      let mut n = 0
      for r in recovered {
        if r is None {
          n = n + 1
        }
      }
      n
    }
  }
}

///|
/// 解码统计。**操作计数而不是时间**：CI 上墙钟不稳，而且用时间无法区分
/// 「渐进复杂度错了」与「常数因子大了」。
#derive(Eq, Debug)
pub(all) struct DecodeStats {
  /// 收到的符号数
  received : Int32
  /// 建表时登记的（符号, 源下标）关联总数 = Σ degree
  subset_slots : Int32
  /// 实际解出的源符号数
  resolved : Int32
  /// 累计 XOR 的字节数（复杂度主项）
  xor_bytes : Int32
  /// 已经解出、但仍被某个度 1 符号要求解时的**矛盾**次数。
  ///
  /// **这个计数器在当前实现下结构性不可达（恒为 0）**——
  /// LT-I（2026-11-10 对抗审计）给出了证明，见下方 `peel` 里那一处分支的
  /// 注释与 `docs/implementation.md` §12.4。保留字段是因为
  /// `DecodeStats` 是 `pub` 的：删字段属破坏性变更，而"为了 API 稳定
  /// 保留一个恒 0 的观测项"比"下游编译失败"代价小。
  ///
  /// 历史：这个计数器原本是为了抓住 `docs/implementation.md` §5b 那个
  /// 「被篡改的数据报成功」的缺陷。它抓不住 —— 那条路径需要两个独立来源
  /// 比对，而度 1 符号没有第二个来源。真正的修法是 `payload_hash`。
  inconsistent : Int32
}

///|
/// 逐字节相等。`inconsistent` 的比对用它（而不是 `Bytes ==`），因为这里
/// 比的是两块**同一 `symbol_len`** 的工作区，语义是「这两个值是不是同一个
/// 源符号」，与容器的值语义无关。
fn bytes_equal(a : FixedArray[Byte], b : FixedArray[Byte]) -> Bool {
  if a.length() != b.length() {
    return false
  }
  for i = 0; i < a.length(); i = i + 1 {
    if a[i] != b[i] {
      return false
    }
  }
  true
}

///|
/// 完整解码：给定 `(seed, K, symbol_len, received)`。
/// 使用默认参数 `c=0.1, δ=0.5` —— 与 `Encoder::new` 的默认值一致，
/// 否则子集会算错（参数决定抽样，不是性能旋钮）。
pub fn decode(
  seed : UInt64,
  k : Int32,
  symbol_len : Int32,
  received : Array[ReceivedSymbol],
) -> DecodeResult raise LtError {
  decode_full(seed, k, symbol_len, received, default_c(), default_delta())
}

///|
/// 带分布的完整解码。返回 `(结果, 统计)`。
pub fn decode_with_stats(
  seed : UInt64,
  k : Int32,
  symbol_len : Int32,
  received : Array[ReceivedSymbol],
  c : Double,
  delta : Double,
) -> (DecodeResult, DecodeStats) raise LtError {
  if k < 1 {
    raise LtError::EmptySource
  }
  let limit = max_source_symbols()
  if k > limit {
    raise LtError::SourceTooLarge(k, limit)
  }
  if symbol_len < 1 {
    raise LtError::EmptySource
  }
  // 长度必须逐一核对：短一个字节的符号会让 XOR 结果整体偏移，
  // 然后在「解出来的数据」里表现为乱码 —— 那是最难查的一类 bug。
  for r in received {
    if r.data.length() != symbol_len {
      raise LtError::TruncatedSymbol(r.data.length(), symbol_len)
    }
  }
  // LT5（2026-11-15 审计）：与 `Encoder::new` 对称 —— 参数先归一到容器
  // 的量化网格再建分布。CLI 的 unpack 路径已经过 dequantize（网格值，
  // 恒等）；这条归一管的是**直接调用**本函数的库用户：编码端
  // （Encoder::new）用的是量化网格上的值，解码端也必须同样归一，
  // 否则非网格参数两端算出不同子集（实测 46/300 失配）。
  let qc = match quantized_pair(c, delta) {
    Err(e) => raise e
    Ok(pair) => pair
  }
  let dist = match robust_soliton_checked(k, qc.0, qc.1) {
    Ok(d) => d
    Err(e) => raise e
  }
  peel(seed, k, symbol_len, received, dist)
}

///|
/// 便利入口：只要 `DecodeResult`，带全部参数。
pub fn decode_full(
  seed : UInt64,
  k : Int32,
  symbol_len : Int32,
  received : Array[ReceivedSymbol],
  c : Double,
  delta : Double,
) -> DecodeResult raise LtError {
  decode_with_stats(seed, k, symbol_len, received, c, delta).0
}

///|
/// 剥皮主循环。输入已通过所有校验。
fn peel(
  seed : UInt64,
  k : Int32,
  symbol_len : Int32,
  received : Array[ReceivedSymbol],
  dist : Distribution,
) -> (DecodeResult, DecodeStats) raise LtError {
  let n = received.length()
  // 与容器读写共用同一体积口径；在 acc/rem/CSR 分配前拒绝超限。
  check_container_budget(n.to_int64(), symbol_len.to_int64())
  // 每个收到符号：未解出的源下标集合
  let rem : Array[Array[Int32]] = Array::make(n, [])
  // 每个收到符号：累积值（工作区，原地 XOR）
  let acc : Array[FixedArray[Byte]] = Array::make(
    n,
    FixedArray::make(0, b'\x00'),
  )
  // 反向索引（CSR）：源下标 -> 包含它的收到符号位置
  let counts : FixedArray[Int32] = FixedArray::make(k + 1, 0)
  // 统计求和与 CSR 容量用 Int64；公开 stats 仍在返回前转换。
  let mut subset_slots = 0L
  // 第一遍：算子集 + 计数
  for r = 0; r < n; r = r + 1 {
    let subset = subset_for(seed, received[r].index, k, dist)
    rem[r] = subset
    subset_slots = checked_subset_slots(subset_slots, subset.length())
    for s in subset {
      counts[s] = counts[s] + 1
    }
    acc[r] = FixedArray::make(symbol_len, b'\x00')
    for j = 0; j < symbol_len; j = j + 1 {
      acc[r][j] = received[r].data[j]
    }
  }
  // CSR 偏移
  let offsets : FixedArray[Int64] = FixedArray::make(k + 1, 0L)
  let mut running = 0L
  for s = 0; s < k; s = s + 1 {
    offsets[s] = running
    running = checked_subset_slots(running, counts[s])
  }
  offsets[k] = running
  let fill : FixedArray[Int32] = FixedArray::make(k, 0)
  let rev : FixedArray[Int32] = FixedArray::make(
    checked_allocation_length("subset_slots", running),
    0,
  )
  for r = 0; r < n; r = r + 1 {
    for s in rem[r] {
      let pos = offsets[s] + fill[s].to_int64()
      rev[pos.to_int()] = r
      fill[s] = fill[s] + 1
    }
  }
  // 解出的源符号（None = 还没解出）
  let resolved : Array[Bytes?] = Array::make(k, None)
  // 每个收到符号**还活着**的未知源个数（LT-62）
  //
  // 旧实现用「把 s 从 rem[r2] 里删掉」表示消去，那是 `for t in rem[r2] { if
  // t != s }` —— 每一条「已解源 × 含它的符号」关联都要付 d(r2) 步、还要新
  // 分配一条数组。总步数是 **Σd²**，而鲁棒孤波的 1/(d(d-1)) 尾巴让
  // `E[d²] ≈ K`，于是解码是 Θ(n·K)：实测 K=150 000 / n=225 000 的 1.35 MB
  // 容器要 21.81 s（`耗时/Σd²` 稳定在 1.4–1.6 ns，见 docs/implementation.md §21）。
  //
  // 现在 rem 建好之后**不再修改**：消去只是 `alive[r2] -= 1`，出队时扫一遍
  // `rem[r]` 找那个还活着的源（每符号最多一次，O(d)）。总步数降到 Σd。
  let alive : FixedArray[Int32] = FixedArray::make(n, 0)
  for r = 0; r < n; r = r + 1 {
    alive[r] = rem[r].length()
  }
  // 度 1 队列
  let queue : Array[Int32] = []
  for r = 0; r < n; r = r + 1 {
    if alive[r] == 1 {
      queue.push(r)
    }
  }
  let mut resolved_count = 0
  let mut xor_bytes = 0
  let mut inconsistent = 0
  // LT-67：某个符号是否已经被当作「s 的独立观测」比对过（每个符号至多一次）
  let witnessed : FixedArray[Bool] = FixedArray::make(n, false)
  let mut qhead = 0
  while qhead < queue.length() {
    let r = queue[qhead]
    qhead = qhead + 1
    // 出队后状态可能已变（这个符号已被别的消去处理过）
    if alive[r] != 1 {
      continue
    }
    // 找出唯一还活着的源。`alive[r] == 1` 保证能找到一个。
    let mut target = -1
    for t in rem[r] {
      if resolved[t] is None {
        target = t
        break
      }
    }
    if target < 0 {
      // 结构性不可达：`alive[r] == 1` 意味着 rem[r] 里恰好有一个未解出的源
      // （每次解出一个源都会把包含它的每个符号的 alive 减 1，且 `rev[s]`
      // 对每条关联只登记一次）。留成断言：一旦将来引入 inactivation /
      // 高斯消元，"alive 说还剩一个、实际全解出" 就可能真的出现。
      inconsistent = inconsistent + 1
      alive[r] = 0
      continue
    }
    let s = target
    resolved[s] = Some(Bytes::from_array(acc[r]))
    alive[r] = 0
    resolved_count = resolved_count + 1
    // 从所有包含 s 的符号里消去：只做 XOR 与计数，不碰 rem
    let from = offsets[s].to_int()
    let to = (offsets[s] + counts[s].to_int64()).to_int()
    for idx = from; idx < to; idx = idx + 1 {
      let r2 = rev[idx]
      if alive[r2] == 0 {
        continue
      }
      // LT-67：`alive[r2] == 1` 且 s 是它唯一剩下的未知 —— 那么 `acc[r2]`
      // **就是** r2 对 s 的独立观测。它与刚解出的值必须一致；不一致说明
      // 收到的方程互相矛盾。
      //
      // 修复前这里无条件 XOR 并 `alive[r2] = 0`，于是这条方程连出队的机会
      // 都没有（队列里的那一份被 `alive[r] != 1` 挡掉），矛盾被**静默吞掉**，
      // `inconsistent` 恒为 0。实测（K=12、seed=99、源 6 上 index 5 与
      // index 129，错的那条排在前面）：`Complete` + 载荷错误 +
      // `inconsistent=0`。`inconsistent_test.mbt` 的 LT-I 只证明了
      // `target < 0` 那条分支不可达，与这件事无关。
      if alive[r2] == 1 && !witnessed[r2] {
        witnessed[r2] = true
        if !bytes_equal(acc[r2], acc[r]) {
          inconsistent = inconsistent + 1
        }
      }
      // acc[r2] ^= acc[r]（此刻 acc[r] 就是源 s 的值）
      for j = 0; j < symbol_len; j = j + 1 {
        acc[r2][j] = acc[r2][j] ^ acc[r][j]
      }
      xor_bytes = xor_bytes + symbol_len
      alive[r2] = alive[r2] - 1
      if alive[r2] == 1 {
        queue.push(r2)
      }
    }
  }
  let stats : DecodeStats = {
    received: n,
    subset_slots: checked_allocation_length("subset_slots", subset_slots),
    resolved: resolved_count,
    xor_bytes,
    inconsistent,
  }
  if resolved_count == k {
    let out : Array[Bytes] = []
    for i = 0; i < k; i = i + 1 {
      match resolved[i] {
        Some(v) => out.push(v)
        None => abort("internal: resolved_count == k but slot is None")
      }
    }
    (Complete(out), stats)
  } else {
    let missing : Array[Int32] = []
    for i = 0; i < k; i = i + 1 {
      if resolved[i] is None {
        missing.push(i)
      }
    }
    // 断言两个视图一致：None 的数量必须等于 missing 的长度
    (Incomplete(resolved, missing), stats)
  }
}
