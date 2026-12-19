// The `rex` config block (Swift only): remote Rex hosts. Absent → nothing changes; present → validated like the other
// Swift-only blocks (zod-style issues for shapes, custom issues for the rules between fields). Invented hosts only.
import Foundation
import SlackMeKit
import SlackMeTesting
import Testing

@Suite("config: rex block")
struct RexConfigTests {
  func issues(_ block: String, extra: String = "") -> [String] {
    do {
      _ = try ConfigLoader.parse(text: #"{"rex":"# + block + extra + "}")
      return []
    } catch {
      return (error.issues ?? []).map { "\($0.pathString): \($0.message)" }
    }
  }

  @Test("absent: no rex, the TS-equivalent output exactly as without; an empty block or no hosts is no Rex either")
  func absent() throws {
    #expect(Config.defaults.rex == nil)
    let none = try ConfigLoader.parse(text: "{}")
    #expect(none.rex == nil && JSONWriter.stringify(none.json) == JSONWriter.stringify(Config.defaults.json))
    #expect(try ConfigLoader.parse(text: #"{"rex":{}}"#).rex == Config.Rex())
    #expect(try ConfigLoader.parse(text: #"{"rex":{"hosts":[]}}"#).rex?.hosts.isEmpty == true)
  }

  @Test("hosts: server required, label defaults to the server, read on and run off by default; bin optional; the raw block stays")
  func hosts() throws {
    let cfg = try ConfigLoader.parse(text: #"""
      {"rex":{"hosts":[{"server":"devbox"},{"server":"ssh://fake@fake-host:2222","label":"빌드 서버","read":false,"run":true},{"server":"[::1]:7000","label":"local","run":true}],"bin":"~/bin/rex"}}
      """#)
    let r = try #require(cfg.rex)
    #expect(r.hosts == [
      .init(server: "devbox", label: "devbox", read: true, run: false),
      .init(server: "ssh://fake@fake-host:2222", label: "빌드 서버", read: false, run: true),
      .init(server: "[::1]:7000", label: "local", read: true, run: true),
    ])
    #expect(r.bin == "~/bin/rex")
    #expect(r.readHosts.map(\.label) == ["devbox", "local"] && r.runHosts.map(\.label) == ["빌드 서버", "local"])
    #expect(cfg.json["rex"]?["hosts"]?.arrayValue?.first == ["server": "devbox"], "the raw block stays as given (defaults are not written into it)")
    // A tool names a host by its label, then the label ignoring case, then its server.
    #expect(r.host("local")?.server == "[::1]:7000" && r.host("DEVBOX")?.label == "devbox" && r.host("ssh://fake@fake-host:2222")?.label == "빌드 서버")
    #expect(r.host("nope") == nil && r.host("") == nil)
  }

  @Test("shapes: a bad server, label, flag, bin or key is a zod-style issue (strict objects)")
  func shapes() {
    #expect(issues("[]") == ["rex: Invalid input: expected object, received array"])
    #expect(issues(#"{"hosts":{}}"#) == ["rex.hosts: Invalid input: expected array, received object"])
    #expect(issues(#"{"hosts":[{"label":"x"}]}"#) == ["rex.hosts.0.server: Invalid input: expected string, received undefined"])
    let serverRe = "/^[A-Za-z0-9_\\[][A-Za-z0-9._~:/@\\[\\]%+-]{0,199}$/"
    for bad in ["-S", "--autostart=true", "dev box", "a;b", "a$(x)", "\"q\"", "", "/tmp/sock", "a\nb", "x{y}"] {
      #expect(issues(#"{"hosts":[{"server":"# + JSONWriter.stringify(.string(bad)) + "}]}") == ["rex.hosts.0.server: Invalid string: must match pattern \(serverRe)"], "\(bad)")
    }
    for bad in ["a{{name}}", "two\nlines", "back`tick", "<b>", "q\"uote", "", String(repeating: "x", count: 65)] {
      let got = issues(#"{"hosts":[{"server":"devbox","label":"# + JSONWriter.stringify(.string(bad)) + "}]}")
      #expect(got.count == 1 && got[0].hasPrefix("rex.hosts.0.label: Invalid string: must match pattern"), "\(bad): \(got)")
    }
    #expect(issues(#"{"hosts":[{"server":"devbox","read":"yes","run":1}]}"#) == [
      "rex.hosts.0.read: Invalid input: expected boolean, received string", "rex.hosts.0.run: Invalid input: expected boolean, received number",
    ])
    #expect(issues(#"{"hosts":[{"server":"devbox","port":1}],"other":true}"#) == [#"rex.hosts.0: Unrecognized key: "port""#, #"rex: Unrecognized key: "other""#])
    #expect(issues(#"{"bin":3}"#) == ["rex.bin: Invalid input: expected string, received number"])
  }

  @Test("about: what can be checked on a host — optional, a few lines of at most 300 with the label's characters, one line in prompts; blank, 6 lines, a brace or a tab is refused")
  func about() throws {
    let cfg = try ConfigLoader.parse(text: #"{"rex":{"hosts":[{"server":"devbox","about":" 검증자 노드 로그,\n인덱서 DB 상태 "},{"server":"studio"}]}}"#)
    let hosts = try #require(cfg.rex?.hosts)
    #expect(hosts.map(\.about) == [" 검증자 노드 로그,\n인덱서 DB 상태 ", nil])
    #expect(hosts.map(\.aboutLine) == ["검증자 노드 로그, · 인덱서 DB 상태", nil])
    #expect(cfg.json["rex"]?["hosts"]?.arrayValue?.first?["about"] == " 검증자 노드 로그,\n인덱서 DB 상태 ", "the raw block keeps it as given")
    let aboutRe = "/^[^\\u0000-\\u0009\\u000B-\\u001F\\u007F{}<>`\"\\\\]{1,300}$/"
    for bad in ["", "a {{name}}", "tab\there", "q\"uote", String(repeating: "가", count: 301)] {
      #expect(issues(#"{"hosts":[{"server":"devbox","about":"# + JSONWriter.stringify(.string(bad)) + "}]}") == [
        "rex.hosts.0.about: Invalid string: must match pattern \(aboutRe)",
      ], "\(bad)")
    }
    #expect(issues(#"{"hosts":[{"server":"devbox","about":"  \n "}]}"#) == ["rex.hosts.0.about: Invalid about: empty"])
    #expect(issues(#"{"hosts":[{"server":"devbox","about":"a\nb\nc\nd\ne\nf"}]}"#) == ["rex.hosts.0.about: Invalid about: at most 5 lines"])
    #expect(issues(#"{"hosts":[{"server":"devbox","about":3}]}"#) == ["rex.hosts.0.about: Invalid input: expected string, received number"])
    #expect(try ConfigLoader.parse(text: #"{"rex":{"hosts":[{"server":"devbox","about":"a\nb\nc\nd\ne"}]}}"#).rex?.hosts.first?.aboutLine == "a · b · c · d · e")
  }

  @Test("rules between fields: unique labels and servers (ignoring case), at most 20 hosts, an absolute bin, no spaces around a label, no mcpServers.rex beside hosts")
  func rules() {
    #expect(issues(#"{"hosts":[{"server":"devbox"},{"server":"DevBox"}]}"#) == [#"rex.hosts.1: "devbox" names another host too: labels and servers must be unique (ignoring case)"#])
    #expect(issues(#"{"hosts":[{"server":"a","label":"b"},{"server":"b"}]}"#) == [#"rex.hosts.1: "b" names another host too: labels and servers must be unique (ignoring case)"#])
    #expect(issues(#"{"hosts":[{"server":"a","label":" a"}]}"#) == ["rex.hosts.0.label: Invalid label: no leading or trailing spaces"])
    let many = (0...20).map { #"{"server":"h\#($0)"}"# }.joined(separator: ",")
    #expect(issues(#"{"hosts":["# + many + "]}") == ["rex.hosts: Too many hosts: at most 20"])
    for bad in ["bin/rex", "rex", "~/", "/"] {
      #expect(issues(#"{"bin":"# + JSONWriter.stringify(.string(bad)) + "}") == ["rex.bin: Invalid bin: must be an absolute path or start with ~/"], "\(bad)")
    }
    #expect(issues(#"{"hosts":[{"server":"devbox"}]}"#, extra: #","mcpServers":{"rex":{"command":"/x"}}"#) == [
      #"mcpServers.rex: "rex" is the built-in Rex server's id while rex.hosts has hosts: rename this server"#,
    ])
    #expect(issues(#"{"hosts":[]}"#, extra: #","mcpServers":{"rex":{"command":"/x"}}"#).isEmpty, "no hosts: the id is free")
  }
}
