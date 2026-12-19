import Foundation

// Date helpers with JS results: `new Date(ms).toISOString()`, `Date.parse` for the ISO forms, `Date.now()`.

/// Largest |time value| a JS Date holds (TimeClip).
public let jsMaxTimeMs: Double = 8.64e15

/// `Date.now()`: integer milliseconds since the epoch.
public func jsDateNow() -> Int {
  var tv = timeval()
  gettimeofday(&tv, nil)
  return Int(tv.tv_sec) * 1000 + Int(tv.tv_usec) / 1000
}

private func floorDiv(_ a: Int64, _ b: Int64) -> Int64 { a >= 0 ? a / b : -((-a + b - 1) / b) }

/// Days since 1970-01-01 → (year, month 1-12, day 1-31) in the proleptic Gregorian calendar.
private func civil(_ days: Int64) -> (Int64, Int64, Int64) {
  let z = days + 719_468
  let era = floorDiv(z, 146_097)
  let doe = z - era * 146_097
  let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
  let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
  let mp = (5 * doy + 2) / 153
  let d = doy - (153 * mp + 2) / 5 + 1
  let m = mp < 10 ? mp + 3 : mp - 9
  return (yoe + era * 400 + (m <= 2 ? 1 : 0), m, d)
}

/// (year, month 1-12, day) → days since 1970-01-01.
private func daysFromCivil(_ y0: Int64, _ m: Int64, _ d: Int64) -> Int64 {
  let y = m <= 2 ? y0 - 1 : y0
  let era = floorDiv(y, 400)
  let yoe = y - era * 400
  let mp = m > 2 ? m - 3 : m + 9
  let doy = (153 * mp + 2) / 5 + d - 1
  let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
  return era * 146_097 + doe - 719_468
}

private func pad(_ n: Int64, _ width: Int) -> String {
  let s = String(n)
  return s.count >= width ? s : String(repeating: "0", count: width - s.count) + s
}

/// `new Date(ms).toISOString()`; nil where JS throws RangeError("Invalid time value").
public func jsISOString(_ ms: Double) -> String? {
  guard ms.isFinite, abs(ms) <= jsMaxTimeMs else { return nil }
  let t = Int64(ms.rounded(.towardZero))
  let days = floorDiv(t, 86_400_000)
  let rem = t - days * 86_400_000
  let (y, mo, d) = civil(days)
  let year = (0...9999).contains(y) ? pad(y, 4) : (y < 0 ? "-" : "+") + pad(abs(y), 6)
  let h = rem / 3_600_000
  let mi = rem / 60000 % 60
  let s = rem / 1000 % 60
  let msPart = rem % 1000
  return "\(year)-\(pad(mo, 2))-\(pad(d, 2))T\(pad(h, 2)):\(pad(mi, 2)):\(pad(s, 2)).\(pad(msPart, 3))Z"
}

/// `new Date(ms).toISOString()` for a valid integer time value.
public func jsISOString(_ ms: Int) -> String { jsISOString(Double(ms))! }

/// JS local-time getters of `new Date(ms)`: getFullYear(), getMonth() + 1, getDate(), getHours(), getMinutes() in
/// `timeZone` (the process's TZ in TS). Users: site.ts / chat-decisions.ts dates, review-knowledge.ts times, poll.ts
/// day hours. Proleptic Gregorian like JS (never Foundation's Julian switch).
public func jsLocalParts(_ ms: Int, timeZone: TimeZone = .current) -> (year: Int, month: Int, day: Int, hours: Int, minutes: Int) {
  let offset = timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: Double(ms) / 1000))
  let local = Int64(ms) + Int64(offset) * 1000
  let days = floorDiv(local, 86_400_000)
  let rem = local - days * 86_400_000
  let (y, m, d) = civil(days)
  return (Int(y), Int(m), Int(d), Int(rem / 3_600_000), Int(rem / 60000 % 60))
}

/// `new Date(ms).toISOString().slice(0, 10)`: the UTC day.
public func jsUTCDay(_ ms: Int) -> String { String(jsISOString(ms).prefix(10)) }

/// `Date.parse(s)` for the ECMAScript date-time string format (what toISOString writes, and its shorter forms):
/// YYYY, YYYY-MM, YYYY-MM-DD (UTC); with THH:mm[:ss[.sss]] and Z / ±HH:mm (without an offset: local time, as JS).
/// nil (JS NaN) for anything else — V8's fallback parser for other formats is not modelled.
public func jsDateParseISO(_ s: String, timeZone: TimeZone = .current) -> Double? {
  let u = Array(s.utf8)
  var i = 0
  func digits(_ n: Int) -> Int64? {
    guard i + n <= u.count else { return nil }
    var v: Int64 = 0
    for k in i..<(i + n) {
      guard u[k] >= 0x30 && u[k] <= 0x39 else { return nil }
      v = v * 10 + Int64(u[k] - 0x30)
    }
    i += n
    return v
  }
  func eat(_ c: UInt8) -> Bool {
    if i < u.count && u[i] == c {
      i += 1
      return true
    }
    return false
  }
  var year: Int64
  if i < u.count && (u[i] == 0x2B || u[i] == 0x2D) {
    let neg = u[i] == 0x2D
    i += 1
    guard let y = digits(6), !(neg && y == 0) else { return nil }
    year = neg ? -y : y
  } else {
    guard let y = digits(4) else { return nil }
    year = y
  }
  var month: Int64 = 1
  var day: Int64 = 1
  if eat(0x2D) {
    guard let m = digits(2), (1...12).contains(m) else { return nil }
    month = m
    if eat(0x2D) {
      guard let d = digits(2), d >= 1, d <= 31 else { return nil }
      day = d
    }
  }
  var h: Int64 = 0
  var mi: Int64 = 0
  var sec: Int64 = 0
  var ms: Int64 = 0
  var hasTime = false
  var offsetMin: Int64?
  if eat(0x54) {
    hasTime = true
    guard let hh = digits(2), eat(0x3A), let mm = digits(2) else { return nil }
    h = hh
    mi = mm
    if eat(0x3A) {
      guard let ss = digits(2) else { return nil }
      sec = ss
      if eat(0x2E) {
        let start = i
        while i < u.count && u[i] >= 0x30 && u[i] <= 0x39 { i += 1 }
        guard i > start else { return nil }
        var frac = Array(u[start..<i].prefix(3))
        while frac.count < 3 { frac.append(0x30) }
        ms = Int64(String(decoding: frac, as: UTF8.self))!
      }
    }
    guard h <= 24, mi <= 59, sec <= 59, !(h == 24 && (mi > 0 || sec > 0 || ms > 0)) else { return nil }
    if eat(0x5A) {
      offsetMin = 0
    } else if i < u.count && (u[i] == 0x2B || u[i] == 0x2D) {
      let sign: Int64 = u[i] == 0x2D ? -1 : 1
      i += 1
      guard let oh = digits(2), eat(0x3A), let om = digits(2), oh <= 23, om <= 59 else { return nil }
      offsetMin = sign * (oh * 60 + om)
    }
  }
  guard i == u.count else { return nil }
  // Days 1–31 in any month: V8 lets 02-30 run over into March, as MakeDay does.
  let days = daysFromCivil(year, month, 1) + (day - 1)
  var t = Double(days) * 86_400_000 + Double(h * 3_600_000 + mi * 60000 + sec * 1000 + ms)
  if let off = offsetMin {
    t -= Double(off) * 60000
  } else if hasTime {
    t -= Double(timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: t / 1000))) * 1000
  }
  return abs(t) <= jsMaxTimeMs ? t : nil
}
