// ============================================================================
// 审计回归（2026-11-29，§33.5 第 6 条）：`--help` 必须 exit 0
//
// 现象（修复前）：
//
//   $ ltcode --help
//   ltcode: unknown command '--help'
//   $ echo $?
//   2
//
// `--help` 是几乎所有 CLI 的通用拼法，被算成「用法错误」之后：
//
//   $ set -e; ltcode --help | less          # 直接中断，拿不到帮助
//   $ ltcode --help > /dev/null && echo ok  # 永远打印不了 ok
//
// 退出码本身在包内**测不了**（`@sys.exit` 会结束进程，包内测试与进程退出是
// 两个世界）—— 这是 `cli_test.mbt` 开头那条注释早就写下的限制。因此这里测
// 决定退出码的那个**判断**：`normalize_command` 把 `--help` / `-h` 归一成
// `help`，而 `help` 分支是唯一调用 `exit_ok()` 的命令位分支。
//
// 契约里刻意没变的两条，各有对应用例钉住：
// 1. 未知命令仍是 exit 2（`--helpx` 不会被前缀模糊匹配成 `--help`）；
// 2. 子命令内部的 `--help` 仍是未知选项 + exit 2（`ltcode encode --help`）——
//    本 CLI 没有逐子命令的帮助文本，给一个"看起来成功"的通用帮助更误导。
// ============================================================================

///|
test "cli: --help / -h normalize to the help command" {
  inspect(normalize_command("help"), content="help")
  inspect(normalize_command("--help"), content="help")
  inspect(normalize_command("-h"), content="help")
}

///|
test "cli: normalization does not fuzzy-match other tokens" {
  // 归一表只认这三种拼法。以下都必须原样返回，否则它们会悄悄变成 exit 0。
  for token in ["--helpx", "-help", "--h", "h", "-hh", "--HELP", "helpx"] {
    assert_true(normalize_command(token) == token)
  }
  // 真子命令当然不能被改写。
  for token in ["encode", "decode", "simulate", "curve", "distcmp"] {
    assert_true(normalize_command(token) == token)
  }
}

///|
test "cli: the alias list is what the usage text promises" {
  // help 文本必须提到**每一个**别名（否则用户不会知道能用），而别名表是那份
  // 文本的事实源 —— 两处一致才让 `usage_coverage_wbtest` 的反向检查说得通。
  //
  // 第一版只断言了 `--help`：`-h` 在文本里有没有出现无人管，于是把 `-h` 从
  // usage 里删掉，两条测试都还是绿的，而 README 里「三者等价」就成了空话。
  let text = usage()
  assert_true(text.contains("--help"))
  assert_true(text.contains("-h"))
  for spelling in command_aliases() {
    assert_true(spelling == "--help" || spelling == "-h")
  }
  inspect(command_aliases().length(), content="2")
}

///|
test "cli: `--help` takes no arguments, and junk after it is still a usage error" {
  // 别名走的是 `help` 那一道 `unknown_arg_error` 检查，所以
  // `ltcode --help --verbose` 不会被静默接受（"我明明加了参数"之谜）。
  let bare = parse_args(["ltcode", "--help"])
  inspect(bare.positional.length(), content="0")
  inspect(bare.order.length(), content="0")
  inspect(unknown_arg_error(bare, normalize_command("--help")), content="")
  let extra = parse_args(["ltcode", "--help", "--verbose"])
  assert_true(!unknown_arg_error(extra, normalize_command("--help")).is_empty())
  let positional = parse_args(["ltcode", "--help", "extra"])
  assert_true(
    !unknown_arg_error(positional, normalize_command("--help")).is_empty(),
  )
}

///|
test "cli: `encode --help` is still an unknown option, not help" {
  // 契约边界：子命令内部的 `--help` 不进别名表。它落在 `--help` 这个键上，
  // encode 不接受，于是 `unknown_arg_error` 报出来（调用方 exit 2）。
  let args = parse_args(["ltcode", "encode", "--help"])
  inspect(args.order.length(), content="1")
  let msg = unknown_arg_error(args, "encode")
  assert_true(msg.contains("--help"))
  assert_true(msg.contains("ltcode help"))
}
