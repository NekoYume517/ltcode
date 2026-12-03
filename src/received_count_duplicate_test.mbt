///|
/// **LT-69 的 (c) 类删除证据**：`received_count_checked` 与
/// `@lib.received_count` 返回**同一个值**。
///
/// ## 背景
///
/// `cmd/ltcode/cli.mbt` 里有一个私有函数 `received_count_checked`，它的
/// 文档写着：
///
/// > 与 `@lib.received_count` **同一个公式**，但**不在 Int32 上饱和**：
/// > 超限时返回 `Int32` 最大值让守卫看得见。
/// >
/// > 为什么不直接用库里的 `received_count`：它的 `.to_int()` 会把 2.5e9 与
/// > 1e300 都饱和成 2147483647
///
/// **这句话是错的**，而它错的方式恰好是 LT-68 那一类：两个函数都写
/// `(k.to_double() * overhead).to_int()`，而 `.to_int()` 对超范围输入
/// **本来就会饱和到 2147483647**。也就是说 `received_count_checked`
/// 除了多一次 `k <= 0` 判断（那个分支两边都返回 0）之外，与库函数
/// 逐值相同 —— 它不提供任何库函数没有的信息，而守卫拿到的数字与直接
/// 调用库函数一模一样。
///
/// 因此这是一份**重复记账**（LT-69 的 (c) 类）：删掉它、让四个调用点直接
/// 用 `@lib.received_count`，行为逐值不变。这个文件就是那条证据 ——
/// 它把「逐值相同」从注释里的一句话变成可执行的判据。
///
/// ## 为什么这条判据在删除之后仍然留着
///
/// 它是**回归锁**：如果将来有人重新引入一个「不饱和」的变体并声称它
/// 与库函数不同，这条测试会立刻红，并要求他先证明差别真的存在。

///|
/// 删除前 `cmd/ltcode/cli.mbt` 里那个函数的逐字副本。对拍基准。
///
/// 保留它是为了让「删掉的那份代码与库函数等价」这句话可以被**重跑**，
/// 而不是只能相信这一次的结论。
fn lt69_received_count_checked_reference(k : Int32, overhead : Double) -> Int32 {
  if overhead <= 0.0 || k <= 0 {
    0
  } else {
    let n = (k.to_double() * overhead).to_int()
    if n < 0 {
      0
    } else {
      n
    }
  }
}

///|
/// **家族**：`received_count` 的输入域。**规模**：`k ∈ {0,1,2,3,10,100,1000,
/// 65535, 1<<20, 2^31-1}` × `overhead ∈ {0, -1, -1e300, 1e-300, 0.5, 1.0,
/// 1.05, 1.2, 1.5, 2.0, 4.0, 1e9, 1e300, inf, -inf, nan}` 全交叉 ——
/// **160** 个格子，含全部「饱和」「负」「非有限」边界。
///
/// 判据：删除的那份实现与 `@lib.received_count` 逐值相等。
/// 这一族覆盖了文档声称两者会分道扬镳的那三档（2.5e9 / 1e300 / inf），
/// 而它们**全都相等**。
test "LT-69: the deleted CLI received_count_checked was identical to the library's received_count" {
  let ks : Array[Int32] = [
    0,
    1,
    2,
    3,
    10,
    100,
    1000,
    65535,
    1 << 20,
    2147483647,
  ]
  let ohs : Array[Double] = [
    0.0,
    -1.0,
    -1.0e300,
    1.0e-300,
    0.5,
    1.0,
    1.05,
    1.2,
    1.5,
    2.0,
    4.0,
    1.0e9,
    1.0e300,
    1.0 / 0.0,
    -1.0 / 0.0,
    0.0 / 0.0,
  ]
  let mut cells = 0
  for k in ks {
    for oh in ohs {
      let got = received_count(k, oh)
      let want = lt69_received_count_checked_reference(k, oh)
      assert_eq(got, want)
      cells = cells + 1
    }
  }
  assert_eq(cells, 160)
}

///|
/// 上面那一族的**结论行**：文档声称两者不同的那三档，实际完全相同。
///
/// 这一条单独写出来，是因为它是删除决定的**唯一**理由。如果哪天它红了，
/// 说明库函数真的开始与「不饱和」语义分家 —— 那时应当修库函数或保留
/// 一个真有不同的变体，而不是无脑删。
test "LT-69: the saturation story that justified the duplicate is false" {
  // 2.5e9 与 1e300 都会被 `.to_int()` 饱和成同一个 Int32 上限。
  assert_eq(received_count(1000, 2.5e6), 2147483647)
  assert_eq(received_count(1000, 1.0e297), 2147483647)
  // 于是「让守卫看见真实量级」这件事，库函数与那份副本一样做不到。
  assert_eq(
    lt69_received_count_checked_reference(1000, 2.5e6),
    received_count(1000, 2.5e6),
  )
  assert_eq(
    lt69_received_count_checked_reference(1000, 1.0e297),
    received_count(1000, 1.0e297),
  )
}
