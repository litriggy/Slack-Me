import SlackMeKit

/// One parity vector: a line {"fn","input","output"} that scripts/export-parity.ts wrote from the TS code.
public struct Vector: Sendable {
  public let file: String
  public let line: Int
  public let fn: String
  public let input: JSONValue
  public let output: JSONValue
  /// `input[key]`.
  public subscript(key: String) -> JSONValue? { input[key] }
  public var location: String { "\(file):\(line)" }
}

/// A vector whose Swift result differs.
public struct VectorMismatch: Sendable, CustomStringConvertible {
  public let vector: Vector
  public let expected: String
  public let actual: String
  public var description: String {
    "\(vector.location) \(vector.fn) input=\(jsSlice(JSONWriter.stringify(vector.input), 0, 400))\n  expected: \(jsSlice(expected, 0, 600))\n  actual:   \(jsSlice(actual, 0, 600))"
  }
}

/// The vector files: public ones in swift/Tests/Vectors (always present), private ones in test/golden/swift (only in
/// the owner's checkout: tests that need them skip when they are absent).
public enum Vectors {
  public static var publicDir: String { JSPath.join(TestRepo.root, "swift", "Tests", "Vectors") }
  public static var privateDir: String { JSPath.join(TestRepo.root, "test", "golden", "swift") }

  /// `<name>.jsonl` from the public vectors.
  public static func load(_ name: String) throws -> [Vector] { try read(JSPath.join(publicDir, "\(name).jsonl")) }

  /// `<name>.jsonl` from the private vectors, nil when that file is not here.
  public static func loadPrivate(_ name: String) throws -> [Vector]? {
    let f = JSPath.join(privateDir, "\(name).jsonl")
    return FS.exists(f) ? try read(f) : nil
  }

  static func read(_ file: String) throws -> [Vector] {
    let text = try FS.readText(file)
    var out: [Vector] = []
    for (i, line) in jsSplit(text, "\n").enumerated() where !line.isEmpty {
      let v = try JSONParser.parse(line)
      out.append(Vector(file: JSPath.basename(file), line: i + 1, fn: v["fn"]?.stringValue ?? "", input: v["input"] ?? .null, output: v["output"] ?? .null))
    }
    return out
  }

  /// Byte equality of two JSON values as JSON.stringify prints them (never Swift's canonical String ==).
  public static func same(_ a: JSONValue, _ b: JSONValue) -> Bool { JSONWriter.data(a) == JSONWriter.data(b) }

  /// Runs `body` on every vector (optionally only those with `fn`); returns the mismatches. A throw counts as the
  /// output {"error": message} (the exporter records JS throws that way).
  public static func check(_ vectors: [Vector], fn: String? = nil, _ body: (Vector) throws -> JSONValue) -> [VectorMismatch] {
    var bad: [VectorMismatch] = []
    for v in vectors where fn == nil || v.fn == fn {
      let actual: JSONValue
      do { actual = try body(v) } catch { actual = ["error": .string(jsMessage(error))] }
      if !same(actual, v.output) {
        bad.append(VectorMismatch(vector: v, expected: JSONWriter.stringify(v.output), actual: JSONWriter.stringify(actual)))
      }
    }
    return bad
  }
}

extension JSONValue {
  /// `.string` or `.null` from an optional string (vector outputs use null for JS undefined/null).
  public static func optional(_ s: String?) -> JSONValue { s.map { .string($0) } ?? .null }
  /// An array of strings.
  public static func strings(_ a: [String]) -> JSONValue { .array(a.map { .string($0) }) }
  /// An object of string values, in order.
  public static func pairs(_ p: [(key: String, value: String)]) -> JSONValue {
    var o = JSObject()
    for (k, v) in p { o[k] = .string(v) }
    return .object(o)
  }
}

extension Vectors {
  /// The argv vector convention (SEAMS P1-13), mirrored by `v.normalizeArgv` in scripts/export-parity.ts: the value
  /// after `--settings` is parsed, each hook command becomes "<hook:SUB>" (HookCommand.parse; TS maps its HOOKS paths),
  /// and it is re-stringified; then stateDir, dataRoot, codeRoot become <state>, <data>, <code> in every argument, in
  /// that order. (TS hook commands embed node/tsx paths, so argv can't be compared byte for byte otherwise.)
  public static func normalizeArgv(_ argv: [String], paths: Paths) -> [String] {
    var out = argv
    var i = 0
    while i + 1 < out.count {
      if out[i] == "--settings", let settings = try? JSONParser.parse(out[i + 1]) {
        out[i + 1] = JSONWriter.stringify(normalizeSettings(settings))
        i += 1
      }
      i += 1
    }
    return out.map { arg in
      var a = arg
      for (dir, tag) in [(paths.stateDir, "<state>"), (paths.dataRoot, "<data>"), (paths.codeRoot, "<code>")] where !dir.isEmpty {
        a = jsSplit(a, dir).joined(separator: tag)
      }
      return a
    }
  }

  private static func normalizeSettings(_ v: JSONValue) -> JSONValue {
    guard case var .object(root) = v, case var .object(hooks)? = root["hooks"] else { return v }
    for (event, groups) in hooks {
      hooks[event] = .array((groups.arrayValue ?? []).map { g in
        guard case var .object(group) = g, let entries = group["hooks"]?.arrayValue else { return g }
        group["hooks"] = .array(entries.map { e in
          guard case var .object(entry) = e, let cmd = entry["command"]?.stringValue, let parsed = HookCommand.parse(cmd) else { return e }
          entry["command"] = .string("<hook:\(parsed.sub.rawValue)>")
          return .object(entry)
        })
        return .object(group)
      })
    }
    root["hooks"] = .object(hooks)
    return .object(root)
  }
}
