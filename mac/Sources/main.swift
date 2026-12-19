// SlackMeWatcher — wakes the bot's poll loop the moment Slack shows a desktop notification
// for one of the allowlisted channels, so it doesn't have to wait out its backoff interval.
//
// Source of truth: Slack desktop's own log (webapp-console.log). Every displayed notification is
// logged as a `Store: NEW_NOTIFICATION { … }` block that carries a `channel` field. This process
// reads ONLY that channel id (never title/content/author), drops everything not in
// config trigger.channels, and pokes the bot over loopback HTTP with a shared token.
//
// macOS 26 no longer persists delivered notifications to the old usernoted SQLite db (verified:
// the db is an empty stub and no file under ~/Library changes per notification), so the OS
// notification store is not used.
//
// Needs Full Disk Access (System Settings → Privacy & Security) to read Slack's sandbox container.
//
//   <watcher> [--data-root <dir>] [--config <file>]
//       the bot's data folder: by default the folder this app sits in two levels up (a checkout's own watcher is
//       <checkout>/mac/<name>.app); a shared app passes it. The config: by default the JSON in <data>/config/ that has a
//       "trigger" section.
//   <watcher> --self-test [--data-root <dir>]
//       a test build only (mac/build.sh SELFTEST=1): the notification parser on made-up lines, PASS or FAIL (also in
//       the data folder's state/watcher.log). A test build also reads SLACKME_SLACK_LOG, when set, as the only Slack log.

import Foundation

let fm = FileManager.default
let home = fm.homeDirectoryForCurrentUser.path
func argument(_ name: String) -> String? {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: name), i + 1 < a.count, !a[i + 1].isEmpty else { return nil }
    return a[i + 1]
}
/// Read before anything is logged or created: every path below lives in it.
let root = argument("--data-root") ?? Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().path
let stateDir = root + "/state"
let logPath = stateDir + "/watcher.log"
let authPath = stateDir + "/signal-auth.json"

/// The bot's config: --config, else the JSON in <data>/config/ with a "trigger" section (the bot names its own file;
/// a launcher's config/bot-launch.json has none). Looked up at each read, so a config made after the start is found.
func configPath() -> String? {
    if let c = argument("--config") { return c }
    let dir = root + "/config"
    let names = ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".json") && !$0.contains(".app-save.") }.sorted()
    return names.map { dir + "/" + $0 }.first { p in
        (fm.contents(atPath: p).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?["trigger"] is [String: Any]
    }
}
/// Where Slack desktop logs: the App Store build's container, then the direct download's folder. Only names here: nothing
/// is touched until the tailer starts (the first look can wait on a privacy prompt). In a test build SLACKME_SLACK_LOG,
/// when set, is the only place looked at.
let slackLogCandidates: [String] = {
    #if SLACKME_SELFTEST
    if let only = ProcessInfo.processInfo.environment["SLACKME_SLACK_LOG"] { return [only] }
    #endif
    return [
        home + "/Library/Containers/com.tinyspeck.slackmacgap/Data/Library/Application Support/Slack/logs/default/webapp-console.log",
        home + "/Library/Application Support/Slack/logs/default/webapp-console.log",
    ]
}()

func log(_ s: String) {
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(s)\n"
    FileHandle.standardOutput.write(line.data(using: .utf8)!)
    if let fh = FileHandle(forWritingAtPath: logPath) {
        fh.seekToEndOfFile(); fh.write(line.data(using: .utf8)!); fh.closeFile()
    } else {
        try? line.write(toFile: logPath, atomically: false, encoding: .utf8)
    }
}

struct SignalAuth: Decodable { let port: Int; let token: String }
struct Cfg: Decodable { struct Trigger: Decodable { let channels: [String]; let dms: Bool? }; let trigger: Trigger }

/// Allowlisted channel ids, plus whether 1:1 DMs (D…) are answered too (config trigger.dms).
func allowPolicy() -> (channels: Set<String>, dms: Bool) {
    guard let p = configPath(), let d = fm.contents(atPath: p), let c = try? JSONDecoder().decode(Cfg.self, from: d) else { return ([], false) }
    return (Set(c.trigger.channels), c.trigger.dms ?? false)
}

/// Where a notification points: ids and timestamps only. Slack itself logs the text, title and
/// author name as [REDACTED]; we never read those fields anyway.
struct NotificationRef: Equatable {
    var channel: String
    var msg: String?
    var threadTs: String?
    var userId: String?
}

/// Collects whitelisted metadata from a `Store: NEW_NOTIFICATION { … }` block. Pure; --self-test.
final class NotificationParser {
    private var fields: [String: String]? = nil
    private var linesInBlock = 0
    private static let fieldRe = try! NSRegularExpression(pattern: #"^\s*"?(channel|msg|thread_ts|userId)"?\s*:\s*['"]?([A-Za-z0-9.]+)['"]?,?\s*$"#)
    private static let idRe = try! NSRegularExpression(pattern: #"^[CDGUW][A-Z0-9]{6,}$"#)
    private static let tsRe = try! NSRegularExpression(pattern: #"^\d{9,11}\.\d{1,6}$"#)

    private static func matches(_ re: NSRegularExpression, _ v: String) -> Bool {
        re.firstMatch(in: v, range: NSRange(location: 0, length: (v as NSString).length)) != nil
    }

    /// Feed one complete log line; returns a reference when a notification block closes.
    func feed(_ line: String) -> NotificationRef? {
        if line.contains("Store: NEW_NOTIFICATION {") { fields = [:]; linesInBlock = 0; return nil }
        guard var f = fields else { return nil }
        linesInBlock += 1
        if linesInBlock > 60 { fields = nil; return nil } // malformed / truncated block
        let ns = line as NSString
        if let m = Self.fieldRe.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
            let key = ns.substring(with: m.range(at: 1)), val = ns.substring(with: m.range(at: 2))
            let ok = (key == "msg" || key == "thread_ts") ? Self.matches(Self.tsRe, val) : Self.matches(Self.idRe, val)
            if ok { f[key] = val; fields = f }
        }
        guard line.trimmingCharacters(in: .whitespaces) == "}" else { return nil }
        fields = nil
        guard let ch = f["channel"], ch.first.map({ "CDG".contains($0) }) == true else { return nil }
        return NotificationRef(channel: ch, msg: f["msg"], threadTs: f["thread_ts"], userId: f["userId"])
    }
}

final class LogTailer {
    private var offset: UInt64 = 0
    private var inode: UInt64 = 0
    private var carry = Data()
    private let parser = NotificationParser()
    private var lastSignal = Date.distantPast
    private var sent: [String] = [] // recent msg ts already signalled (Slack can repeat a notification)
    private var warnedMissing = false
    private var slackLog: String? // the log being read; nil until a candidate is found, or after it went away
    private var announced: String? // the path last logged as 감시 시작
    private var lastLook = Date.distantPast

    func start() {
        pick()
        Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.poll() }
    }

    private enum Look { case found, denied, missing }

    /// found: there and readable. denied: there, but macOS refuses it (the App Store build's container without Full Disk
    /// Access). missing: not there.
    private func look(_ path: String) -> Look {
        if access(path, R_OK) == 0 { return .found }
        return errno == EPERM || errno == EACCES ? .denied : .missing
    }

    /// The first candidate that is there. One that is there but unreadable ends the search: reported, never papered over
    /// with the other build's (possibly stale) log. Nothing yet: said once, looked at again every 10 s. A new log is read
    /// from its end (no backlog); the same one coming back carries on (poll handles a rotation).
    private func pick() {
        lastLook = Date()
        for path in slackLogCandidates {
            switch look(path) {
            case .missing: continue
            case .denied: return cannotRead()
            case .found:
                slackLog = path
                if path != announced, let (ino, size) = stat(path) { inode = ino; offset = size; carry.removeAll() }
                if path != announced || warnedMissing { log("[watcher] Slack 로그 감시 시작: \(path)") }
                announced = path
                warnedMissing = false
                return
            }
        }
        cannotRead()
    }

    private func cannotRead() {
        slackLog = nil
        if !warnedMissing { log("[watcher] Slack 로그를 읽을 수 없음 — Slack 데스크톱 실행 여부 / Full Disk Access 확인"); warnedMissing = true }
    }

    private func stat(_ path: String) -> (UInt64, UInt64)? {
        guard let a = try? fm.attributesOfItem(atPath: path),
              let ino = (a[.systemFileNumber] as? NSNumber)?.uint64Value,
              let size = (a[.size] as? NSNumber)?.uint64Value else { return nil }
        return (ino, size)
    }

    private func poll() {
        guard let slackLog else {
            if Date().timeIntervalSince(lastLook) >= 10 { pick() }
            return
        }
        guard let (ino, size) = stat(slackLog) else {
            // Gone (rotated away, Slack reinstalled, the other build now): pick again on the next tick.
            self.slackLog = nil
            lastLook = .distantPast
            return
        }
        warnedMissing = false
        if ino != inode || size < offset { // rotated (webapp-console.log → webapp-console1.log) or truncated
            inode = ino; offset = 0; carry.removeAll()
        }
        guard size > offset, let fh = FileHandle(forReadingAtPath: slackLog) else { return }
        defer { try? fh.close() }
        try? fh.seek(toOffset: offset)
        let chunk = fh.readData(ofLength: Int(min(size - offset, 4 << 20)))
        offset += UInt64(chunk.count)
        carry.append(chunk)
        guard let lastNL = carry.lastIndex(of: 0x0A) else { return }
        let complete = carry[carry.startIndex...lastNL]
        carry = Data(carry[carry.index(after: lastNL)...])
        let text = String(decoding: complete, as: UTF8.self)
        let allow = allowPolicy()
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            guard let ref = parser.feed(String(line)) else { continue }
            if allow.channels.contains(ref.channel) || (allow.dms && ref.channel.hasPrefix("D")) {
                log("[watcher] 허용 채널 알림 감지: \(ref.channel) \(ref.msg ?? "-")")
                fire(ref)
            }
            // other channels: ignored silently on purpose (no log spam, nothing kept)
        }
    }

    private func fire(_ ref: NotificationRef) {
        if let msg = ref.msg {
            let key = "\(ref.channel):\(msg)"
            if sent.contains(key) { return } // Slack re-shows notifications (e.g. after wake): once per message
            sent.append(key); if sent.count > 300 { sent.removeFirst(sent.count - 300) }
        } else {
            guard Date().timeIntervalSince(lastSignal) > 2 else { return } // no pointer: collapse bursts
        }
        lastSignal = Date()
        guard let d = fm.contents(atPath: authPath), let auth = try? JSONDecoder().decode(SignalAuth.self, from: d) else {
            log("[watcher] 신호 전송 불가: \(authPath) 없음 (봇이 꺼져 있음)")
            return
        }
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(auth.port)/signal")!)
        req.httpMethod = "POST"
        req.setValue(auth.token, forHTTPHeaderField: "X-Signal-Token")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: String] = ["channel": ref.channel]
        if let v = ref.msg { body["ts"] = v }
        if let v = ref.threadTs { body["thread_ts"] = v }
        if let v = ref.userId { body["user"] = v }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 5
        URLSession.shared.dataTask(with: req) { _, resp, err in
            if let err { log("[watcher] 신호 전송 실패: \(err.localizedDescription)"); return }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code != 204 { log("[watcher] 신호 응답 \(code)") }
        }.resume()
    }
}

try? fm.createDirectory(atPath: stateDir, withIntermediateDirectories: true)

#if SLACKME_SELFTEST
if CommandLine.arguments.contains("--self-test") {
    let p = NotificationParser()
    // Made-up ids and timestamps in Slack's shapes: no real workspace's ids, here or in a test build.
    let sample = [
        "[12/10/26, 13:35:10:648] info: Store: NEW_NOTIFICATION {",
        "  title: '[REDACTED]',", "  content: '[REDACTED]',", "  authorName: '[REDACTED]',",
        "  teamId: 'T0FAKETEAM1',", "  userId: 'U0FAKEUSER1',", "  id: 'C0FAKECHAN1_1700000000.000100',",
        "  msg: '1700000000.000100',", "  channel: 'C0FAKECHAN1',", "  channelName: '[REDACTED]',",
        "  thread_ts: '1699990000.000200',", "  silent: false,", "}",
        "noise channel: 'C0FAKECHAN2' outside a block",
        "info: Store: NEW_NOTIFICATION {", "  \"userId\": \"U0FAKEUSER2\",", "  \"msg\": \"1700000100.000300\",",
        "  \"channel\": \"D0FAKEDM001\",", "  \"thread_ts\": \"\",", "}",
    ]
    let got = sample.compactMap { p.feed($0) }
    let want = [
        NotificationRef(channel: "C0FAKECHAN1", msg: "1700000000.000100", threadTs: "1699990000.000200", userId: "U0FAKEUSER1"),
        NotificationRef(channel: "D0FAKEDM001", msg: "1700000100.000300", threadTs: nil, userId: "U0FAKEUSER2"),
    ]
    let ok = got == want
    log("[self-test] \(ok ? "PASS" : "FAIL") got=\(got)")
    exit(ok ? 0 : 1)
}
#endif

log("[watcher] 시작 (허용 채널 \(allowPolicy().channels.count)개, DM \(allowPolicy().dms ? "포함" : "제외"))")
let tailer = LogTailer()
tailer.start()
RunLoop.current.run()
