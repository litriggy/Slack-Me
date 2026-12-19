// The bodies of agent D's `slackme-bot` commands (cli.ts cases), here so the tests can run them; Commands+D.swift only
// builds the collaborators. Output goes through `out` (stdout) and `err` (stderr); the result is the exit code (a TS
// uncaught throw exits 1 with its message).
import Foundation
import SlackMeKit

@BotActor
public enum KnowledgeCommands {
  public typealias Print = @Sendable (String) -> Void

  static func fail(_ e: any Error, _ err: Print) -> Int32 {
    err(jsMessage(e))
    return 1
  }

  /// `digest`: one digest of every knowledge channel since its cursor (knowledge.ts digestOnce).
  public static func digest(_ k: BotKnowledge, reader: any ChannelHistoryReader, out: Print, err: Print) async -> Int32 {
    do {
      out("\(try await k.decisions.digestOnce(reader))건 기록")
      return 0
    } catch {
      return fail(error, err)
    }
  }

  public static let sessionMemoryUsage = "사용법: session-memory status | dry <transcript.jsonl> <session cwd> [--excerpt] | seed"

  /// `session-memory status | dry <transcript> <cwd> [--excerpt] | seed`.
  public static func sessionMemory(_ k: BotKnowledge, args: [String], secrets: [String], out: Print, err: Print) async -> Int32 {
    let s = k.sessions
    switch args.first {
    case "status":
      out(s.status())
      return 0
    case "seed":
      do {
        out("최근 \(k.ctx.cfg.sessionMemory.keepDays)일의 업무 세션 \(try s.seed())개를 다음 회차부터 기록해요")
        return 0
      } catch {
        return fail(error, err)
      }
    case "dry":
      let rest = args.dropFirst().filter { $0 != "--excerpt" }
      guard rest.count >= 2 else {
        err(sessionMemoryUsage)
        return 1
      }
      do {
        out(try await s.dry(transcript: rest[rest.startIndex], cwd: rest[rest.startIndex + 1], excerptOnly: args.contains("--excerpt"), secrets: secrets))
        return 0
      } catch {
        return fail(error, err)
      }
    default:
      err(sessionMemoryUsage)
      return 1
    }
  }
}
