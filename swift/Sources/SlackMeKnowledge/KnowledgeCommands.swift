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

  /// `history`: sync the repos (the caller's `sync`, C's repos), then export PRs, commits, profile and notes.
  public static func history(_ k: BotKnowledge, sync: () async throws -> Void, out: Print, err: Print) async -> Int32 {
    do {
      try await sync()
      try await k.exportHistory()
      out("history exported")
      return 0
    } catch {
      return fail(error, err)
    }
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

  /// `chat-decisions-seed`: queue the work sessions written since the bulk extraction.
  public static func chatDecisionsSeed(_ k: BotKnowledge, out: Print, err: Print) -> Int32 {
    do {
      out("큐에 추가: \(try k.chat.seedQueue())개")
      return 0
    } catch {
      return fail(error, err)
    }
  }

  /// `chat-decisions-dry <transcript.jsonl> <session cwd> [lastTurns]`: the decisions one session would add. Writes
  /// nothing.
  public static func chatDecisionsDry(_ k: BotKnowledge, args: [String], out: Print, err: Print) async -> Int32 {
    guard args.count >= 2, !args[0].isEmpty, !args[1].isEmpty else {
      err("사용법: chat-decisions-dry <transcript.jsonl> <session cwd> [lastTurns]")
      return 1
    }
    do {
      let r = try await k.chat.preview(file: args[0], cwd: args[1], lastTurns: args.count > 2 ? jsNumber(args[2]) : 40)
      out("project=\(r.project ?? "(업무 프로젝트 아님 → 건너뜀)") · 메시지 \(r.turns)개 → 결정 \(r.lines.count)개")
      for l in r.lines { out(l) }
      return 0
    } catch {
      return fail(error, err)
    }
  }

  /// `owner-backfill [days]`: seed owner memory from the owner's own channel messages of the last N days (default 14).
  public static func ownerBackfill(_ k: BotKnowledge, reader: any SlackReader, args: [String], out: Print, err: Print) async -> Int32 {
    do {
      let days = args.isEmpty ? 14 : jsNumber(args[0])
      let owner = try k.ctx.env.require("APPROVER_USER_ID")
      guard let iso = jsISOString(Double(k.ctx.clock.nowMs()) - days * 86_400_000) else { throw BotError("Invalid time value", name: "RangeError") }
      let after = jsSlice(iso, 0, 10)
      let found = try await reader.searchOwner(channels: k.ctx.cfg.trigger.channels, owner: owner, after: after)
      let mine = found.filter { k.ownerVoiceEligible($0, owner: owner) }
      k.captureOwnerMessages(mine.map { OwnerMessage(ts: $0.ts, channel: $0.channel, text: $0.text, link: $0.permalink) })
      out("found \(found.count), kept \(mine.count) owner messages since \(after)")
      try await k.maybeDistill()
      return 0
    } catch {
      return fail(error, err)
    }
  }

  public static let sessionMemoryUsage = "사용법: session-memory status | run | dry <transcript.jsonl> <session cwd> [--excerpt] | seed"

  /// `session-memory status | run | dry <transcript> <cwd> [--excerpt] | seed` (plan §11.G).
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
    case "run":
      let r = await s.run(secrets: secrets, force: true)
      switch r.outcome {
      case .disabled: err("작업 기록이 꺼져 있어요 (config sessionMemory.enabled)")
      case .noProjects: err("업무 프로젝트가 없어요 (config knowledge.chatDecisions.projects)")
      case .busy: err("다른 회차가 실행 중이에요")
      case .notDue, .ran:
        out("요약 \(r.chunks)회 · 기록 \(r.written.count)개 갱신" + (r.problems.isEmpty ? "" : " · 문제 \(r.problems.count)건 (\(r.problems[0]))"))
      }
      return r.outcome == .ran && r.problems.isEmpty ? 0 : 1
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
