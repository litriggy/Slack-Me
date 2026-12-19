// node:path (posix) as the TS code uses it: join, resolve, normalize, relative, basename, dirname, extname. Ported from
// Node's lib/path.js so "~/a/../b", trailing slashes and ".." above the root come out exactly as in TS.

public enum JSPath {
  private static func normalizeString(_ path: [UInt16], allowAboveRoot: Bool) -> [UInt16] {
    var res: [UInt16] = []
    var lastSegmentLength = 0
    var lastSlash = -1
    var dots = 0
    var code: UInt16 = 0
    var i = 0
    while i <= path.count {
      if i < path.count {
        code = path[i]
      } else if code == 0x2F {
        break
      } else {
        code = 0x2F
      }
      if code == 0x2F {
        if lastSlash == i - 1 || dots == 1 {
          // nothing
        } else if dots == 2 {
          if res.count < 2 || lastSegmentLength != 2 || res[res.count - 1] != 0x2E || res[res.count - 2] != 0x2E {
            if res.count > 2 {
              if let idx = res.lastIndex(of: 0x2F) {
                res = Array(res[..<idx])
                lastSegmentLength = res.count - 1 - (res.lastIndex(of: 0x2F) ?? -1)
              } else {
                res = []
                lastSegmentLength = 0
              }
              lastSlash = i
              dots = 0
              i += 1
              continue
            } else if !res.isEmpty {
              res = []
              lastSegmentLength = 0
              lastSlash = i
              dots = 0
              i += 1
              continue
            }
          }
          if allowAboveRoot {
            res += res.isEmpty ? [0x2E, 0x2E] : [0x2F, 0x2E, 0x2E]
            lastSegmentLength = 2
          }
        } else {
          if !res.isEmpty { res.append(0x2F) }
          res += path[(lastSlash + 1)..<i]
          lastSegmentLength = i - lastSlash - 1
        }
        lastSlash = i
        dots = 0
      } else if code == 0x2E && dots != -1 {
        dots += 1
      } else {
        dots = -1
      }
      i += 1
    }
    return res
  }

  /// `path.normalize(p)`.
  public static func normalize(_ p: String) -> String {
    let u = Array(p.utf16)
    if u.isEmpty { return "." }
    let isAbsolute = u[0] == 0x2F
    let trailing = u[u.count - 1] == 0x2F
    var r = normalizeString(u, allowAboveRoot: !isAbsolute)
    if r.isEmpty {
      if isAbsolute { return "/" }
      return trailing ? "./" : "."
    }
    if trailing { r.append(0x2F) }
    return (isAbsolute ? "/" : "") + jsString(utf16: r)
  }

  /// `path.join(...parts)`.
  public static func join(_ parts: String...) -> String { join(parts) }
  public static func join(_ parts: [String]) -> String {
    let nonEmpty = parts.filter { !$0.isEmpty }
    return nonEmpty.isEmpty ? "." : normalize(nonEmpty.joined(separator: "/"))
  }

  /// `path.resolve(...parts)` against `cwd`.
  public static func resolve(_ parts: [String], cwd: String) -> String {
    var resolved = ""
    var absolute = false
    for p in (parts.reversed() + [cwd]) where !absolute {
      if p.isEmpty { continue }
      resolved = p + "/" + resolved
      absolute = p.utf16.first == 0x2F
    }
    let r = jsString(utf16: normalizeString(Array(resolved.utf16), allowAboveRoot: !absolute))
    if absolute { return "/" + r }
    return r.isEmpty ? "." : r
  }

  /// `path.resolve(...parts)` against the process's working directory.
  public static func resolve(_ parts: String...) -> String { resolve(parts, cwd: currentDirectory()) }

  /// `path.isAbsolute(p)`.
  public static func isAbsolute(_ p: String) -> Bool { p.utf16.first == 0x2F }

  /// `path.relative(from, to)`.
  public static func relative(_ from: String, _ to: String, cwd: String = currentDirectory()) -> String {
    if jsStrictEquals(from, to) { return "" }
    let f = Array(resolve([from], cwd: cwd).utf16)
    let t = Array(resolve([to], cwd: cwd).utf16)
    if f == t { return "" }
    let fromStart = 1
    let fromEnd = f.count
    let fromLen = fromEnd - fromStart
    let toStart = 1
    let toLen = t.count - toStart
    let length = min(fromLen, toLen)
    var lastCommonSep = -1
    var i = 0
    while i < length {
      let c = f[fromStart + i]
      if c != t[toStart + i] { break }
      if c == 0x2F { lastCommonSep = i }
      i += 1
    }
    if i == length {
      if toLen > length {
        if t[toStart + i] == 0x2F { return jsString(utf16: t[(toStart + i + 1)...]) }
        if i == 0 { return jsString(utf16: t[(toStart + i)...]) }
      } else if fromLen > length {
        if f[fromStart + i] == 0x2F {
          lastCommonSep = i
        } else if i == 0 {
          lastCommonSep = 0
        }
      }
    }
    var out = ""
    var k = fromStart + lastCommonSep + 1
    while k <= fromEnd {
      if k == fromEnd || f[k] == 0x2F { out += out.isEmpty ? ".." : "/.." }
      k += 1
    }
    return out + jsString(utf16: t[(toStart + lastCommonSep)...])
  }

  /// `path.basename(p)` / `path.basename(p, ext)`.
  public static func basename(_ p: String, _ ext: String? = nil) -> String {
    let u = Array(p.utf16)
    var end = u.count
    while end > 1 && u[end - 1] == 0x2F { end -= 1 }
    if end == 1 && !u.isEmpty && u[0] == 0x2F { return "" }
    var start = end
    while start > 0 && u[start - 1] != 0x2F { start -= 1 }
    var base = Array(u[start..<end])
    if let ext, !ext.isEmpty {
      let e = Array(ext.utf16)
      if base.count > e.count && Array(base[(base.count - e.count)...]) == e { base.removeLast(e.count) }
      else if base == e { return jsString(utf16: base) }
    }
    return jsString(utf16: base)
  }

  /// `path.dirname(p)`.
  public static func dirname(_ p: String) -> String {
    let u = Array(p.utf16)
    if u.isEmpty { return "." }
    let hasRoot = u[0] == 0x2F
    var end = -1
    var matchedSlash = true
    var i = u.count - 1
    while i >= 1 {
      if u[i] == 0x2F {
        if !matchedSlash {
          end = i
          break
        }
      } else {
        matchedSlash = false
      }
      i -= 1
    }
    if end == -1 { return hasRoot ? "/" : "." }
    if hasRoot && end == 1 { return "//" }
    return jsString(utf16: u[..<end])
  }

  /// `path.extname(p)` (Node's scan: no extension for ".x", "..", "x." keeps ".").
  public static func extname(_ p: String) -> String {
    let u = Array(p.utf16)
    var startDot = -1
    var startPart = 0
    var end = -1
    var matchedSlash = true
    var preDotState = 0
    var i = u.count - 1
    while i >= 0 {
      let c = u[i]
      if c == 0x2F {
        if !matchedSlash {
          startPart = i + 1
          break
        }
        i -= 1
        continue
      }
      if end == -1 {
        matchedSlash = false
        end = i + 1
      }
      if c == 0x2E {
        if startDot == -1 { startDot = i } else if preDotState != 1 { preDotState = 1 }
      } else if startDot != -1 {
        preDotState = -1
      }
      i -= 1
    }
    if startDot == -1 || end == -1 || preDotState == 0 || (preDotState == 1 && startDot == end - 1 && startDot == startPart + 1) { return "" }
    return jsString(utf16: u[startDot..<end])
  }

  /// `process.cwd()`.
  public static func currentDirectory() -> String {
    var buf = [CChar](repeating: 0, count: 4096)
    guard getcwd(&buf, buf.count) != nil else { return "/" }
    return String(decoding: buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
  }
}

#if canImport(Darwin)
  import Darwin
#endif
