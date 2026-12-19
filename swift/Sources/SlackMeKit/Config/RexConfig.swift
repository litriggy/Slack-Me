// The `rex` config block (Swift only): remote hosts of Rex, the terminal multiplexer (`rex -S <host> …`). Answering runs
// may read the terminals of hosts marked `read`, through the bot's built-in Rex MCP server (SlackMePack: RexServer,
// `slackme-bot mcp rex`); a command on a host marked `run` is only ever proposed, and runs after the approver's ✅, even
// when the approver asked for it. Absent (or no hosts): no server, and every prompt, argv and state file stays as without.
//
//   "rex": {"hosts": [{"server": "devbox", "label": "devbox", "about": "검증자 노드 로그, 인덱서 DB 상태", "read": true,
//                      "run": false}], "bin": "~/bin/rex"}
//
// `server` is what `rex -S` takes (a label from `rex hosts`, or an address such as ssh://host); `label` is the name the
// tools and the prompt use (default: the server); `about` (optional) is what can be checked there, in the owner's words —
// the answering model picks a host by it; `read` defaults to true, `run` to false. Risky to change (실행).

extension Config {
  public struct Rex: Sendable, Equatable {
    public struct Host: Sendable, Equatable {
      /// What `rex -S` takes: a host label from `rex hosts`, or a server address. Never from the model.
      public var server: String
      /// The name the tools, the prompt and the approval request use.
      public var label: String
      /// What can be checked there, in the owner's words (nil: not said). The prompt and rex_hosts show it; the
      /// approval request does not.
      public var about: String?
      /// Answering runs may list its sessions and read its terminals (rex_sessions, rex_capture).
      public var read: Bool
      /// Commands may run there, each after the approver's ✅ (rex_run).
      public var run: Bool
      public init(server: String, label: String? = nil, about: String? = nil, read: Bool = true, run: Bool = false) {
        self.server = server
        self.label = label ?? server
        self.about = about
        self.read = read
        self.run = run
      }

      /// `about` as one line for a prompt or a tool's text: its lines trimmed and joined with " · " (nil: none said).
      public var aboutLine: String? {
        guard let about else { return nil }
        let line = jsSplit(about, "\n").map(jsTrim).filter { !$0.isEmpty }.joined(separator: " · ")
        return line.isEmpty ? nil : line
      }
    }

    public var hosts: [Host]
    /// The rex executable (absolute or ~/…); nil: PATH, the usual folders, then the Rex app.
    public var bin: String?

    public init(hosts: [Host] = [], bin: String? = nil) {
      self.hosts = hosts
      self.bin = bin
    }

    public var readHosts: [Host] { hosts.filter(\.read) }
    public var runHosts: [Host] { hosts.filter(\.run) }

    /// The host a tool names: its label, then its label ignoring case, then its server; nil: none (labels and servers
    /// are unique, ignoring case, so at most one fits).
    public func host(_ name: String) -> Host? {
      if let h = hosts.first(where: { jsStrictEquals($0.label, name) }) { return h }
      let low = jsToLowerCase(name)
      if let h = hosts.first(where: { jsStrictEquals(jsToLowerCase($0.label), low) }) { return h }
      return hosts.first { jsStrictEquals(jsToLowerCase($0.server), low) }
    }
  }
}

extension ConfigLoader {
  /// A host label or server address as `rex -S` takes it: never a leading "-", no spaces, quotes, braces or shell
  /// characters (ssh://user@host:2222, [::1]:7000, devbox).
  public static let rexServer = JSRegex(#"^[A-Za-z0-9_\[][A-Za-z0-9._~:/@\[\]%+-]{0,199}$"#)
  /// A display label: one line of at most 64, no braces (the prompt renderer's), angle brackets, backticks, quotes or
  /// backslashes.
  public static let rexLabel = JSRegex(#"^[^\u0000-\u001F\u007F{}<>`"\\]{1,64}$"#)
  /// What can be checked on a host: the label's characters (so it is safe inside a prompt) plus line breaks, at most 300.
  public static let rexAbout = JSRegex(#"^[^\u0000-\u0009\u000B-\u001F\u007F{}<>`"\\]{1,300}$"#)
  /// Lines an `about` may have.
  public static let rexAboutLines = 5
  /// Hosts one config may list.
  public static let rexMaxHosts = 20

  static let rexSchema: ZSchema = .object(
    [
      ("hosts", ZField(
        schema: .array(.object(
          [
            ("server", ZField(schema: .string(regex: rexServer), presence: .required)),
            ("label", ZField(schema: .string(regex: rexLabel), presence: .optional)),
            ("about", ZField(schema: .string(regex: rexAbout), presence: .optional)),
            ("read", ZField(schema: .boolean, presence: .defaulted(.bool(true)))),
            ("run", ZField(schema: .boolean, presence: .defaulted(.bool(false)))),
          ], mode: .strict)),
        presence: .defaulted([]))),
      ("bin", ZField(schema: .string(regex: nil), presence: .optional)),
    ], mode: .strict)

  /// The block, checked like the other Swift-only blocks (zod-style issues), then the rules between its fields (custom
  /// issues, only once every field is well-formed). nil when it has issues.
  static func parseRex(_ v: JSONValue, mcpServers: [Config.MCPServer], issues: inout [ConfigIssue]) -> Config.Rex? {
    let before = issues.count
    guard let parsed = zParseValue(v, rexSchema, path: ["rex"], issues: &issues), issues.count == before else { return nil }
    let rex = decodeRex(parsed)
    let found = rexIssues(rex, mcpServers: mcpServers)
    issues += found
    return found.isEmpty ? rex : nil
  }

  private static func rexCustom(_ path: [JSONValue], _ message: String) -> ConfigIssue {
    ConfigIssue([("code", "custom"), ("path", .array(path)), ("message", .string(message))])
  }

  static func rexIssues(_ rex: Config.Rex, mcpServers: [Config.MCPServer]) -> [ConfigIssue] {
    var out: [ConfigIssue] = []
    if rex.hosts.count > rexMaxHosts {
      out.append(rexCustom(["rex", "hosts"], "Too many hosts: at most \(rexMaxHosts)"))
    }
    var names: [String] = []
    for (i, h) in rex.hosts.enumerated() {
      let at: [JSONValue] = ["rex", "hosts", .number(Double(i))]
      if !jsStrictEquals(jsTrim(h.label), h.label) {
        out.append(rexCustom(at + ["label"], "Invalid label: no leading or trailing spaces"))
      }
      if let about = h.about {
        if h.aboutLine == nil { out.append(rexCustom(at + ["about"], "Invalid about: empty")) }
        if jsSplit(about, "\n").count > rexAboutLines { out.append(rexCustom(at + ["about"], "Invalid about: at most \(rexAboutLines) lines")) }
      }
      // Labels and servers name hosts in the tools: each may name one host only, ignoring case.
      let mine = [jsToLowerCase(h.label), jsToLowerCase(h.server)]
      if let taken = mine.first(where: { names.contains($0) }) {
        out.append(rexCustom(at, "\"\(taken)\" names another host too: labels and servers must be unique (ignoring case)"))
      }
      for n in mine where !names.contains(n) { names.append(n) }
    }
    if let bin = rex.bin {
      let t = jsTrim(bin)
      if !(jsStartsWith(bin, "/") || jsStartsWith(bin, "~/")) || t == "/" || t == "~/" {
        out.append(rexCustom(["rex", "bin"], "Invalid bin: must be an absolute path or start with ~/"))
      }
    }
    if !rex.hosts.isEmpty, mcpServers.contains(where: { jsStrictEquals($0.id, "rex") }) {
      out.append(rexCustom(["mcpServers", "rex"], "\"rex\" is the built-in Rex server's id while rex.hosts has hosts: rename this server"))
    }
    return out
  }

  static func decodeRex(_ v: JSONValue) -> Config.Rex {
    guard let o = v.objectValue else { return Config.Rex() }
    let hosts = (o["hosts"]?.arrayValue ?? []).compactMap(\.objectValue).map { h in
      Config.Rex.Host(
        server: h["server"]?.stringValue ?? "", label: h["label"]?.stringValue, about: h["about"]?.stringValue, read: h["read"]?.boolValue ?? true,
        run: h["run"]?.boolValue ?? false)
    }
    return Config.Rex(hosts: hosts, bin: o["bin"]?.stringValue)
  }
}
