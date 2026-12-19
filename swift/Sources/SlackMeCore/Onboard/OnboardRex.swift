// `onboard discover`'s Rex part: the owner's Rex hosts, by label (`rex hosts list --json`), for 시작하기's optional
// "원격 Rex" list and 설정 › 원격 (Rex)'s 불러오기. Local and quick, no model. rex is found as the bot's Rex server finds
// it (the config's rex.bin when a config loads, then PATH, ~/.local/bin, the system dirs, the Rex app under the
// owner's home), run with RexCLI.environment (the owner's HOME, no secret) and `--autostart=false` (it never starts a
// local Rex server). Labels only, never an address; each one a `rex -S` value the config accepts. rex missing is not a
// problem (it is optional): available false, no hosts.
//
//   "rex":{"available":true,"hosts":["devbox","studio"]}       ("error":"…" when rex is there but did not answer)
//
// The JSON shape of `rex hosts list --json` was read from rex's help and schema strings, not from a real list: an array
// of hosts, or an object whose "hosts" is one; a host is an object with "label" (or a bare string).
import Foundation
import SlackMeKit
import SlackMePack

enum OnboardRex {
  struct Found: Sendable, Equatable {
    var available = false
    var hosts: [String] = []
    var error: String?

    var json: JSONValue {
      var o = JSObject([("available", .bool(available)), ("hosts", .array(hosts.map { .string($0) }))])
      if let error { o["error"] = .string(error) }
      return .object(o)
    }
  }

  static let failed = "Rex 호스트 목록을 읽지 못했어요 · Rex가 켜져 있는지 확인해 주세요"
  static let timedOut = "Rex 호스트 목록을 읽는 데 시간이 너무 걸렸어요"
  /// Hosts listed at most.
  static let maxHosts = 50

  static func discover(_ ctx: OnboardContext) async -> Found {
    let configured = (try? ConfigLoader.load(file: ctx.paths.configFile))?.rex?.bin
    guard let rex = RexCLI.executable(configured: configured, path: ctx.env["PATH"], home: ctx.home, dirs: ["~/.local/bin"] + ctx.systemDirs) else {
      return Found()
    }
    let env = RexCLI.environment(home: ctx.home, executable: rex, from: ctx.env.vars)
    guard let r = try? await ProcessRunner.run(ProcessSpec(
      rex, RexCLI.hostsArgs(), environment: env, cwd: ctx.home, timeout: ctx.statusTimeout, killGrace: .seconds(2), stdoutLimit: 1 << 20, stderrLimit: 64 << 10))
    else { return Found(available: true, error: failed) }
    if r.timedOut { return Found(available: true, error: timedOut) }
    guard r.exitCode == 0, let hosts = labels(r.stdoutText) else { return Found(available: true, error: failed) }
    return Found(available: true, hosts: hosts)
  }

  /// The labels in `rex hosts list --json`'s output, each a value rex.hosts accepts as a server, once (ignoring case),
  /// in order; nil when it is no JSON list of hosts.
  static func labels(_ stdout: String) -> [String]? {
    guard let v = try? JSONParser.parse(jsTrim(stdout)) else { return nil }
    let list: [JSONValue]
    switch v {
    case let .array(a): list = a
    case let .object(o):
      guard let a = o["hosts"]?.arrayValue else { return nil }
      list = a
    default: return nil
    }
    var out: [String] = []
    for h in list {
      guard let label = h.stringValue ?? h["label"]?.stringValue else { continue }
      let t = jsTrim(label)
      guard ConfigLoader.rexServer.test(t), !out.contains(where: { jsStrictEquals(jsToLowerCase($0), jsToLowerCase(t)) }) else { continue }
      out.append(t)
      if out.count == maxHosts { break }
    }
    return out
  }
}
