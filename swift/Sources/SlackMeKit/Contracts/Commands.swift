// `slackme-bot <command>`: every wave-1 owner registers its subcommands in its own file of the slackme-bot target
// (Commands+A.swift … Commands+F.swift); main.swift dispatches through BotCommands.all.

/// What a subcommand gets.
public struct CommandContext: Sendable {
  public var paths: Paths
  public var env: BotEnv
  /// Arguments after the command name.
  public var args: [String]
  public init(paths: Paths, env: BotEnv, args: [String]) {
    self.paths = paths
    self.env = env
    self.args = args
  }
}

/// One subcommand. `run` returns the process exit code.
public struct BotCommand: Sendable {
  public var name: String
  /// One line for the usage text.
  public var usage: String
  public var run: @Sendable (CommandContext) async -> Int32
  public init(name: String, usage: String, run: @escaping @Sendable (CommandContext) async -> Int32) {
    self.name = name
    self.usage = usage
    self.run = run
  }
}
