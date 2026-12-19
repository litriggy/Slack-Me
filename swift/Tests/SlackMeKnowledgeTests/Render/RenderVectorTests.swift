// Agent A (renderers): site.ts / review-tour.ts byte for byte against the TS vectors (render-site, render-tour,
// render-locale), plus JS toFixed and the tour helpers.
import Foundation
import SlackMeKnowledge
import SlackMeTesting
import Testing

private func strings(_ v: JSONValue?) -> [String] { (v?.arrayValue ?? []).compactMap(\.stringValue) }

/// Where two long texts first differ, with context (an HTML mismatch is useless as a 600-char prefix).
private func firstDiff(_ a: String, _ b: String) -> String {
  let x = Array(a.utf16)
  let y = Array(b.utf16)
  var i = 0
  while i < x.count && i < y.count && x[i] == y[i] { i += 1 }
  let from = max(0, i - 120)
  return "at UTF-16 \(i) (lengths \(x.count) vs \(y.count))\n  expected: …\(jsString(utf16: x[from..<min(x.count, i + 120)]))…\n  actual:   …\(jsString(utf16: y[from..<min(y.count, i + 120)]))…"
}

private func entry(_ e: JSONValue) -> SiteEntry {
  SiteEntry(
    repo: e["repo"]?.stringValue ?? "", number: Int(jsToNumber(e["number"])), status: ReviewStatus(rawValue: e["status"]?.stringValue ?? "") ?? .failed,
    githubUrl: e["githubUrl"]?.stringValue, result: ReviewResult(json: e["result"] ?? .null))
}

/// A recorded TS git: each call answered as TS answered it (first match), anything else is an unexpected call.
private func replay(_ calls: JSONValue?) -> Render.Tour.Git {
  let table = (calls?.arrayValue ?? []).map { c in (args: strings(c["args"]), out: c["out"]?.stringValue, err: c["throw"]?.stringValue) }
  return { args in
    guard let hit = table.first(where: { $0.args == args }) else { throw BotError("unexpected git \(args.joined(separator: " "))") }
    if let err = hit.err { throw BotError(err) }
    return hit.out ?? ""
  }
}

@Suite("render vectors")
struct RenderVectorTests {
  @Test("renderSite equals TS byte for byte in several time zones (vectors render-site)")
  func site() throws {
    let vs = try Vectors.load("render-site").filter { $0.fn == "renderSite" }
    #expect(vs.count == 5)
    for v in vs {
      let ctx = Render.Site.Context(
        name: v["principal"]?["name"]?.stringValue ?? "", nameI: v["principal"]?["nameI"]?.stringValue ?? "",
        texts: (v["texts"]?.objectValue ?? JSObject()).reduce(into: [:]) { $0[$1.key] = $1.value.stringValue ?? "" },
        timeZone: TimeZone(identifier: v["tz"]?.stringValue ?? "")!)
      let html = Render.Site.render((v["entries"]?.arrayValue ?? []).map(entry), updatedAtMs: jsToNumber(v["updatedAt"]), context: ctx)
      let want = v.output.stringValue ?? ""
      #expect(html == want, "\(v.location) \(v["name"]?.stringValue ?? ""): \(firstDiff(want, html))")
    }
  }

  @Test("JS toFixed(1) for the board's bar widths, ties rounding up (vectors render-site toFixed1)")
  func toFixed() throws {
    let bad = Vectors.check(try Vectors.load("render-site"), fn: "toFixed1") { v in
      let n = jsToNumber(v["n"])
      let max = jsToNumber(v["max"])
      return .string("\(Render.toFixed(Swift.max(0, n / max * 100), 1))%")
    }
    #expect(bad.isEmpty, "\(bad.map(\.description).joined(separator: "\n"))")
    #expect(Render.toFixed(6.25, 1) == "6.3" && Render.toFixed(0.25, 1) == "0.3" && Render.toFixed(1.005, 2) == "1.00" && Render.toFixed(0, 1) == "0.0")
  }

  @Test("buildTour (the model as JSON) and renderTour (the page) equal TS for every PR shape (vectors render-tour)")
  func tours() async throws {
    let vs = try Vectors.load("render-tour").filter { $0.fn == "buildTour" }
    #expect(vs.count == 7)
    for v in vs {
      let job = v["job"]
      var tour: JSONValue
      var html: JSONValue = .null
      do {
        let t = try await Render.Tour.build(
          repo: job?["repo"]?.stringValue ?? "", number: Int(jsToNumber(job?["number"])), result: ReviewResult(json: v["result"] ?? .null),
          base: v["base"]?.stringValue ?? "", collation: Locale(identifier: "en_US"), git: replay(v["git"]))
        tour = t.json
        html = .string(try Render.Tour.render(t, hljs: v["assets"]?["hljs"]?.stringValue ?? "", license: v["assets"]?["license"]?.stringValue ?? ""))
      } catch {
        tour = ["error": .string(jsMessage(error))]
      }
      let name = v["name"]?.stringValue ?? ""
      let wantTour = v.output["tour"] ?? .null
      #expect(Vectors.same(tour, wantTour), "\(v.location) \(name) tour: \(firstDiff(JSONWriter.stringify(wantTour), JSONWriter.stringify(tour)))")
      let wantHtml = v.output["html"]?.stringValue ?? ""
      #expect(html.stringValue == v.output["html"]?.stringValue, "\(v.location) \(name) html: \(firstDiff(wantHtml, html.stringValue ?? ""))")
    }
  }

  @Test("tour helpers equal TS: parseDiff, hunkAround, declName, changedMethods, enclosing, isTestPath, esc/inline")
  func helpers() throws {
    let T = Render.Tour.self
    var seen: Set<String> = []
    let bad = Vectors.check(try Vectors.load("render-tour")) { v in
      seen.insert(v.fn)
      switch v.fn {
      case "buildTour": return v.output  // the test above
      case "parseDiff": return .array(T.parseDiff(v["diff"]?.stringValue ?? "").map(\.json))
      case "hunkAround":
        return T.hunkAround(T.parseDiff(v["diff"]?.stringValue ?? ""), jsToNumber(v["line"])).map { .array($0.map(\.json)) } ?? .null
      case "declName": return T.declName(v["line"]?.stringValue ?? "").map { .string($0) } ?? .null
      case "changedMethods":
        return .array(
          T.changedMethods(v["diff"]?.stringValue ?? "").map { f in
            [.string(f.file), .array(f.items.map { $0.removed ? ["name": .string($0.name), "removed": true] : ["name": .string($0.name)] })]
          })
      case "enclosing": return T.enclosing(strings(v["lines"]), Int(jsToNumber(v["line"]))).map { .string($0) } ?? .null
      case "isTestPath": return .bool(T.isTestPath(v["path"]?.stringValue ?? ""))
      case "inline":
        let s = Render.esc(v["s"])
        let raw = v["s"].flatMap { $0.isNull ? nil : jsToString($0) } ?? ""
        return ["esc": .string(s), "inline": .string(Render.inline(raw))]
      default: throw BotError("unknown fn \(v.fn)")
      }
    }
    #expect(bad.isEmpty, "\(bad.map(\.description).joined(separator: "\n"))")
    #expect(seen.count == 8)
  }

  @Test("localeCompare equals V8 for every pair, en-US and ko (vectors render-locale)")
  func localeCompare() throws {
    var locales: Set<String> = []
    let bad = Vectors.check(try Vectors.load("render-locale"), fn: "localeCompare") { v in
      let a = v["a"]?.stringValue ?? ""
      let b = v["b"]?.stringValue ?? ""
      let id = v["locale"]?.stringValue ?? ""
      locales.insert(id)
      let locale = Locale(identifier: id)
      return [.number(Double(Render.localeCompare(a, b, locale: locale))), .number(Double(Render.localeCompare(b, a, locale: locale)))]
    }
    #expect(bad.isEmpty, "\(bad.count) pairs differ:\n\(bad.prefix(20).map(\.description).joined(separator: "\n"))")
    #expect(locales == ["en-US", "ko"])
  }

  @Test("the collation locale: LANG first, LC_ALL/LC_MESSAGES only without it, an empty/C LC_ALL is root (node 24, hand-checked)")
  func collationLocale() {
    let cases: [([String: String], String)] = [
      ([:], "en_US"), (["LANG": "C"], "en_US"), (["LANG": "C.UTF-8"], "en_US"), (["LANG": "POSIX"], "en_US"), (["LANG": ""], "en_US"),
      (["LANG": "ko_KR.UTF-8"], "ko_KR"), (["LANG": "ko_KR.eucKR"], "ko_KR"), (["LANG": "de_DE@euro"], "de_DE"), (["LANG": "ko"], "ko"),
      (["LANG": "ko_KR.UTF-8", "LC_ALL": "de_DE.UTF-8"], "ko_KR"), (["LANG": "en_GB.UTF-8", "LC_MESSAGES": "ko_KR.UTF-8"], "en_GB"),
      (["LANG": "en_GB.UTF-8", "LC_ALL": ""], "en_US"), (["LANG": "ko_KR.UTF-8", "LC_ALL": "C"], "en_US"),
      (["LC_ALL": "ko_KR.UTF-8"], "ko_KR"), (["LC_MESSAGES": "ko_KR.UTF-8"], "ko_KR"), (["LC_ALL": "en_US.UTF-8", "LANG": "C"], "en_US"),
    ]
    for (env, want) in cases { #expect(Render.collationLocale(env: env).identifier == want, "\(env)") }
  }
}
