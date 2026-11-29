///|
/// `ltcode` CLI。
///
/// 用法（PLAN.md §9）：
///
/// ```
/// ltcode encode  --input <file> --symbols K --seed S --count N --out <file>
/// ltcode decode  --input <file> --symbols K --seed S --out <file>
/// ltcode simulate --symbols K --overhead 1.2 --trials 100 --seed S
/// ltcode curve    --symbols K --overheads 1.0,1.1,1.2,1.5 --trials 100 --seed S
/// ```
///
/// 退出码：0 成功 / 1 解码失败（数据不足）/ 2 用法错误 / 3 输入错误。
///
/// 设计取舍：`decode` **不需要** `--symbols` / `--seed`（文件自描述）。
/// PLAN 的签名里带了它们，但如果强制要求，那张「解码只需要这个文件」的
/// 契约就成了空话。因此这两个参数是**可选覆盖**：给了就核对，不一致时报错
/// （防手滑），不给就从文件读。

///|
fn usage() -> String {
  let sb = StringBuilder()
  sb.write_string("ltcode — rateless erasure coding (Luby Transform)\n")
  sb.write_string("\n")
  sb.write_string("  ltcode encode   --input <file> --symbols K [--seed S] ")
  sb.write_string("[--count N] [--out <file>]\n")
  sb.write_string("  ltcode decode   --input <file> [--out <file>] ")
  sb.write_string("[--symbols K] [--seed S]\n")
  sb.write_string("  ltcode simulate --symbols K --overhead O [--trials T] ")
  sb.write_string("[--seed S] [--symbol-len N]\n")
  sb.write_string(
    "  ltcode curve    --symbols K --overheads a,b,c [--trials T] ",
  )
  sb.write_string("[--seed S] [--symbol-len N]\n")
  sb.write_string("  ltcode distcmp  --symbols K --overhead O [--trials T] ")
  sb.write_string("[--seed S] [--symbol-len N]\n")
  // LT50（2026-11-29 审计，§33.5 第 6 条）：命令位上 `--help` / `-h` 与
  // `help` 等价。修复前 `ltcode --help` 报 unknown command 并以 2 退出 ——
  // 把用户最该免费拿到的东西算成错误，`set -e` 下 `ltcode --help | less`
  // 会直接中断。
  sb.write_string("  ltcode help     print this text (same as --help / -h)\n")
  sb.write_string("\n")
  // 可解性验算的边界必须出现在 help 里（LT1，2026-11-12 followup）：
  // `encode` 末尾会试解一次，但只在 `--count <= 4096` 时做。不写明的话
  // 「encode 没打印提示」会被读成「这份容器一定能解码」—— 那正是
  // best-effort 与 guarantee 的区别，也是最容易误会的一句。
  sb.write_string(
    "  note: encode checks solvability up to --count 4096 (best effort, not a guarantee)\n",
  )
  sb.write_string("\n")
  sb.write_string("  exit 0 = ok, 1 = decode incomplete, 2 = usage, ")
  sb.write_string("3 = bad input\n")
  sb.write_string(
    "  note: help / -h in the command position print this and exit 0\n",
  )
  sb.to_string()
}

///|
/// 退出码常量（集中定义，避免散落的魔数）。
fn exit_ok() -> Unit {
  @sys.exit(0)
}

///|
fn exit_incomplete() -> Unit {
  @sys.exit(1)
}

///|
fn exit_usage() -> Unit {
  @sys.exit(2)
}

///|
fn exit_bad_input() -> Unit {
  @sys.exit(3)
}

///|
/// 简单参数表：`--k v` 或 `--k=v`。
///
/// 位置参数（不以 `--` 开头）**不接受**：本 CLI 的每个子命令都要求显式
/// 命名参数，这样 `ltcode encode foo` 会被当作错误而不是「碰巧被忽略的
/// 多余参数」。
///
/// **但"不接受"必须真的被检查**（LT-F，2026-11-10 审计）。修复前这里只
/// 把位置参数**跳过**、对未知 `--key` 从不检查，于是：
///
/// ```
/// ltcode decode --input x.ltc --out y.bin --seedx 999999   → exit 0
/// ltcode decode --input x.ltc --out y.bin some-junk        → exit 0
/// ```
///
/// 前者最危险：用户以为指定了种子核对（`--seedx` 是 `--seed` 的笔误），
/// 而那个核对根本没跑 —— 命令行的"成功"掩盖了一个手动核对项的静默失效。
/// 后者与上面那句注释直接矛盾：承诺的行为从来没被实现。
///
/// 因此 `Args` 现在记录两样东西：
/// - `positional`：全部位置参数（原位 token，供报错回显）
/// - `order`：**按 argv 出现顺序**记录的键名（报错时按这个顺序找第一个
///   未知键，而不是按 `Map` 的哈希序 —— 否则报哪个会随机变，脚本按文本
///   匹配就会失效）
pub struct Args {
  map : Map[String, String]
  positional : Array[String]
  order : Array[String]
}

///|
pub fn parse_args(argv : Array[String]) -> Args {
  let map : Map[String, String] = Map([])
  let positional : Array[String] = []
  let order : Array[String] = []
  // argv[0] 是可执行文件路径，argv[1] 是子命令 —— 两者都不是"参数"。
  // 修复前从 1 开始扫，`decode` 自己会被当成位置参数；现在从 2 开始。
  let mut i = 2
  while i < argv.length() {
    let a = argv[i]
    if a.has_prefix("--") {
      let body = a.clamped_view(start=2, end=a.length()).to_owned()
      match body.find("=") {
        Some(eq) => {
          let key : String = body.clamped_view(start=0, end=eq).to_owned()
          let value : String = body
            .clamped_view(start=eq + 1, end=body.length())
            .to_owned()
          map[key] = value
          order.push(key)
        }
        None => {
          // LT31（2026-11-21 审计）：下一 token 以 `--` 开头时**不当值消费**。
          // 修复前无条件消费，于是 `--out --count 5` 把 `--count` 变成文件名、
          // 把 `5` 变成位置参数 —— 用户看到的位置参数错误指错了对象，而
          // `--out` 的值成了 `--count`（写文件失败报 "cannot write
          // '--count'"，退出码 3，像是输入坏了）。缺值就记缺值，下一个 key
          // 照常解析。
          map[body] = if i + 1 < argv.length() && !argv[i + 1].has_prefix("--") {
            let v = argv[i + 1]
            i = i + 1
            v
          } else {
            ""
          }
          order.push(body)
        }
      }
    } else {
      // 位置参数：不再静默跳过，记下来交给 unknown_arg_error 报错
      positional.push(a)
    }
    i = i + 1
  }
  { map, positional, order, }
}

///|
/// 每个子命令**接受**的键。
///
/// 集中定义而不是散在子命令里，是因为这张表就是"命令行契约"的一份声明：
/// 看一眼就该知道某个参数属于哪个命令。`decode` 的 `--symbols` / `--seed`
/// 是**可选核对项**（文件自描述），因此它们出现在 decode 里。
pub fn accepted_keys(cmd : String) -> Array[String] {
  match cmd {
    "encode" => ["input", "symbols", "seed", "count", "out"]
    "decode" => ["input", "out", "symbols", "seed"]
    "simulate" => ["symbols", "overhead", "trials", "seed", "symbol-len"]
    "curve" => ["symbols", "overheads", "trials", "seed", "symbol-len"]
    "distcmp" => ["symbols", "overhead", "trials", "seed", "symbol-len"]
    // help 不接受任何参数
    _ => []
  }
}

///|
/// 把 `Args` 里**不属于**该子命令的东西挑出来，返回可直接当用法错误
/// 打印的文本；干净时返回空串（与 `encode_note` / 各 guard 同形状）。
///
/// 报错带上**原始 token**：
/// - 未知键 → `--seedx`（带 `--` 前缀，用户能直接对上自己写的）
/// - 位置参数 → `some-junk`（原样）
///
/// 多个问题时按 argv 顺序报**第一个**：一次只说一件事，用户改完再看下一件。
/// 全列出来会让本就写错的命令行更难读。
pub fn unknown_arg_error(args : Args, cmd : String) -> String {
  let allowed = accepted_keys(cmd)
  let mut i = 0
  while i < args.order.length() {
    let key = args.order[i]
    if !allowed.contains(key) {
      return "unknown option '--\{key}' for \{cmd}; run 'ltcode help' for the accepted options"
    }
    i = i + 1
  }
  if args.positional.length() > 0 {
    let tok = args.positional[0]
    return "unexpected positional argument '\{tok}'; every argument to \{cmd} must be a named --option"
  }
  ""
}

///|
/// 重复 `--key` 的裁决（LT46，2026-11-27 审计）。
///
/// ## 现象（修复前）
///
/// `parse_args` 对同一个键第二次出现时执行 `map[key] = value`，**无条件
/// 覆盖**，`order` 里则记下两次。于是这两条命令都 exit 0：
///
/// ```text
/// $ ltcode decode --input good.ltc --out a.bin --out b.bin
/// decoded OK: ... (checksum verified)
/// out: b.bin            ← a.bin 一个字节都没出现
///
/// $ ltcode encode --input in.bin --symbols 10 --symbols 10 --out o.ltc
/// encoded ...           ← 值相同，所以连"冲突"都察觉不到
/// ```
///
/// `--symbols` 的重复之所以曾经被抓住，是因为它**恰好**可被容器的 K 交叉
/// 核对（`does not match container K=100`）。`--out` / `--input` /
/// `--overheads` 没有任何可核对的参照物，所以必须在这一层拒绝。这与
/// LT-F（未知 `--flag` 静默接受）、LT38（`--out ""` 回退默认名）是同族：
/// **命令行上写了什么，要么全部生效，要么明确报错**。
///
/// ## 为什么不按值去重
///
/// 按值去重会放行 `--out a.bin --out a.bin`。那只是把同一个歧义藏得更深：
/// 用户仍然写了两次，而我们仍然只执行了一次 —— 他无法从退出码判断哪次
/// 生效。判据是**出现次数**，不是值的集合。
///
/// 首个重复键按 argv 顺序报（与 `unknown_arg_error` 同口径：一次只说一件事）。
pub fn duplicate_arg_error(args : Args) -> String {
  let counts : Map[String, Int32] = Map([])
  let mut i = 0
  while i < args.order.length() {
    let key = args.order[i]
    let n = match counts.get(key) {
      None => 1
      Some(v) => v + 1
    }
    if n == 2 {
      return "--\{key} was given 2 times on the command line; specify it once (only the last value would take effect, so the others would be silently ignored)"
    }
    counts[key] = n
    i = i + 1
  }
  ""
}

///|
/// 字符串参数：**空值等于没给**（LT31，2026-11-21 审计）。
///
/// `--out` 写在末尾、或后面紧跟另一个 `--flag` 时，值只能是空串，而空串
/// 路径永远不合法。修复前 `Some("")` 会让调用方拿空路径去读/写文件并报
/// 「cannot read ''」（退出码 3，像输入坏了）；现在它与「没给」同一个结论，
/// 走各自的 `needs --X`（退出码 2）。显式 `--out=` 同理。
pub fn Args::str(self : Args, key : String) -> String? {
  match self.map.get(key) {
    None => None
    Some(v) => if v.is_empty() { None } else { Some(v) }
  }
}

///|
/// 这个键**是否在命令行上出现过**（不区分值是空还是非空）。
///
/// 与 `str` 配合起来给出字符串参数的三态，和数值参数的
/// `Absent / Present / Invalid` 对齐（LT38，2026-11-26 审计）：
///
/// - `str_present(k) == false`            → 没给（用默认值）
/// - `str_present(k) && str(k).is_none()` → 给了，但值是空串
/// - `str(k) != None`                     → 给了真值
///
/// 中间那一档在修复前**无法表达**：`str` 把「没给」和「给了空串」折叠成
/// 同一个 `None`，于是 `--out ""` 静默回退默认文件名，覆盖掉了用户既有的
/// 文件。`parse_args` 其实一直记着这个键（`map.contains` 为 true），
/// 只是没有出口把这个事实暴露出来。
pub fn Args::str_present(self : Args, key : String) -> Bool {
  self.map.contains(key)
}

///|
/// 「会写文件的出口参数」的裁决：把**显式空值**判成用法错误。
///
/// 为什么只卡出口参数（LT38 的口径）：`--input ""` 走 `needs --input` 是
/// 对的（读一个空路径本来就没意义，且不写任何东西）；而 `--out ""` 的
/// 后果是**回退默认路径并覆盖同名文件** —— 那是用户数据丢失，不是
/// "参数没写全"。所以这一档只在写文件的参数上收紧。
///
/// 返回 `Some(文本)` 表示该报用法错误（调用方 `arg_error` + `exit_usage`）。
pub fn out_path_error(args : Args, key : String) -> String? {
  if args.str_present(key) && args.str(key).is_none() {
    Some("--\{key} needs a non-empty path, got ''")
  } else {
    None
  }
}

///|
/// 出口参数解析成**最终要写的路径**。
///
/// - 没给 → `Some(默认值)`（LT31 的既有契约，`--out` 缺项仍走默认名）
/// - 给了空串 → `None`（调用方必须报用法错误，**不许**落到默认名）
/// - 给了真值 → `Some(真值)`
///
/// `None` 与「默认值是 `None`」不会撞车：默认值参数是 `String` 而非
/// `String?`，缺项时一定给出一个具体路径。
pub fn resolve_out_path(
  args : Args,
  key : String,
  default_path : String,
) -> String? {
  match args.str(key) {
    Some(v) => Some(v)
    None => if args.str_present(key) { None } else { Some(default_path) }
  }
}

///|
/// 数值参数的**三态**取值。
///
/// LT-1 的根因就是这里只有两态：`None` 同时表示"没给这个参数"和"给了，
/// 但给的是一坨垃圾"。调用方没法区分，于是只能 `unwrap_or(默认值)` ——
/// `--trials abc` 静默跑 100 次试验，命令行看着"成功"了。
///
/// 现在把三种情况分开：
/// - `Absent`   → 调用方用默认值（合法）
/// - `Present`  → 拿到真值
/// - `Invalid`  → 用法错误（exit 2），并带上**原始 token**，
///                这样报错能说出用户到底写了什么（`got 'abc'`），
///                而不是一句"参数不对"让人回去猜。
pub(all) enum ArgNum[T] {
  Absent
  Present(T)
  Invalid(String)
}

///|
/// 从 `start` 起的子串（参数值的"去掉前缀"用）。
fn tail_from(s : String, start : Int32) -> String {
  s.exact_view(start~, end=s.length()).to_owned()
}

///|
/// 无符号十进制扫描：只认 `0`-`9`，溢出返回 `None`。
///
/// **手写而不用 `@strconv`**：`@strconv.parse_int` / `parse_int64` 的 base
/// 推断与"前缀可选"行为正是 LT-1 的来源 —— `parse_int64("abc", base=16)`
/// 合法返回 2748，`parse_int("0x10")` 合法返回 16。参数层需要的恰恰相反：
/// 一个 token 属于哪种进制**只能由 token 自己显式声明**（`0x` 前缀），
/// 不能被解析器猜。这里把猜测权收回，只有 base 由调用方写死。
fn scan_uint_digits(s : String, base : UInt64) -> UInt64? {
  if s.length() == 0 {
    return None
  }
  let max : UInt64 = 18446744073709551615UL
  let mut acc = 0UL
  for ch in s {
    let code = ch.to_int()
    let digit = if code >= 48 && code <= 57 {
      code - 48
    } else if code >= 97 && code <= 102 {
      // 'a'..'f'
      code - 87
    } else if code >= 65 && code <= 70 {
      // 'A'..'F'
      code - 55
    } else {
      -1
    }
    if digit < 0 {
      return None
    }
    let d = digit.to_uint64()
    if d >= base {
      return None
    }
    // 溢出检查写在乘法之前：acc * base + d 一旦越界就不再是"这个数"了
    if acc > (max - d) / base {
      return None
    }
    acc = acc * base + d
  }
  Some(acc)
}

///|
/// 严格十进制 `Int32`：可有一个前导 `-`，其余必须是十进制数字，
/// 且结果必须落在 `Int32` 范围内（`2147483648` 报错，不静默回绕成负数）。
fn scan_int32(s : String) -> Int32? {
  if s.length() == 0 {
    return None
  }
  let negative = s.has_prefix("-")
  let body = if negative { tail_from(s, 1) } else { s }
  // "+100" 不是本项目接受的写法：符号只用于表示负数
  if body.length() == 0 || body.has_prefix("+") || body.has_prefix("-") {
    return None
  }
  let magnitude = match scan_uint_digits(body, 10UL) {
    None => return None
    Some(v) => v
  }
  if negative {
    if magnitude > 2147483648UL {
      return None
    }
    // 边界单独写：`2147483648` 没有对应的正 Int32，但 `-2147483648` 合法
    if magnitude == 2147483648UL {
      return Some(-2147483648)
    }
    return Some(0 - magnitude.to_int())
  }
  if magnitude > 2147483647UL {
    return None
  }
  Some(magnitude.to_int())
}

///|
/// `--seed` 的取值规则：十进制，或**显式 `0x` / `0X` 前缀**的十六进制。
///
/// 裸字母串（`abc`）不是"一个可以猜出进制的数"，它是错 —— 这正是 LT-1。
/// 负号也不接受：种子是无符号的，`-1` 归零等于偷偷换了种子。
pub fn parse_seed_token(raw : String) -> UInt64? {
  if raw.length() == 0 {
    return None
  }
  if raw.has_prefix("0x") || raw.has_prefix("0X") {
    // "0x" 后面必须真有一串十六进制数字
    if raw.length() == 2 {
      return None
    }
    return scan_uint_digits(tail_from(raw, 2), 16UL)
  }
  scan_uint_digits(raw, 10UL)
}

///|
pub fn Args::int(self : Args, key : String) -> ArgNum[Int32] {
  match self.map.get(key) {
    None => Absent
    Some(raw) =>
      match scan_int32(raw) {
        Some(v) => Present(v)
        None => Invalid(raw)
      }
  }
}

///|
pub fn Args::uint64(self : Args, key : String) -> ArgNum[UInt64] {
  match self.map.get(key) {
    None => Absent
    Some(raw) =>
      match parse_seed_token(raw) {
        Some(v) => Present(v)
        None => Invalid(raw)
      }
  }
}

///|
/// 浮点参数：`@strconv.parse_double` 负责词法（它不会吃掉尾部垃圾，
/// `"1.5x"` 报错），但**必须自己挡掉非有限值**：`nan` / `inf` 在词法上
/// 合法，在语义上是垃圾 —— `--overhead nan` 会让 `overhead <= 0.0` 这个
/// 检查判 false 从而放行，然后一路算出 NaN 的 received。
/// 参数层不接受"能解析但不是数"的东西。
pub fn parse_finite_double(raw : String) -> Double? {
  let v = Some(@strconv.parse_double(raw)) catch { _ => None }
  match v {
    None => None
    Some(d) =>
      // `nan` / `inf` 在词法上合法、在语义上是垃圾：`--overhead nan` 会让
      // `overhead <= 0.0` 判 false 从而放行，然后算出 NaN 的 received。
      if d.is_nan() || d.is_inf() {
        None
      } else {
        Some(d)
      }
  }
}

///|
pub fn Args::double(self : Args, key : String) -> ArgNum[Double] {
  match self.map.get(key) {
    None => Absent
    Some(raw) =>
      match parse_finite_double(raw) {
        Some(v) => Present(v)
        None => Invalid(raw)
      }
  }
}

///|
/// 数值参数的用法错误文本（一处定义，五个子命令共用）。
///
/// 措辞带**原始 token**：`--symbols needs an integer, got 'abc'`。
/// 只说"需要一个整数"会让用户回头怀疑自己是不是没写这个参数 ——
/// 而那句话正是 LT-1 里 `--symbols abc` 报出的误导性报文。
pub fn num_error(key : String, kind : String, raw : String) -> String {
  "\{key} needs \{kind}, got '\{raw}'"
}

///|
/// 报错到 stdout，措辞统一（`ltcode: ...`）。
fn arg_error(msg : String) -> Unit {
  println("ltcode: \{msg}")
}

///|
/// 命令位（`argv[1]`）接受、但**不是子命令**的那几个字面量（LT50，
/// 2026-11-29 审计 §33.5 第 6 条）。
///
/// 单独开一张表而不是散进 `match`，理由与 `accepted_keys` 完全一样：
/// `usage()` 的防漂移测试要能对着它做反向检查 —— help 文本里出现的每个
/// `--xxx` 必须要么是某个子命令接受的键，要么在这张表里。
///
/// 表里带 `--` 前缀，是因为报错/文本要原样回显用户写下的东西；比较时走
/// `normalize_command`，那里只认这三种拼法，不做前缀模糊匹配
/// （`--helpx` 仍然是未知命令）。
pub fn command_aliases() -> Array[String] {
  ["--help", "-h"]
}

///|
/// 把命令位的 token 归一成子命令名。`--help` / `-h` / `help` → `help`，
/// 其余原样返回。
///
/// 单独提出来的理由：退出码本身在包内测不了（`@sys.exit`），但"该走哪个
/// 分支"可以测 —— 与 `cli_test.mbt` 里 exit-code 语义那组用例同一套路。
pub fn normalize_command(cmd : String) -> String {
  match cmd {
    "--help" | "-h" | "help" => "help"
    _ => cmd
  }
}

///|
/// `@env.args()` 前面有几个元素不属于本程序。
///
/// `@env.args()` 是**整个进程**的命令行。js 后端把解释器也算进去：`node` 是
/// `argv[0]`、编译产物的路径是 `argv[1]`，而这里把 `argv[1]` 当子命令，于是 js 上
/// `ltcode curve ...` 的子命令被读成那个 `.js` 路径 —— 实测（`moonc v1.0.0-rc1`）
/// 同一个 `help` 在 wasm/wasm-gc 上 2 个元素、在 js 上 3 个。0.1.20261117 上一样，
/// 所以这是 js 构建的性质，不是 1.0 引入的。
///
/// 把「程序自身」重新放回 index 0 再交下去，`parse_args` 收到的形状与 wasm 相同，
/// 只是 js 上丢掉了 `node`。
///
/// 两条 `#cfg` 声明：`#cfg` 只能挂在声明上，挂在语句上不通过解析。
#cfg(not(target="js"))
let argv_prefix : Int32 = 1

///|
#cfg(target="js")
let argv_prefix : Int32 = 2

///|
fn main {
  let all = @env.args()
  let argv : Array[String] = Array::new(capacity=all.length())
  // index 0 放「程序自身」：wasm/wasm-gc 取 `all[0]`，js 取 `all[1]`（`all[0]` 是 node）。
  for i = argv_prefix - 1; i < all.length(); i = i + 1 {
    argv.push(all[i])
  }
  if argv.length() < 2 {
    println(usage())
    exit_usage()
    return
  }
  let raw_cmd = argv[1]
  // LT50：命令位上的 `--help` / `-h` 与 `help` 等价，exit 0。
  //
  // 修复前：`ltcode --help` 落到下面的 `_ =>` 分支，打印
  // `ltcode: unknown command '--help'` 并以 **2** 退出。那不是用法错误，
  // 是把"用户问了最该免费得到的东西"算成了错误 —— 任何把 `--help` 当通用
  // 拼法的脚本（`set -e` + `ltcode --help | less`）都会在此中断。
  //
  // 契约里**不变**的部分：2 仍然等于用法错误（未知子命令、未知选项、缺项）。
  // 变的只有一条：命令位写 `help` / `--help` / `-h` 三者等价，用法文本走
  // stdout，退出码 0。
  //
  // 刻意**不做**的：子命令内部的 `--help`（`ltcode encode --help`）仍是未知
  // 选项 + exit 2。本 CLI 没有逐子命令的帮助文本，给一个"看起来成功"的通用
  // 帮助比报错更误导；那条报错文案本身已经写着去哪看（`run 'ltcode help'`）。
  let cmd = normalize_command(raw_cmd)
  let args = parse_args(argv)
  // LT46（2026-11-27 审计）：重复 `--key` 在这里一次性拒绝。
  //
  // 放在子命令分发**之前**而不是各子命令内部，有两个理由：
  // 1. 每个子命令都要过这一关，抄五遍就会有一遍漏掉；
  // 2. 它与 `unknown_arg_error` 是同一类「命令行本身有歧义」的缺陷，
  //    应该在同一个层次裁决。
  //
  // 顺序上先报重复、再报未知键：重复的键若恰好也是未知键，用户先要解决的
  // 是"我写了两次"这件事（它决定这一行命令到底想干什么）。`help` 也走
  // 这一关 —— `ltcode help --out a --out b` 里的重复同样是歧义。
  let dup = duplicate_arg_error(args)
  if !dup.is_empty() {
    arg_error(dup)
    exit_usage()
    return
  }
  match cmd {
    "encode" => cmd_encode(args)
    "decode" => cmd_decode(args)
    "simulate" => cmd_simulate(args)
    "curve" => cmd_curve(args)
    "distcmp" => cmd_distcmp(args)
    "help" => {
      // help 也走同一道检查：`ltcode help --verbose` 里的 --verbose 没有
      // 去处，静默忽略等于让「我明明加了参数」变成一个谜。
      let msg = unknown_arg_error(args, "help")
      if !msg.is_empty() {
        arg_error(msg)
        exit_usage()
        return
      }
      println(usage())
      exit_ok()
    }
    _ => {
      // 回显**用户实际写的那个 token**（`raw_cmd`），不是归一后的名字 ——
      // 归一表里没有的 token 本来就不会被改写，但这个位置不能靠"它不会被
      // 改写"来兜底：一旦将来往 `normalize_command` 里加别名，用 `cmd`
      // 回显就会指着一个用户没写过的词报错。
      arg_error("unknown command '\{raw_cmd}'")
      println(usage())
      exit_usage()
    }
  }
}
