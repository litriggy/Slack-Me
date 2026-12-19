// review-guard.ts parseCommand / reviewBashProblem: what the /code-review stage of a PR review may run through Bash.
// The PR is untrusted input, so only read-only git commands inside the PR checkout get through, and a pipe may only
// feed stdin-only text filters. Ported over UTF-16 code units, exactly as the TS loop indexes the string.
import SlackMeKit

public enum ReviewBash {
  /// How a command is joined to the previous one ("start" for the first).
  public enum Join: String, Sendable, Equatable {
    case start
    case pipe = "|"
    case or = "||"
    case and = "&&"
    case semicolon = ";"
  }

  public struct Segment: Sendable, Equatable {
    public var argv: [String]
    public var after: Join
    public init(argv: [String], after: Join) {
      self.argv = argv
      self.after = after
    }
  }

  /// parseCommand's result: the commands, or the reason this parser does not model the line exactly.
  public enum Parsed: Sendable, Equatable {
    case segments([Segment])
    case problem(String)
  }

  /// git subcommands the /code-review stage may run: read-only inspection of the PR checkout.
  static let gitRead = [
    "diff", "log", "show", "blame", "merge-base", "rev-parse", "status", "ls-files", "cat-file", "rev-list",
    "grep", "hash-object", "name-rev", "describe", "shortlog", "ls-tree", "for-each-ref", "symbolic-ref", "branch",
  ]
  /// `git branch` only in its listing forms.
  static let branchRead = JSRegex(
    #"^(--show-current|-a|-r|-l|--list|-v|-vv|--all|--remotes|--contains|--merged|--no-merged|--points-at|--format=.*|--sort=.*|--no-color|--color=never)$"#)
  private static let braceInner = JSRegex("^[A-Za-z0-9_-]*$")
  private static let devNull = JSRegex(#"(^|\s)2>\s?\/dev\/null(?=\s|$|[|;&])"#, "g")
  private static let noIndex = JSRegex("^--no-i")
  private static let badOption = JSRegex("^--(output|ext-diff|textconv|exec|upload-pack|open-files-in-pager|config|git-dir|work-tree|contents)")
  private static let dashO = JSRegex("^-O")
  private static let outsideStart = JSRegex("^[/~]")

  private static let squote: UInt16 = 0x27, dquote: UInt16 = 0x22, backslash: UInt16 = 0x5C, dollar: UInt16 = 0x24
  private static let backtick: UInt16 = 0x60, space: UInt16 = 0x20, tab: UInt16 = 0x09, bar: UInt16 = 0x7C, amp: UInt16 = 0x26
  private static let semi: UInt16 = 0x3B, lbrace: UInt16 = 0x7B, rbrace: UInt16 = 0x7D
  /// "`$<>()\\~\n\r}" — shell syntax this parser refuses.
  private static let special = Array("`$<>()\\~\n\r}".utf16)

  /// Split a command line into commands and words the way sh would for plain words, quotes, pipes and `&& || ;`.
  /// Anything it does not model exactly — expansions ($, `, ~, braces), redirections, subshells, background jobs,
  /// unquoted backslashes — is refused, so what is checked is what runs.
  public static func parseCommand(_ cmd: String) -> Parsed {
    let s = Array(cmd.utf16)
    var segs: [Segment] = []
    var argv: [String] = []
    var cur: [UInt16] = []
    var has = false
    var after = Join.start
    func word() {
      if has { argv.append(jsString(utf16: cur)) }
      cur = []
      has = false
    }
    func end(_ sep: Join) -> String? {
      word()
      if argv.isEmpty { return "빈 명령이 있습니다." }
      segs.append(Segment(argv: argv, after: after))
      argv = []
      after = sep
      return nil
    }
    func indexOf(_ c: UInt16, from: Int) -> Int? {
      var k = from
      while k < s.count {
        if s[k] == c { return k }
        k += 1
      }
      return nil
    }
    var i = 0
    while i < s.count {
      let ch = s[i]
      if ch == squote {
        guard let j = indexOf(squote, from: i + 1) else { return .problem("따옴표가 맞지 않습니다.") }
        cur += s[(i + 1)..<j]
        has = true
        i = j + 1
        continue
      }
      if ch == dquote {
        var j = i + 1
        var w: [UInt16] = []
        while j < s.count && s[j] != dquote {
          let c = s[j]
          if c == dollar || c == backtick { return .problem("$ 와 ` 는 쓸 수 없습니다.") }
          if c == backslash && j + 1 < s.count && (s[j + 1] == dquote || s[j + 1] == backslash) {
            j += 1
            w.append(s[j])
            j += 1
            continue
          }
          w.append(c)
          j += 1
        }
        if j >= s.count { return .problem("따옴표가 맞지 않습니다.") }
        cur += w
        has = true
        i = j + 1
        continue
      }
      if ch == space || ch == tab {
        word()
        i += 1
        continue
      }
      if ch == bar {
        let two = i + 1 < s.count && s[i + 1] == bar
        if let e = end(two ? .or : .pipe) { return .problem(e) }
        i += two ? 2 : 1
        continue
      }
      if ch == amp {
        if !(i + 1 < s.count && s[i + 1] == amp) { return .problem("& (백그라운드 실행)는 쓸 수 없습니다.") }
        if let e = end(.and) { return .problem(e) }
        i += 2
        continue
      }
      if ch == semi {
        if let e = end(.semicolon) { return .problem(e) }
        i += 1
        continue
      }
      if ch == lbrace {
        // Only reflog/upstream forms like HEAD@{1}, @{u}: bash brace expansion needs a comma or "..".
        let j = indexOf(rbrace, from: i + 1)
        let inner = j.map { jsString(utf16: s[(i + 1)..<$0]) } ?? ""
        guard let j, braceInner.test(inner) else { return .problem("중괄호 확장은 쓸 수 없습니다.") }
        cur += s[i...j]
        has = true
        i = j + 1
        continue
      }
      if special.contains(ch) { return .problem("셸 문법 \(JSONWriter.quote(jsString(utf16: [ch]))) 은(는) 쓸 수 없습니다.") }
      cur.append(ch)
      has = true
      i += 1
    }
    if let e = end(.start) { return .problem(e) }
    return .segments(segs)
  }

  /// A path that can point outside the checkout (absolute, home, or climbing up).
  private static func outsidePath(_ x: String) -> Bool { outsideStart.test(x) || jsIncludes(x, "../") || jsStrictEquals(x, "..") }

  static func gitProblem(_ a: [String]) -> String? {
    if !jsStrictEquals(a[0], "git") { return "git 읽기 명령만 허용됩니다 (받은 명령: \(a[0]))." }
    guard a.count > 1, !a[1].isEmpty, gitRead.contains(where: { jsStrictEquals($0, a[1]) }) else {
      return "허용되지 않은 git 명령입니다: git \(a.count > 1 ? a[1] : "") (diff/log/show/blame/grep 등 읽기 명령만)."
    }
    for arg in a.dropFirst(2) {
      if noIndex.test(arg) { return "--no-index 는 저장소 밖 파일을 읽을 수 있어 막혀 있습니다." }
      if badOption.test(arg) || dashO.test(arg) { return "허용되지 않은 옵션입니다: \(arg)" }
      // Values glued with "=" count too: --anything=/abs/path.
      let eq = jsIndexOf(arg, "=")
      let val = eq >= 0 ? jsSlice(arg, eq + 1) : ""
      if outsidePath(arg) || (!val.isEmpty && outsidePath(val)) { return "체크아웃 밖 경로는 읽을 수 없습니다: \(arg)" }
    }
    if jsStrictEquals(a[1], "branch") && !a.dropFirst(2).allSatisfy({ branchRead.test($0) }) {
      return "git branch 는 목록 보기만 허용됩니다."
    }
    return nil
  }

  private static let headTail = JSRegex(#"^(-n|-c|-?\d+|-n\d+|-c\d+|\+\d+)$"#)
  private static let wcOpts = JSRegex("^-[lcwm]+$")
  private static let sortOpts = JSRegex("^-[unrfbV]+$")
  private static let uniqOpts = JSRegex("^-[cud]+$")
  private static let cutOpts = JSRegex(#"^(-[dfc].*|\d[\d,-]*)$"#)
  private static let sedRange = JSRegex(#"^\d+(,\d+)?p$"#)
  private static let grepFlags = JSRegex("^-[nivEFcowxhHsq]+$")
  private static let grepColor = JSRegex("^--color=never$")
  private static let grepNumOpt = JSRegex("^-[mABC]$")
  private static let grepNumGlued = JSRegex(#"^-[mABC]\d+$"#)
  private static let digits = JSRegex(#"^\d+$"#)

  /// Text filters allowed after a pipe: they read stdin only (no file arguments, no write options).
  static func filterProblem(_ a: [String]) -> String? {
    let cmd = a[0]
    let rest = Array(a.dropFirst())
    func only(_ re: JSRegex) -> String? {
      rest.allSatisfy { re.test($0) } ? nil : "\(cmd) 옵션이 허용 범위 밖입니다: \(rest.joined(separator: " "))"
    }
    // JS `switch` compares with ===: match the name byte for byte, then switch on our own literal.
    let filters = ["head", "tail", "wc", "sort", "uniq", "cut", "tr", "sed", "grep"]
    switch filters.first(where: { jsStrictEquals($0, cmd) }) {
    case "head", "tail": return only(headTail)
    case "wc": return only(wcOpts)
    case "sort": return only(sortOpts)
    case "uniq": return only(uniqOpts)
    case "cut": return only(cutOpts)
    case "tr": return rest.count <= 3 ? nil : "tr 인자가 너무 많습니다."
    case "sed":
      return rest.count == 2 && jsStrictEquals(rest[0], "-n") && sedRange.test(rest[1]) ? nil : "sed 는 `sed -n N,Mp` 형태만 허용됩니다."
    case "grep":
      // stdin only: with -e the patterns are given, so no positional at all; without -e exactly one (the pattern).
      var positional = 0
      var eCount = 0
      var i = 0
      while i < rest.count {
        let x = rest[i]
        defer { i += 1 }
        if grepFlags.test(x) || grepColor.test(x) { continue }
        if grepNumOpt.test(x) {
          i += 1
          if !digits.test(i < rest.count ? rest[i] : "") { return "grep 숫자 옵션 값이 이상합니다." }
          continue
        }
        if grepNumGlued.test(x) { continue }
        if jsStrictEquals(x, "-e") {
          if i + 1 >= rest.count { return "grep -e 뒤에 패턴이 없습니다." }
          i += 1
          eCount += 1
          continue
        }
        if jsStartsWith(x, "-") { return "grep 옵션 \(x) 은(는) 허용되지 않습니다." }
        positional += 1
      }
      let ok = eCount > 0 ? positional == 0 : positional == 1
      return ok ? nil : "grep 은 표준입력에서만 (파일 인자 없이) 쓸 수 있습니다."
    default:
      return "파이프 뒤에는 head/tail/sed -n/grep/wc/sort/uniq/cut/tr 만 쓸 수 있습니다 (받은 명령: \(cmd))."
    }
  }

  /// reviewBashProblem: why a Bash command must not run in the /code-review stage, or nil to allow it. Every command
  /// is a read-only git subcommand without options that read arbitrary files (`--no-index`), write files (`--output`)
  /// or run programs (`-c`, `--ext-diff`, `-O`, `--exec`); a pipe may only feed stdin-only text filters.
  public static func problem(_ cmd: String) -> String? {
    // Silencing stderr is the one redirection models use all the time; it reads and writes nothing.
    switch parseCommand(devNull.replace(jsTrim(cmd), with: "$1")) {
    case let .problem(p): return p
    case let .segments(segs):
      for s in segs {
        if let why = s.after == .pipe ? filterProblem(s.argv) : gitProblem(s.argv) { return why }
      }
      return nil
    }
  }

  /// hooks/review-bash-guard.ts on a parsed event: only Bash, only what `problem` allows.
  public static func decide(event ev: JSONValue) throws -> GuardDecision {
    let tool = try JSProp.read(ev, "tool_name")
    if !JSProp.isString(tool, "Bash") { return .block("\(jsToString(tool)) 은(는) 이 가드의 대상이 아닙니다.") }
    let command = jsToString(JSProp.coalesce(JSProp.get(JSProp.get(ev, "tool_input"), "command"), ""))
    if let why = problem(command) { return .block(why) }
    return .allow
  }
}
