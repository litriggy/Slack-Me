import Foundation
import SlackMeKit

extension Render {
  /// review-tour.ts: one self-contained HTML page per review (steps on the left, the focused code on the right),
  /// viewable only on this Mac. The model and its builder; RenderTourHTML renders it, RenderTourFile writes it.
  ///
  ///   step 0  overview — verdict, the summary, files touched (+ diagrams, changed methods, folders of a big PR)
  ///   1..n    findings, blocking → major → minor, then path (localeCompare) and line
  ///   (none)  zero findings → the changed code and "이슈 없음"
  ///   last    dropped points, collapsed
  public enum Tour {
    public enum RowKind: String, Sendable { case hunk, ctx, add, del }

    /// One code line (or hunk header) of a step. Line numbers are JS numbers.
    public struct Row: Sendable, Equatable {
      public var kind: RowKind
      public var old: Double?
      public var new: Double?
      public var text: String
      public var hit: Bool
      public init(kind: RowKind, old: Double? = nil, new: Double? = nil, text: String, hit: Bool = false) {
        self.kind = kind
        self.old = old
        self.new = new
        self.text = text
        self.hit = hit
      }
      /// As TS's object literal (kind, old?, new?, text, hit?).
      public var json: JSONValue {
        var o: JSObject = ["kind": .string(kind.rawValue)]
        if let old { o["old"] = .number(old) }
        if let new { o["new"] = .number(new) }
        o["text"] = .string(text)
        if hit { o["hit"] = true }
        return .object(o)
      }
    }

    public struct FileStat: Sendable, Equatable {
      public var path: String
      public var add: Double
      public var del: Double
    }

    public struct Diagram: Sendable, Equatable {
      public var step: Int
      public var title: String
      public var severity: Severity
      public var flow: [String]
      /// `where` in TS: "<file>:<line>".
      public var place: String
    }

    public struct MethodItem: Sendable, Equatable {
      public var name: String
      /// The finding step it links to (a marked method).
      public var step: Int?
      public var severity: Severity?
      public var removed: Bool
    }

    public struct MethodFile: Sendable, Equatable {
      public var path: String
      public var add: Double
      public var del: Double
      public var items: [MethodItem]
      public var more: Int
    }

    public struct Dir: Sendable, Equatable {
      public var dir: String
      public var files: Int
      public var add: Double
      public var del: Double
      public var gone: Bool
    }

    public struct Dropped: Sendable, Equatable {
      public var title: String
      public var reason: String
      public var raised: Bool
    }

    public enum StepKind: String, Sendable { case overview, finding, changes, dropped }

    public struct Step: Sendable, Equatable {
      public var kind: StepKind
      public var title: String
      public var severity: Severity?
      public var path: String?
      public var line: Int?
      /// Finding steps: the cited line is not in the diff.
      public var outside: Bool?
      public var text: [String]
      public var rows: [Row]
      public var files: [FileStat]?
      public var dropped: [Dropped]?
      public var flow: [String]?
      public var diagrams: [Diagram]?
      public var methods: [MethodFile]?
      public var methodsMore: Int?
      public var dirs: [Dir]?
      public var tests: Int?
      init(kind: StepKind, title: String, text: [String], rows: [Row]) {
        self.kind = kind
        self.title = title
        self.text = text
        self.rows = rows
      }

      /// The step as TS's JSON.stringify writes it (each kind's key order).
      public var json: JSONValue {
        var o: JSObject = ["kind": .string(kind.rawValue), "title": .string(title)]
        if kind == .finding {
          o["severity"] = severity.map { .string($0.rawValue) } ?? .null
          o["path"] = path.map { .string($0) } ?? .null
          if let line { o["line"] = .number(Double(line)) }
          o["outside"] = .bool(outside ?? false)
        }
        o["text"] = .array(text.map { .string($0) })
        o["rows"] = .array(rows.map(\.json))
        if let files { o["files"] = .array(files.map { ["path": .string($0.path), "add": .number($0.add), "del": .number($0.del)] }) }
        if let dropped { o["dropped"] = .array(dropped.map { ["title": .string($0.title), "reason": .string($0.reason), "raised": .bool($0.raised)] }) }
        if kind == .finding { o["flow"] = .array((flow ?? []).map { .string($0) }) }
        if let diagrams {
          o["diagrams"] = .array(
            diagrams.map {
              ["step": .number(Double($0.step)), "title": .string($0.title), "severity": .string($0.severity.rawValue), "flow": .array($0.flow.map { .string($0) }), "where": .string($0.place)]
            })
        }
        if let methods {
          o["methods"] = .array(
            methods.map { m in
              [
                "path": .string(m.path), "add": .number(m.add), "del": .number(m.del),
                "items": .array(
                  m.items.map { it in
                    var i: JSObject = ["name": .string(it.name)]
                    if let step = it.step { i["step"] = .number(Double(step)) }
                    if let s = it.severity { i["severity"] = .string(s.rawValue) }
                    if it.removed { i["removed"] = true }
                    return .object(i)
                  }),
                "more": .number(Double(m.more)),
              ]
            })
        }
        if let methodsMore { o["methodsMore"] = .number(Double(methodsMore)) }
        if let tests { o["tests"] = .number(Double(tests)) }
        if let dirs {
          o["dirs"] = .array(
            dirs.map { ["dir": .string($0.dir), "files": .number(Double($0.files)), "add": .number($0.add), "del": .number($0.del), "gone": .bool($0.gone)] })
        }
        return .object(o)
      }
    }

    public struct Model: Sendable, Equatable {
      public var repo: String
      public var number: Int
      public var title: String
      public var url: String
      public var head: String
      public var base: String
      public var reviewedAt: Double
      public var verdict: String
      public var steps: [Step]
      public var json: JSONValue {
        [
          "repo": .string(repo), "number": .number(Double(number)), "title": .string(title), "url": .string(url), "head": .string(head),
          "base": .string(base), "reviewedAt": .number(reviewedAt), "verdict": .string(verdict), "steps": .array(steps.map(\.json)),
        ]
      }
    }

    /// `git <args>` in the clone: the output, or a throw on any failure (a non-zero exit included).
    public typealias Git = @Sendable ([String]) async throws -> String

    static func rank(_ s: Severity) -> Int {
      switch s {
      case .blocking: 0
      case .major: 1
      case .minor: 2
      }
    }

    static let maxRows = 160
    static let context = 15.0

    static let hunkHeader = JSRegex(#"^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@(.*)$"#)

    /// A unified diff (one file) → rows.
    public static func parseDiff(_ diff: String) -> [Row] {
      var rows: [Row] = []
      var o = 0.0
      var n = 0.0
      var inHunk = false
      for line in jsSplit(diff, "\n") {
        if let h = hunkHeader.exec(line) {
          o = jsNumber(h[1] ?? "")
          n = jsNumber(h[2] ?? "")
          inHunk = true
          rows.append(Row(kind: .hunk, text: line))
          continue
        }
        if !inHunk || jsStartsWith(line, "\\") { continue }
        if jsStartsWith(line, "+") {
          rows.append(Row(kind: .add, new: n, text: jsSlice(line, 1)))
          n += 1
        } else if jsStartsWith(line, "-") {
          rows.append(Row(kind: .del, old: o, text: jsSlice(line, 1)))
          o += 1
        } else if jsStartsWith(line, " ") {
          rows.append(Row(kind: .ctx, old: o, new: n, text: jsSlice(line, 1)))
          o += 1
          n += 1
        }
      }
      return rows
    }

    /// The hunk that contains new-side line `line`, trimmed to ±20 rows around it; nil when the line is outside.
    public static func hunkAround(_ rows: [Row], _ line: Double) -> [Row]? {
      var start = -1
      for i in rows.indices {
        if rows[i].kind == .hunk { start = i }
        if rows[i].new == line && rows[i].kind != .del {
          let end = rows.indices.first { $0 > i && rows[$0].kind == .hunk } ?? rows.count
          let hunk = slice(rows, Double(start), Double(end)).map { r in
            var r = r
            if r.new == line && r.kind != .del { r.hit = true }
            return r
          }
          let at = hunk.firstIndex { $0.hit } ?? -1
          return slice(hunk, Double(Swift.max(0, at - 20)), Double(at + 21))
        }
      }
      return nil
    }

    static func trimRows(_ rows: [Row], _ max: Int = maxRows) -> [Row] {
      rows.count > max ? Array(rows[0..<max]) + [Row(kind: .hunk, text: "… \(rows.count - max)줄 더 있어요")] : rows
    }

    // Declarations, by line: JS/TS, Rust, Go, Python, Solidity, plus classes / impls. Names only (escaped when rendered).
    static let decl: [JSRegex] = [
      JSRegex(#"^\s*(?:export\s+)?(?:default\s+)?(?:async\s+)?function\s*\*?\s*([A-Za-z_$][\w$]*)"#),
      JSRegex(#"^\s*(?:export\s+)?(?:const|let)\s+([A-Za-z_$][\w$]*)\s*=\s*(?:async\s*)?(?:\([^)]*\)|[A-Za-z_$][\w$]*)\s*(?::[^=]+)?=>"#),
      JSRegex(#"^\s*(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?(?:const\s+)?(?:unsafe\s+)?fn\s+([A-Za-z_]\w*)"#),
      JSRegex(#"^\s*func\s+(?:\([^)]*\)\s*)?([A-Za-z_]\w*)"#),
      JSRegex(#"^\s*(?:async\s+)?def\s+([A-Za-z_]\w*)"#),
      JSRegex(
        #"^\s*(?:(?:public|private|protected|static|readonly|override|abstract|async|get|set)\s+)*(#?[A-Za-z_$][\w$]*)\s*(?:<[^>()]*>)?\s*\([^()]*\)\s*(?::\s*[^=;{()]+)?\s*\{\s*$"#),
      JSRegex(#"^\s*(?:(?:public|private|protected|static|readonly|override|abstract|async|get|set)\s+)+(#?[A-Za-z_$][\w$]*)\s*(?:<[^>()]*>)?\s*\(\s*$"#),
      JSRegex(#"^\s*(#[A-Za-z_$][\w$]*)\s*(?:<[^>()]*>)?\s*\("#),
      JSRegex(#"^\s*(?:export\s+)?(?:default\s+)?(?:abstract\s+)?class\s+([A-Za-z_$][\w$]*)"#),
      JSRegex(#"^\s*(?:pub(?:\([^)]*\))?\s+)?(?:struct|enum|trait)\s+([A-Za-z_]\w*)"#),
      JSRegex(#"^\s*impl(?:<[^>]*>)?\s+(?:[A-Za-z_][\w:]*\s+for\s+)?([A-Za-z_][\w:]*)"#),
    ]
    static let notNames = [
      "if", "for", "while", "switch", "catch", "return", "else", "do", "try", "with", "function", "await", "new", "super", "this",
      "it", "test", "describe", "expect", "assert", "beforeEach", "afterEach", "beforeAll", "afterAll", "console", "require", "typeof",
    ]
    /// A class, struct, enum, trait, interface or impl line: where an enclosing-method search stops.
    static let typeDecl = JSRegex(#"^\s*(?:export\s+)?(?:default\s+)?(?:pub(?:\([^)]*\))?\s+)?(?:abstract\s+)?(?:class|struct|enum|trait|interface|impl)\b"#)
    static let testPath = JSRegex(#"(^|\/)(tests?|__tests__)\/|[._-](test|spec)\.[A-Za-z]+$"#)

    /// Test files: counted, not itemised (their "methods" are mostly test names).
    public static func isTestPath(_ p: String) -> Bool { testPath.test(p) }

    public static func declName(_ line: String) -> String? {
      for re in decl {
        if let m = re.exec(line), let name = m[1], !name.isEmpty, !notNames.contains(where: { jsStrictEquals($0, name) }) {
          return jsSlice(jsTrim(name), 0, 60)
        }
      }
      return nil
    }

    static let diffFile = JSRegex(#" b\/(.+)$"#)
    static let hunkContext = JSRegex(#"^@@ [^@]+ @@ ?(.*)$"#)

    /// Per file, the declarations a diff touches: hunk-header context, new ones, and removed ones (a name only
    /// removed is marked so). Files in first-seen order.
    public static func changedMethods(_ diff: String) -> [(file: String, items: [(name: String, removed: Bool)])] {
      struct Entry {
        var names: [String] = []
        var added: Set<JSKey> = []
        var removed: Set<JSKey> = []
      }
      var seen = OrderedMap<Entry>()
      var file = ""
      func note(_ n: String?, added: Bool? = nil) {
        guard !file.isEmpty, let n, !n.isEmpty else { return }
        var e = seen[file] ?? Entry()
        if !e.names.contains(where: { jsStrictEquals($0, n) }) { e.names.append(n) }
        if let added { if added { e.added.insert(JSKey(n)) } else { e.removed.insert(JSKey(n)) } }
        seen[file] = e
      }
      for line in jsSplit(diff, "\n") {
        if jsStartsWith(line, "diff --git ") {
          file = diffFile.exec(line)?[1] ?? ""
          continue
        }
        if jsStartsWith(line, "+++ ") || jsStartsWith(line, "--- ") { continue }
        if let h = hunkContext.exec(line) {
          note(declName(h[1] ?? ""))
        } else if jsStartsWith(line, "+") {
          note(declName(jsSlice(line, 1)), added: true)
        } else if jsStartsWith(line, "-") {
          note(declName(jsSlice(line, 1)), added: false)
        }
      }
      return seen.entries.map { f, e in
        (f, e.names.map { ($0, e.removed.contains(JSKey($0)) && !e.added.contains(JSKey($0))) })
      }
    }

    /// The declaration enclosing a line (searching upwards, at most 600 lines).
    public static func enclosing(_ lines: [String], _ line: Int) -> String? {
      var best: String?
      var indent = Double.infinity
      let from = Swift.min(line, lines.count) - 1
      let lowest = Swift.max(0, line - 600)
      guard from >= lowest else { return nil }
      for i in stride(from: from, through: lowest, by: -1) {
        let l = lines[i]
        guard let n = declName(l) else { continue }
        let ind = Double(jsLength(l) - jsLength(jsTrimStart(l)))
        if ind >= indent { continue }  // a sibling or something nested above: not enclosing
        if typeDecl.test(l) { break }  // reached the class / impl: the method found so far is the answer
        best = n
        indent = ind
        if ind == 0 { break }
      }
      return best
    }

    /// `Number(s) || 0`.
    static func numOrZero(_ s: String?) -> Double {
      guard let s else { return 0 }
      let x = jsNumber(s)
      return x.isNaN || x == 0 ? 0 : x
    }

    /// review-tour.ts buildTour(job, r, base, git): the tour from a review result and the clone (`git`), base = the
    /// PR's base commit. Paths of one severity are ordered with `collation` (localeCompare).
    public static func build(repo: String, number: Int, result r: ReviewResult, base: String, collation: Locale, git: Git) async throws -> Model {
      let head = r.pr.headSha
      let mb = jsTrim(try await git(["merge-base", base, head]))
      func fileDiff(_ p: String) async throws -> [Row] {
        parseDiff(try await git(["diff", "--no-color", "--no-ext-diff", "-U3", mb, head, "--", p]))
      }
      let files: [FileStat] = jsSplit(try await git(["diff", "--numstat", mb, head]), "\n").filter { !$0.isEmpty }.map { l in
        let parts = jsSplit(l, "\t")
        return FileStat(path: parts.dropFirst(2).joined(separator: "\t"), add: numOrZero(parts.first), del: numOrZero(parts.count > 1 ? parts[1] : nil))
      }
      let verdict =
        !r.approveBlockers.isEmpty
        ? "승인 안 함 (\(r.approveBlockers.joined(separator: ", ")))" : !r.findings.isEmpty ? "고칠 점 \(r.findings.count)개" : "문제없어 보여요"
      var overview = Step(kind: .overview, title: "한눈에 보기", text: [verdict, r.summaryKo], rows: [])
      overview.files = files
      var steps = [overview]
      let ordered = r.findings.jsSorted { a, b in
        let s = rank(a.severity) - rank(b.severity)
        if s != 0 { return Double(s) }
        let l = localeCompare(a.path, b.path, locale: collation)
        if l != 0 { return Double(l) }
        return Double(a.line ?? 0) - Double(b.line ?? 0)
      }
      for f in ordered {
        let fix = f.fixKo.flatMap { $0.isEmpty ? nil : "고치려면 \($0)" } ?? ""
        let flowText = (f.flowKo ?? []).isEmpty ? "" : (f.flowKo ?? []).joined(separator: " → ")
        let text = [f.whyKo, fix, flowText].filter { !$0.isEmpty }
        var rows: [Row]
        var outside = false
        if let line = f.line, line != 0 {
          if let inDiff = hunkAround(try await fileDiff(f.path), Double(line)) {
            rows = inDiff
          } else {
            outside = true
            var lines: [String] = []
            do { lines = jsSplit(try await git(["show", "\(head):\(f.path)"]), "\n") } catch {}  // file gone at head
            let from = Swift.max(1, Double(line) - context)
            rows = slice(lines, from - 1, Double(line) + context).enumerated().map { i, t in
              Row(kind: .ctx, new: from + Double(i), text: t, hit: from + Double(i) == Double(line))
            }
          }
        } else {
          rows = trimRows(try await fileDiff(f.path))
        }
        var s = Step(kind: .finding, title: f.titleKo, text: text, rows: rows)
        s.severity = f.severity
        s.path = f.path
        s.line = f.line
        s.outside = outside
        s.flow = f.flowKo ?? []
        steps.append(s)
      }
      if ordered.isEmpty {
        let top = Array(files.jsSorted { a, b in (b.add + b.del) - (a.add + a.del) }.prefix(3))
        var rows: [Row] = []
        for f in top { rows += [Row(kind: .hunk, text: f.path)] + trimRows(try await fileDiff(f.path), 60) }
        let text = ["이슈 없음", files.count > top.count ? "변경 파일 \(files.count)개 중 큰 것 \(top.count)개만 보여요" : ""].filter { !$0.isEmpty }
        steps.append(Step(kind: .changes, title: "바뀐 코드", text: text, rows: rows))
      }
      if !r.dropped.isEmpty {
        var s = Step(kind: .dropped, title: "걸러낸 지적 \(r.dropped.count)개", text: [], rows: [])
        s.dropped = r.dropped.map { Dropped(title: $0.titleKo, reason: $0.reasonKo, raised: $0.alreadyRaised == true) }
        steps.append(s)
      }
      // The first page: a diagram per finding and the methods each file changes, all linking to their steps.
      let found = steps.enumerated().filter { $0.element.kind == .finding }.map { (s: $0.element, i: $0.offset) }
      steps[0].diagrams = found.map { s, i in
        var w = ""
        if let p = s.path, !p.isEmpty {
          w = (jsSplit(p, "/").last ?? "") + (s.line.flatMap { $0 == 0 ? nil : ":\($0)" } ?? "")
        }
        return Diagram(step: i, title: s.title, severity: s.severity ?? .major, flow: s.flow ?? [], place: w)
      }
      var headFiles = OrderedMap<[String]>()
      func headLines(_ p: String) async -> [String] {
        if let l = headFiles[p] { return l }
        var lines: [String] = []
        do { lines = jsSplit(try await git(["show", "\(head):\(p)"]), "\n") } catch {}  // deleted at head
        headFiles[p] = lines
        return lines
      }
      var marks = OrderedMap<[(name: String, step: Int, severity: Severity)]>()
      for (s, i) in found {
        guard let p = s.path, !p.isEmpty, let line = s.line, line != 0 else { continue }
        let name = enclosing(await headLines(p), line)
        let list = marks[p] ?? []
        if let name, !name.isEmpty, !list.contains(where: { jsStrictEquals($0.name, name) }) {
          marks[p] = list + [(name, i, s.severity ?? .major)]  // first = most severe
        }
      }
      var methodMap = OrderedMap<[(name: String, removed: Bool)]>()
      do {
        for (f, items) in changedMethods(try await git(["diff", "--no-color", "--no-ext-diff", "-U0", mb, head])) { methodMap[f] = items }
      } catch {}  // the overview still works without it
      var withFinding = Set<JSKey>()
      for (s, _) in found { if let p = s.path, !p.isEmpty { withFinding.insert(JSKey(p)) } }
      let allMethods = files.filter { f in !isTestPath(f.path) && (f.add > 0 || withFinding.contains(JSKey(f.path))) }
        .map { f -> MethodFile in
          let marked = marks[f.path] ?? []
          let items =
            marked.map { MethodItem(name: $0.name, step: $0.step, severity: $0.severity, removed: false) }
            + (methodMap[f.path] ?? []).filter { n in !marked.contains { jsStrictEquals($0.name, n.name) } }.map {
              MethodItem(name: $0.name, step: nil, severity: nil, removed: $0.removed)
            }
          return MethodFile(path: f.path, add: f.add, del: f.del, items: Array(items.prefix(8)), more: Swift.max(0, items.count - 8))
        }
        .filter { !$0.items.isEmpty }
        .jsSorted { a, b in
          let w = (withFinding.contains(JSKey(b.path)) ? 1.0 : 0) - (withFinding.contains(JSKey(a.path)) ? 1.0 : 0)
          return w != 0 ? w : (b.add + b.del) - (a.add + a.del)
        }
      steps[0].methods = Array(allMethods.prefix(12))
      steps[0].methodsMore = Swift.max(0, allMethods.count - 12)
      steps[0].tests = files.filter { isTestPath($0.path) && $0.add > 0 }.count  // deleted with a folder: counted under 바뀐 곳
      // A big PR reads better by folder first (e.g. "examples/web-console · 파일 85개 · 삭제").
      if files.count > 15 {
        var byDir = OrderedMap<Dir>()
        for f in files {
          let parts = jsSplit(f.path, "/")
          let dir = parts.count > 2 ? parts[0..<2].joined(separator: "/") : parts.count == 2 ? parts[0] : "."
          var d = byDir[dir] ?? Dir(dir: dir, files: 0, add: 0, del: 0, gone: true)
          d.files += 1
          d.add += f.add
          d.del += f.del
          d.gone = d.gone && (f.add == 0 && f.del > 0)
          byDir[dir] = d
        }
        steps[0].dirs = Array(byDir.entries.map(\.value).jsSorted { a, b in (b.add + b.del) - (a.add + a.del) }.prefix(10))
      }
      return Model(repo: repo, number: number, title: r.pr.title, url: r.pr.url, head: head, base: base, reviewedAt: r.reviewedAt, verdict: verdict, steps: steps)
    }
  }
}
