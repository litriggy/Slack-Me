// Every subcommand, in usage order. Owners edit only their own Commands+<letter>.swift.
import SlackMeKit

enum BotCommands {
  static var all: [BotCommand] { commandsC + commandsA + commandsD + commandsE + commandsO + commandsR + commandsT }
}
