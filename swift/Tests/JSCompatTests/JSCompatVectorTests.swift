// Byte-exact checks of JSCompat against the TS/V8 behaviour captured in swift/Tests/Vectors (scripts/export-parity.ts).
import Foundation
import JSCompat
import SlackMeTesting
import Testing

private func expectNoMismatch(_ bad: [VectorMismatch], _ what: String) {
  #expect(bad.isEmpty, "\(bad.count) \(what) vectors differ:\n\(bad.prefix(8).map(\.description).joined(separator: "\n"))")
}

private func str(_ v: Vector, _ k: String) -> String { v[k]?.stringValue ?? "" }

@Suite("JSCompat vectors")
struct JSCompatVectorTests {
  @Test("JSON.parse / JSON.stringify (compact, indent 2) and V8's error messages")
  func json() throws {
    let vs = try Vectors.load("json")
    #expect(vs.count > 100)
    expectNoMismatch(
      Vectors.check(vs, fn: "parse") { v in
        let parsed = try JSONParser.parse(str(v, "text"))
        return ["compact": .string(JSONWriter.stringify(parsed)), "pretty": .string(JSONWriter.stringify(parsed, indent: 2))]
      }, "JSON.parse")
    expectNoMismatch(
      Vectors.check(vs, fn: "number") { v in
        let n: Double
        switch v["special"]?.stringValue {
        case "-0": n = -0.0
        case "NaN": n = .nan
        case "Infinity": n = .infinity
        case "-Infinity": n = -.infinity
        default: n = v["n"]?.numberValue ?? .nan
        }
        return ["string": .string(jsNumberToString(n)), "json": .string(JSONWriter.stringify(.number(n)))]
      }, "Number toString")
    expectNoMismatch(Vectors.check(vs, fn: "quote") { v in .string(JSONWriter.quote(str(v, "s"))) }, "JSON string quoting")
  }

  @Test("wave 2: V8 names four JSON.parse inputs whole; Number.prototype.toFixed (jsToFixed)")
  func wave2() throws {
    let vs = try Vectors.load("jscompat")
    #expect(vs.count > 1000)
    expectNoMismatch(
      Vectors.check(vs, fn: "JSON.parse") { v in
        do throws(JSONParseError) { return try JSONParser.parse(str(v, "text")) } catch { return ["error": .string(error.message)] }
      }, "JSON.parse")
    expectNoMismatch(Vectors.check(vs, fn: "toFixed") { v in .string(jsToFixed(jsNumber(str(v, "x")), v["d"]?.intValue ?? -1)) }, "toFixed")
  }

  @Test("UTF-16 strings: trim, slice, length, case, NFC, split, sort, compare, Number(), String(), replace, padStart")
  func strings() throws {
    let vs = try Vectors.load("strings")
    expectNoMismatch(
      Vectors.check(vs) { v in
        let s = str(v, "s")
        switch v.fn {
        case "trim": return ["trim": .string(jsTrim(s)), "trimStart": .string(jsTrimStart(s)), "trimEnd": .string(jsTrimEnd(s))]
        case "slice": return .string(jsSlice(s, v["start"]!.intValue!, v["end"]?.intValue))
        case "substring": return .string(jsSubstring(s, v["start"]!.intValue!, v["end"]?.intValue))
        case "length": return .number(Double(jsLength(s)))
        case "case": return ["lower": .string(jsToLowerCase(s)), "upper": .string(jsToUpperCase(s))]
        case "nfc": return .string(jsNormalizeNFC(s))
        case "split": return .strings(jsSplit(s, str(v, "sep")))
        case "sort": return .strings((v["arr"]?.arrayValue ?? []).compactMap(\.stringValue).jsSorted())
        case "compare": return .number(Double(jsCompare(str(v, "a"), str(v, "b"))))
        case "toNumber":
          let n = jsNumber(s)
          return .string(n == 0 && n.sign == .minus ? "-0" : jsNumberToString(n))
        case "toString": return .string(jsToString(v["v"]))
        case "replaceString":
          return ["first": .string(jsReplaceFirst(s, str(v, "search"), str(v, "rep"))), "all": .string(jsReplaceAll(s, str(v, "search"), str(v, "rep")))]
        case "padStart": return .string(jsPadStart(s, v["n"]!.intValue!, str(v, "pad")))
        case "search":
          let q = str(v, "search")
          return [
            "indexOf": .number(Double(jsIndexOf(s, q))), "lastIndexOf": .number(Double(jsLastIndexOf(s, q))), "includes": .bool(jsIncludes(s, q)),
            "startsWith": .bool(jsStartsWith(s, q)), "endsWith": .bool(jsEndsWith(s, q)),
          ]
        default: throw BotError("unknown fn \(v.fn)")
        }
      }, "string")
  }

  @Test("JS regular expressions on ICU: ASCII \\w\\b\\d, JS \\s, . ^ $ with m/s, classes, \\p{…} with u, replace templates, split")
  func regex() throws {
    let vs = try Vectors.load("regex")
    func match(_ m: JSMatch?, _ re: JSRegex) -> JSONValue {
      guard let m else { return .null }
      var named: JSONValue = .null
      if !re.groupNames.isEmpty {
        var o = JSObject()
        for n in re.groupNames { o[n] = .optional(m.named[n] ?? nil) }
        named = .object(o)
      }
      return ["index": .number(Double(m.index)), "match": .string(m.value), "groups": .array(m.groups.map { .optional($0) }), "named": named]
    }
    expectNoMismatch(
      Vectors.check(vs) { v in
        let source = str(v, "source")
        let flags = str(v, "flags")
        let subject = str(v, "subject")
        switch v.fn {
        case "test": return .bool(try JSRegex(compiling: source, flags).test(subject))
        case "exec":
          let re = try JSRegex(compiling: source, flags.replacingOccurrences(of: "g", with: ""))
          return match(re.exec(subject), re)
        case "matchAll":
          let re = try JSRegex(compiling: source, flags.contains("g") ? flags : flags + "g")
          return .array(re.allMatches(in: subject).map { match($0, re) })
        case "replace": return .string(try JSRegex(compiling: source, flags).replace(subject, with: str(v, "rep")))
        case "split": return .strings(try JSRegex(compiling: source, flags.replacingOccurrences(of: "g", with: "")).split(subject))
        default: throw BotError("unknown op \(v.fn)")
        }
      }, "regex")
  }

  @Test("dotenv 18 parse")
  func dotenv() throws {
    expectNoMismatch(
      Vectors.check(try Vectors.load("dotenv")) { v in
        .array(Dotenv.parse(str(v, "src")).map { [.string($0.key), .string($0.value)] })
      }, "dotenv")
  }

  @Test("Date: toISOString, Date.parse (ISO forms, TZ=UTC) and the local-time getters under six time zones")
  func dates() throws {
    expectNoMismatch(
      Vectors.check(try Vectors.load("date")) { v in
        switch v.fn {
        case "iso": return jsISOString(v["ms"]?.numberValue ?? .nan).map(JSONValue.string) ?? ["error": "Invalid time value"]
        case "localParts":
          let p = jsLocalParts(v["ms"]?.intValue ?? 0, timeZone: TimeZone(identifier: str(v, "tz"))!)
          return .array([p.year, p.month, p.day, p.hours, p.minutes].map { .number(Double($0)) })
        default: return jsDateParseISO(str(v, "s"), timeZone: TimeZone(identifier: "UTC")!).map(JSONValue.number) ?? .null
        }
      }, "date")
  }

  @Test("node:path posix: join, resolve, normalize, basename, dirname, extname, relative")
  func paths() throws {
    expectNoMismatch(
      Vectors.check(try Vectors.load("path")) { v in
        let parts = (v["parts"]?.arrayValue ?? []).compactMap(\.stringValue)
        let p = str(v, "p")
        switch v.fn {
        case "join": return .string(JSPath.join(parts))
        case "resolve": return .string(JSPath.resolve(parts, cwd: str(v, "cwd")))
        case "parts":
          return [
            "normalize": .string(JSPath.normalize(p)), "basename": .string(JSPath.basename(p)), "dirname": .string(JSPath.dirname(p)),
            "extname": .string(JSPath.extname(p)), "isAbsolute": .bool(JSPath.isAbsolute(p)),
          ]
        case "basenameExt": return .string(JSPath.basename(p, str(v, "ext")))
        case "relative": return .string(JSPath.relative(str(v, "from"), str(v, "to"), cwd: "/"))
        default: throw BotError("unknown fn \(v.fn)")
        }
      }, "path")
  }

  @Test("BigInt(a) + BigInt(b) as decimal strings, and BigInt's SyntaxError")
  func bigint() throws {
    expectNoMismatch(Vectors.check(try Vectors.load("bigint")) { v in .string(try jsBigIntAdd(str(v, "a"), str(v, "b"))) }, "bigint")
  }

  @Test("sha256 hex of UTF-8 (review-guard sha) and of the JS-trimmed text (outbox digest)")
  func hashes() throws {
    expectNoMismatch(
      Vectors.check(try Vectors.load("hash")) { v in
        ["sha": .string(sha256Hex(str(v, "s"))), "digest": .string(sha256Hex(jsTrim(str(v, "s"))))]
      }, "hash")
  }

  @Test("voice-sample shuffle: the Lehmer generator in doubles (owner.ts voiceSamples)")
  func lehmer() throws {
    expectNoMismatch(
      Vectors.check(try Vectors.load("voice")) { v in
        var pool = (v["texts"]?.arrayValue ?? []).compactMap(\.stringValue)
        JSLehmer.shuffle(&pool, seed: v["seed"]?.numberValue ?? 0)
        return .strings(Array(pool.prefix(v["n"]?.intValue ?? 0)))
      }, "voice shuffle")
  }
}

@Suite("JSCompat units")
struct JSCompatUnitTests {
  @Test("JSObject keeps JS order: array-index keys first ascending, then insertion order; a re-set key keeps its place")
  func objectOrder() throws {
    var o = JSObject()
    o["b"] = 1
    o["10"] = 2
    o["a"] = 3
    o["9"] = 4
    o["b"] = 5
    o["01"] = 6
    #expect(o.keys == ["9", "10", "b", "a", "01"])
    o["9"] = nil
    #expect(o.keys == ["10", "b", "a", "01"])
    #expect(JSONWriter.stringify(.object(o)) == #"{"10":2,"b":5,"a":3,"01":6}"#)
  }

  @Test("JSKey and jsStrictEquals keep NFC and NFD apart (Swift String == does not)")
  func codeUnitEquality() {
    let nfc = "\u{E9}"
    let nfd = "e\u{301}"
    #expect(nfc == nfd)  // Swift: canonically equivalent
    #expect(!jsStrictEquals(nfc, nfd))
    #expect(Set([JSKey(nfc), JSKey(nfd)]).count == 2)
  }

  @Test("jsSorted is stable and uses the JS comparator sign")
  func stableSort() {
    let items = [(1, "a"), (0, "b"), (1, "c"), (0, "d")]
    #expect(items.jsSorted { Double($0.0 - $1.0) }.map(\.1) == ["b", "d", "a", "c"])
  }

  @Test("lone surrogates from a UTF-16 cut become U+FFFD (documented deviation)")
  func loneSurrogate() {
    #expect(jsSlice("a😀b", 0, 2) == "a\u{FFFD}")
    #expect(jsLength(jsSlice("a😀b", 0, 2)) == 2)
  }

  @Test("JSRegex refuses what ICU cannot express instead of matching something else")
  func regexErrors() {
    #expect(throws: JSRegexError.self) { _ = try JSRegex(compiling: "[a", "") }
  }
}
