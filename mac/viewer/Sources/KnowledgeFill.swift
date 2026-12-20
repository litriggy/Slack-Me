// 설정 › 팀 지식 › Claude로 채우기 (KnowledgeFillRow): one click copies a prompt for the owner's own Claude Code on this
// Mac, which has a shell, gh and the owner's connectors (Slack, Jira·Confluence, Notion). The prompt is built at the
// click from this install: what the knowledge has per part (KnowledgeGaps), where the config, 내 선호 and the save tool
// are, and the work-folder labels doc-import takes. The app runs nothing for it and writes nothing. Claude fills only the
// empty parts and only through slackme-save (a config patch, doc profile:<name>, doc-import); it shows the owner what it
// found before it confirms a protected path, and it never writes under workspace/knowledge (the bot rebuilds that). A
// config saved that way is applied like the app's own save (OutsideConfig, DashboardModel.applyOutsideConfig).

import AppKit
import SwiftUI

// MARK: - What the knowledge has

struct KnowledgeGaps: Equatable {
  enum Part: String, CaseIterable {
    case repos, projects, people, roles, preferences, docs

    var label: String {
      switch self {
      case .repos: "코드 레포"
      case .projects: "프로젝트"
      case .people: "등록한 사람"
      case .roles: "팀 역할"
      case .preferences: "내 선호"
      case .docs: "가져온 자료"
      }
    }
  }

  var repos: [String] = []
  var projects: [String] = []
  /// Registered people besides the owner: workStatus.people, then the projects' members, by name (the bot's order; the
  /// first spelling of a name kept).
  var people: [String] = []
  /// The list lines under a "팀 역할" heading of 내 선호.
  var roles = 0
  /// 내 선호 has a line of the owner's own: not a heading, not the template's intro or "(예)" examples, not 팀 역할.
  var preferences = false
  /// Imported documents (state/docs).
  var docs = 0

  var empty: [Part] {
    Part.allCases.filter {
      switch $0 {
      case .repos: repos.isEmpty
      case .projects: projects.isEmpty
      case .people: people.isEmpty
      case .roles: roles == 0
      case .preferences: !preferences
      case .docs: docs == 0
      }
    }
  }

  /// The parts that have something, for the row: "있음 · 코드 레포 7개 · 프로젝트 2개 · …" (nil: none has).
  var filled: String? {
    let parts: [String] = Part.allCases.compactMap {
      switch $0 {
      case .repos: repos.isEmpty ? nil : "코드 레포 \(repos.count)개"
      case .projects: projects.isEmpty ? nil : "프로젝트 \(projects.count)개"
      case .people: people.isEmpty ? nil : "등록한 사람 \(people.count)명"
      case .roles: roles == 0 ? nil : "팀 역할 \(roles)줄"
      case .preferences: preferences ? "내 선호" : nil
      case .docs: docs == 0 ? nil : "가져온 자료 \(docs)개"
      }
    }
    return parts.isEmpty ? nil : "있음 · " + parts.joined(separator: " · ")
  }

  /// The template's intro line (templates/owner-preferences.md): not the owner's own words.
  static let templateIntro = "봇이 나처럼 판단하고 말할 때 참고하는 메모예요. 자유롭게 적어 두세요."

  /// From the config object, 내 선호's text (nil: no file) and the number of imported documents.
  static func read(config: [String: Any], preferences text: String?, docs: Int) -> KnowledgeGaps {
    func names(_ v: Any?) -> [String] {
      ((v as? [Any]) ?? []).compactMap { (($0 as? [String: Any])?["name"] as? String).map(trim) }.filter { !$0.isEmpty }
    }
    var g = KnowledgeGaps(repos: names(config["repos"]), projects: names(config["projects"]), docs: docs)
    let owner = ((jsonGet(config, ["principal", "name"]) as? String).map(trim) ?? "").lowercased()
    var seen: Set<String> = owner.isEmpty ? [] : [owner]
    let members = ((config["projects"] as? [Any]) ?? []).flatMap { (($0 as? [String: Any])?["members"] as? [Any]) ?? [] }
    for case let line as String in ((jsonGet(config, ["workStatus", "people"]) as? [Any]) ?? []) + members {
      let name = trim(String(line.prefix { $0 != ":" }))
      if !name.isEmpty, seen.insert(name.lowercased()).inserted { g.people.append(name) }
    }
    (g.roles, g.preferences) = profile(text)
    return g
  }

  /// 내 선호's 팀 역할 lines, and whether it has a line of the owner's own (see `preferences`).
  static func profile(_ text: String?) -> (roles: Int, own: Bool) {
    var roles = 0, own = false, inRoles = false
    for raw in (text ?? "").components(separatedBy: .newlines) {
      let line = trim(raw)
      if line.hasPrefix("#") {
        inRoles = line.contains("팀 역할")
        continue
      }
      if line.isEmpty || line == templateIntro || line.contains("(예)") { continue }
      if !inRoles {
        own = true
      } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
        roles += 1
      }
    }
    return (roles, own)
  }

  private static func trim(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

  /// This install's: the config as 설정 read it, 내 선호 and state/docs.
  static func current(config: [String: Any]) -> KnowledgeGaps {
    let prefs = try? String(contentsOfFile: DocFile.find("preferences").path, encoding: .utf8)
    return read(config: config, preferences: prefs, docs: DocEntry.list(stateDir: stateDir.path).count)
  }
}

// MARK: - The prompt

enum KnowledgeFillPrompt {
  struct Context: Equatable {
    var owner: String
    var dataRoot: String
    var configFile: String
    /// The bot's state folder: work-status.json there has the spellings PRs and Slack showed ("unregistered").
    var stateFolder: String
    var preferencesFile: String
    /// slackme-save's name for 내 선호 ("profile:owner-preferences.md").
    var preferencesKey: String
    /// slackme-save beside the bot (nil: not found; the row then copies nothing).
    var saveTool: String?
    /// The work-folder labels doc-import takes now (WorkProjects.current), besides _team.
    var labels: [String]
    /// When the app looked ("2026-12-20 23:50"), and the day the PRs are read from ("2026-09-21").
    var now: String
    var since: String

    /// This install's, at the click.
    static func current(config: [String: Any], now: Date = Date()) -> Context {
      func fmt(_ f: String) -> DateFormatter {
        let d = DateFormatter()
        d.locale = Locale(identifier: "en_US_POSIX")
        d.dateFormat = f
        return d
      }
      let prefs = DocFile.find("preferences")
      let owner = (jsonGet(config, ["principal", "name"]) as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
      return Context(
        owner: owner.isEmpty ? "나" : owner, dataRoot: AppPaths.dataRoot, configFile: configURL.path, stateFolder: stateDir.path,
        preferencesFile: prefs.path,
        preferencesKey: prefs.saveKey ?? "profile:owner-preferences.md", saveTool: AppPaths.saveCommand()?.argv.first,
        labels: WorkProjects.current().map(\.label), now: fmt("yyyy-MM-dd HH:mm").string(from: now),
        since: fmt("yyyy-MM-dd").string(from: now.addingTimeInterval(-90 * 86_400)))
    }
  }

  static func build(_ g: KnowledgeGaps, _ c: Context) -> String {
    func list(_ xs: [String], _ unit: String, none: String) -> String {
      xs.isEmpty ? none : "\(xs.count)\(unit) (\(xs.prefix(12).joined(separator: ", "))\(xs.count > 12 ? ", …" : ""))"
    }
    let root = c.dataRoot
    let empty = g.empty
    var out: [String] = [
      "SlackMe의 팀 지식에서 비어 있는 곳을 채워 줘.",
      "SlackMe는 이 맥에서 내 이름(\(c.owner))으로 Slack 질문에 답하는 봇이야. 답할 때 아래 지식을 읽어.",
      "이 일은 이 맥의 Claude Code에서 해야 해: 셸과 gh, 내 커넥터(Slack, Jira·Confluence, Notion)를 같이 써.",
      "",
      "## 지금 상태 (SlackMe 앱이 \(c.now)에 본 것)",
      "- 코드 레포: \(list(g.repos, "개", none: "비어 있음"))",
      "- 프로젝트: \(list(g.projects, "개", none: "비어 있음"))",
      "- 등록한 사람 (나 말고, 프로젝트 팀원 포함): \(list(g.people, "명", none: "없음"))",
      "- 팀 역할 (내 선호의 \"팀 역할\" 절): \(g.roles == 0 ? "없음" : "\(g.roles)줄")",
      "- 내 선호: \(g.preferences ? "내가 쓴 줄 있음" : "예시 줄뿐")",
      "- 가져온 자료: \(g.docs)개",
      empty.isEmpty
        ? "비어 있는 곳은 없어. 빠진 프로젝트·사람·역할·자료가 있는지만 찾아서 제안해 줘. 저장은 내가 고른 것만 해."
        : "채울 곳: \(empty.map(\.label).joined(separator: ", "))",
      "",
      "## 지킬 것",
      "- 비어 있는 곳만 채워. 이미 있는 값은 바꾸거나 지우지 말고, 더하면 좋을 것은 끝에 제안으로만 적어.",
      "- 확인한 것만 넣어. 근거 없이 사람·역할·프로젝트를 만들지 마. 누군지 모르는 계정(봇, 공용 계정, 프로필을 못 찾은 아이디)은 넣지 말고 나에게 물어 봐.",
      "- 내가 참여하지 않는 프로젝트는 넣지 마. 헷갈리면 물어 봐.",
      "- 전화번호, 개인 이메일, 주소, DM 내용은 어디에도 옮기지 마. 토큰·비밀번호·키가 보이면 옮기지 말고 그런 게 있었다고만 말해.",
      "- `\(root)/.env`, Keychain, 토큰 파일은 읽지 마.",
      "- SlackMe 파일을 직접 고치지 마. 특히 `\(root)/workspace/knowledge` 아래는 봇이 다시 만드는 곳이라 써도 사라지거나 덮어써져. 저장은 아래 저장 도구로만 해 (요청 JSON을 담을 임시 파일은 괜찮아).",
      "",
      "## 1. 지금 값 읽기",
      "- 설정 (JSON, 비밀은 여기 없어): `cat \"\(c.configFile)\"`",
      "- 내 선호: `cat \"\(c.preferencesFile)\"`",
      "",
      "## 2. 근거 모으기",
      "쓸 수 있는 곳만 써. 없거나 연결 안 된 곳은 건너뛰고 끝에 알려 줘.",
      "- SlackMe가 이미 본 이름: `cat \"\(c.stateFolder)/work-status.json\"`의 \"unregistered\"에 PR과 Slack에 찍힌 표기와 줄 수가 그대로 있어. 봇은 표기 전체가 같아야 한 사람으로 묶으니, 사람을 넣을 때 그 사람의 표기를 별칭으로 그대로 옮겨 (Slack 표기는 보통 실명 칸 전체, 예: \"이름 성 - GitHub아이디\").",
      "- Claude Code 작업 기록: `~/.claude/projects/` 아래 폴더 하나가 작업 폴더 하나야 (경로의 `/` 같은 기호를 `-`로 바꾼 이름, 정확한 경로는 그 안 세션 파일 `*.jsonl`의 \"cwd\" 값). 세션이 있는 폴더가 내가 실제로 일하는 곳이야. 홈 폴더 자체는 빼.",
      "- 이 맥의 git 사본: 그 작업 폴더에서 `git -C <폴더> remote get-url origin`으로 GitHub 레포를 알아내.",
      "- GitHub (`gh`가 로그인돼 있으면): 그 레포들에서 \(c.since) 이후 PR의 작성자와 리뷰어. 예: `gh pr list -R <owner/repo> --state all --search \"updated:>=\(c.since)\" --limit 200 --json author,reviews`. dependabot 같은 봇은 빼.",
      "- Slack (커넥터가 있으면): 설정 `trigger.channels`의 채널 이름과 거기서 말하는 사람, 그 사람들의 프로필(표시 이름, 실명, 직함). 실명 칸이 \"이름 - GitHub아이디\" 꼴이면 그게 Slack과 GitHub를 잇는 근거야.",
      "- Jira·Confluence (커넥터가 있으면): 내가 속한 보드, 지금 스프린트의 목표, 담당자별 이슈.",
      "- Notion (커넥터가 있으면): 프로젝트 문서와 회의록.",
      "",
      "## 3. 무엇을 어떻게 채우나 (비어 있는 곳만, 이 순서로 저장)",
      "1. 코드 레포 `repos`: `[{\"name\": \"<짧은 이름>\", \"slug\": \"<owner/repo>\", \"branch\": \"<기본 브랜치>\"}]`. 내 작업 기록이나 PR이 있는 레포만.",
      "2. 프로젝트 `projects`: `[{\"name\": \"…\", \"dirs\": [\"~/…\"], \"repos\": [\"…\"], \"channels\": [\"…\"], \"members\": [\"…\"]}]`",
      "   - name: 팀이 부르는 이름 (스프린트 목표, 채널 이름, 레포 이름에서 찾아)",
      "   - dirs: 세션이 있는 작업 폴더 (`~/…` 꼴)",
      "   - repos: 설정 `repos`에 있는 name만",
      "   - channels: 설정 `trigger.channels`에 있는 채널 ID만",
      "   - members: 한 줄에 한 명, \"이름: 별칭, 별칭\". 별칭은 \"unregistered\"에 있는 그 사람의 표기(Slack 실명 칸 전체, GitHub 아이디)를 그대로 써. 그 프로젝트 레포에 PR이나 리뷰를 남긴 사람만. 나는 넣지 마 (나는 저절로 들어가).",
      "3. 등록한 사람 `workStatus.people`: 프로젝트 팀원은 아니지만 기록할 사람 (여러 프로젝트에 걸친 리드처럼). 줄 꼴은 members와 같아. \"unregistered\"에 내 표기(Slack 실명 칸, 내 GitHub 아이디)가 있으면 \"\(c.owner): <그 표기들>\" 줄도 넣어.",
      "4. 팀 역할 (내 선호 문서): \"## 팀 역할\" 절이 없으면 문서 끝에 더해. Slack 직함이나 Jira에서 확인한 역할만 \"- 이름: 역할\" 줄로 쓰고 (직함은 읽기 좋게 줄여서), 문서의 다른 줄은 그대로 둬.",
      "5. 내 선호 (예시 줄뿐일 때): 내가 채널에 쓴 Slack 메시지에서 두 번 이상 보이는 답하는 방식, 기술 판단, 남이 부탁할 때 하지 않는 것을 근거와 함께 제안해 (DM, 봇이나 Claude가 쓴 글은 빼). Claude Code에 준 작업 지침(CLAUDE.md, 프로젝트 메모)은 쓰지 마: 이 문서는 Slack 답변 자료가 돼. 내가 고른 것만 \"(예)\" 줄 대신 넣어.",
      "6. 가져온 자료: Jira 보드와 Notion 문서에서 프로젝트마다 목표, 진행 중인 일, 담당자, 날짜를 마크다운으로 정리해 가져와. 원문에 있는 것만 적고, 네 짐작은 빼거나 \"(추정)\"이라고 적어. 출처 링크는 커넥터가 준 주소만 쓰고 만들어 내지 마.",
      "",
      "## 4. 저장하기",
    ]
    if let save = c.saveTool {
      let labels = c.labels.isEmpty ? "아직 없음" : c.labels.joined(separator: ", ")
      out += [
        "저장 도구는 stdin으로 JSON 하나를 받고 stdout에 JSON 한 줄로 답해. 늘 데이터 폴더를 같이 줘:",
        "`SLACKME_DATA_ROOT=\"\(root)\" \"\(save)\" < 요청.json`",
        "- baseSha는 저장하기 바로 전에 다시 구해 (`shasum -a 256 \"<파일>\"`의 앞 64자, 파일이 없으면 빈 내용의 값). 내가 앱에서 같이 저장할 수 있어.",
        "- 설정: `{\"kind\":\"config\",\"mode\":\"patch\",\"baseSha\":\"<설정 파일의 sha256>\",\"changes\":[{\"path\":[\"projects\"],\"value\":[…]}],\"confirmedPaths\":[]}`",
        "- 내 선호: `{\"kind\":\"doc\",\"file\":\"\(c.preferencesKey)\",\"baseSha\":\"<내 선호 파일의 sha256>\",\"text\":\"<문서 전체>\"}`",
        "- 자료: `{\"kind\":\"doc-import\",\"title\":\"…\",\"docKind\":\"other\",\"project\":\"<라벨>\",\"sourceName\":\"<이름>.md\",\"text\":\"<마크다운>\"}`",
        "  - docKind: 설계 문서는 \"design\", 회의록은 \"meeting\", 그 밖은 \"other\".",
        "  - project: 작업 폴더 라벨이야 (홈 아래 경로의 `/`를 `-`로 바꾼 것. 지금 있는 라벨: \(labels)). 작업 폴더가 없는 프로젝트나 팀 전체 자료는 \"_team\". 새 프로젝트의 라벨은 그 프로젝트를 저장한 뒤에 쓸 수 있어.",
        "- 답에 `needsConfirm`이 오면: 저장할 값과 근거를 표로 보여 주고 내 답을 기다려. 내가 좋다고 하면 그 경로들을 `confirmedPaths`에 넣어 같은 요청을 다시 보내.",
        "- `\"ok\": false`면 `error`를 읽고 고쳐서 다시 해. 같은 오류가 두 번 나면 멈추고 알려 줘.",
      ]
    } else {
      out.append("SlackMe의 저장 도구(slackme-save)를 찾지 못했어 (앱을 다시 설치해야 해). 아무것도 저장하지 말고, 찾은 것을 위 꼴로 정리해서 보여 주기만 해.")
    }
    out += [
      "",
      "## 5. 끝나면",
      "무엇을 어떤 근거로 넣었는지, 넣지 않은 후보와 그 이유, 건너뛴 곳을 짧게 알려 줘.",
      "설정이 바뀌면 SlackMe 앱이 알아채고 봇이 쉴 때 다시 시작해. 봇을 직접 끄거나 켜지 마.",
    ]
    return out.joined(separator: "\n") + "\n"
  }
}

// MARK: - 설정 › 팀 지식's row

struct KnowledgeFillRow: View {
  @Environment(\.palette) var p
  @ObservedObject var s: SettingsModel
  @State private var copiedAt: Date?
  @State private var preview: String?

  var body: some View {
    let g = KnowledgeGaps.current(config: s.original)
    let canSave = AppPaths.saveCommand() != nil
    VStack(alignment: .leading, spacing: 0) {
      HStack(alignment: .top, spacing: 16) {
        VStack(alignment: .leading, spacing: 3) {
          Text("Claude로 채우기").font(TS.body).foregroundStyle(p.fg)
          Text(
            "비어 있는 지식을 내 Claude Code가 작업 기록 · GitHub · Slack · Jira · Notion에서 찾아 채우게 하는 프롬프트예요. 이 맥의 터미널에서 연 Claude Code에 붙여 넣어요 · claude.ai 대화창은 이 맥의 파일을 못 써요"
          )
          .font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: 260, alignment: .leading)
        Spacer(minLength: 0)
        VStack(alignment: .trailing, spacing: 6) {
          Text(g.empty.isEmpty ? "비어 있는 곳 없음" : "비어 있음 · \(g.empty.map(\.label).joined(separator: " · "))")
            .font(TS.label).foregroundStyle(p.fg).multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
          if let f = g.filled {
            Text(f).font(TS.caption).foregroundStyle(p.mutedFg).multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
          }
          HStack(spacing: 4) {
            TextButton(text: preview == nil ? "보기" : "닫기") { preview = preview == nil ? prompt(g) : nil }
            TextButton(text: "프롬프트 복사", icon: "doc.on.doc") { copy(g) }.disabled(!canSave)
          }
          if !canSave {
            Text("앱 안의 저장 도구(slackme-save)를 찾지 못했어요 · 앱을 다시 설치해 주세요")
              .font(TS.caption).foregroundStyle(p.warning).multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
          } else if let t = copiedAt {
            Text("\(timeFmt.string(from: t)) 복사함 · 붙여 넣으면 찾은 것을 보여 주고, 좋다고 하면 저장해요 · 설정이 바뀌면 봇이 쉴 때 다시 시작해요")
              .font(TS.caption).foregroundStyle(p.mutedFg).multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
          }
        }
        .frame(maxWidth: 360, alignment: .trailing)
      }
      .padding(.horizontal, 16).padding(.vertical, 12)
      if let text = preview {
        ScrollView {
          Text(text).font(.system(size: 11, design: .monospaced)).foregroundStyle(p.fg).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading).padding(10)
        }
        .frame(height: 260)
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(p.surfaceBorder, lineWidth: 1))
        .padding(.horizontal, 16).padding(.bottom, 12)
      }
    }
  }

  private func prompt(_ g: KnowledgeGaps) -> String { KnowledgeFillPrompt.build(g, .current(config: s.original)) }

  private func copy(_ g: KnowledgeGaps) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(prompt(g), forType: .string)
    copiedAt = Date()
  }
}

// MARK: - A config saved outside the app

/// A config file changed outside the app (the owner's Claude through slackme-save, an editor) is applied like the app's
/// own save: 설정 reads it again and the bot restarts when idle. Only a file that differs from the one 설정 last read
/// (every save of the app's own reads it again at once), that is a JSON object, while no save of the app's own runs, and
/// once it has not been written for `settle` seconds.
enum OutsideConfig {
  static let settle: TimeInterval = 5

  static func changed(sha: String, applied: String?, modified: Date?, now: Date, saving: Bool, isObject: Bool) -> Bool {
    guard let applied, !applied.isEmpty, sha != applied, !saving, isObject, let modified else { return false }
    return now.timeIntervalSince(modified) >= settle
  }
}

#if SLACKME_SELFTEST
/// `SlackMe --knowledge-prompt <out> [--save-tool <path>]`: the prompt the row copies, for this install's data root
/// (SLACKME_DATA_ROOT); `saveTool` names a slackme-save for a test build, which carries none.
func knowledgePrompt(_ out: String, saveTool: String?) -> Bool {
  guard let data = FileManager.default.contents(atPath: configURL.path),
    let config = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  else { return false }
  var ctx = KnowledgeFillPrompt.Context.current(config: config)
  if let saveTool { ctx.saveTool = saveTool }
  let text = KnowledgeFillPrompt.build(.current(config: config), ctx)
  return (try? text.write(toFile: out, atomically: true, encoding: .utf8)) != nil
}

/// `SlackMe --outside-config-test` (SLACKME_TEST_CONFIG: a scratch config it changes): with no window open, the
/// dashboard model notices a config written behind it (dated 10 s back) within its 5 s check, and 설정 reads it again.
@MainActor func outsideConfigTest() -> Bool {
  guard Env.test("CONFIG") != nil else {
    print("outside config: SLACKME_TEST_CONFIG must name a scratch config (this test changes it)")
    return false
  }
  let path = configURL.path
  guard let data = FileManager.default.contents(atPath: path), var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  else { return false }
  let model = DashboardModel(store: Store(live: false))
  guard model.settings.sha == sha256Hex(data) else {
    print("outside config: 설정 did not read the file")
    return false
  }
  var ws = obj["workStatus"] as? [String: Any] ?? [:]
  let days = ((ws["days"] as? Int) ?? 14) + 1
  ws["days"] = days
  obj["workStatus"] = ws
  guard let changed = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
    (try? changed.write(to: URL(fileURLWithPath: path))) != nil
  else { return false }
  try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-10)], ofItemAtPath: path)
  let until = Date().addingTimeInterval(8)
  while Date() < until && model.settings.sha != sha256Hex(changed) { RunLoop.main.run(until: Date().addingTimeInterval(0.25)) }
  let ok = model.settings.sha == sha256Hex(changed) && jsonGet(model.settings.original, ["workStatus", "days"]) as? Int == days
  print(ok ? "outside config: read again with no window open" : "outside config: NOT noticed")
  return ok
}

func knowledgeFillSelftest(_ check: (String, Bool) -> Void) {
  let template = "# 내 선호\n\n\(KnowledgeGaps.templateIntro)\n\n- 답할 때: (예) 짧게 결론부터\n- 기술 판단: (예) 안전이 먼저\n"
  let all = KnowledgeGaps.Part.allCases
  check("knowledge gaps: a new install has every part empty", KnowledgeGaps.read(config: ["principal": ["name": "Alice"]], preferences: template, docs: 0).empty == all)
  check("knowledge gaps: no 내 선호 file is as empty as the template", KnowledgeGaps.read(config: [:], preferences: nil, docs: 0).empty == all)
  let rolesSection = "\n## 팀 역할\n\n알려 준 역할이에요.\n\n- Bob: 리드\n- Carol: CTO\n"
  let roles = template + rolesSection
  check("knowledge gaps: 팀 역할 lines are roles, not the owner's own preferences", KnowledgeGaps.profile(roles) == (2, false))
  check("knowledge gaps: a line of the owner's own counts, a heading or an example does not",
    KnowledgeGaps.profile(template + "- 답할 때: 결론부터\n").own && !KnowledgeGaps.profile("# 내 선호\n## 팀 역할\n").own)
  let cfg: [String: Any] = [
    "principal": ["name": "Alice"],
    "repos": [["name": "shop", "slug": "fake-org/shop", "branch": "main"]],
    "projects": [["name": "Shop", "dirs": ["~/work/shop"], "repos": ["shop"], "members": ["Bob: Bob Fake - fakebob", "alice: me"]], ["dirs": ["~/x"]]],
    "workStatus": ["people": ["Alice: Alice Fake - fakealice", "Carol: fakecarol", "bob"]],
  ]
  let full = KnowledgeGaps.read(config: cfg, preferences: template + "- 답할 때: 결론부터\n" + rolesSection, docs: 2)
  check("knowledge gaps: people by name, the owner left out, the first spelling kept", full.people == ["Carol", "bob"])
  check("knowledge gaps: a project without a name is not a project", full.projects == ["Shop"] && full.repos == ["shop"])
  check("knowledge gaps: nothing empty", full.empty.isEmpty && full.filled == "있음 · 코드 레포 1개 · 프로젝트 1개 · 등록한 사람 2명 · 팀 역할 2줄 · 내 선호 · 가져온 자료 2개")
  check("knowledge gaps: all empty → nothing to list as there", KnowledgeGaps().filled == nil)

  let ctx = KnowledgeFillPrompt.Context(
    owner: "Alice", dataRoot: "/tmp/fake data", configFile: "/tmp/fake data/config/slackme.json", stateFolder: "/tmp/fake data/state",
    preferencesFile: "/tmp/fake data/profile/owner-preferences.md", preferencesKey: "profile:owner-preferences.md",
    saveTool: "/Applications/Fake.app/Contents/MacOS/slackme-save", labels: ["work-shop"], now: "2026-12-20 23:50", since: "2026-09-21")
  let empty = KnowledgeGaps.read(config: [:], preferences: nil, docs: 0)
  let text = KnowledgeFillPrompt.build(empty, ctx)
  check("knowledge prompt: the save tool with its data root, and the files, quoted",
    text.contains("`SLACKME_DATA_ROOT=\"/tmp/fake data\" \"/Applications/Fake.app/Contents/MacOS/slackme-save\" < 요청.json`")
      && text.contains("`cat \"/tmp/fake data/config/slackme.json\"`") && text.contains("`cat \"/tmp/fake data/profile/owner-preferences.md\"`"))
  check("knowledge prompt: every empty part is asked for", text.contains("채울 곳: " + all.map(\.label).joined(separator: ", ")))
  check("knowledge prompt: the routes (config patch, doc profile:, doc-import with its labels) and the owner's confirm",
    ["\"kind\":\"config\"", "\"file\":\"profile:owner-preferences.md\"", "\"kind\":\"doc-import\"", "지금 있는 라벨: work-shop", "\"_team\"",
     "needsConfirm", "confirmedPaths", "updated:>=2026-09-21", "내 이름(Alice)"].allSatisfy(text.contains))
  check("knowledge prompt: aliases are the spellings the bot saw (work-status.json's unregistered), as they are",
    text.contains("`cat \"/tmp/fake data/state/work-status.json\"`의 \"unregistered\"") && text.contains("\"Alice: <그 표기들>\""))
  check("knowledge prompt: 내 선호 from the owner's own channel messages only; documents without made-up links or guesses",
    text.contains("CLAUDE.md, 프로젝트 메모)은 쓰지 마") && text.contains("만들어 내지 마") && text.contains("(추정)"))
  check("knowledge prompt: never .env, never under workspace/knowledge, never the bot itself",
    text.contains("`/tmp/fake data/.env`") && text.contains("`/tmp/fake data/workspace/knowledge`") && text.contains("봇을 직접 끄거나 켜지 마"))
  let none = KnowledgeFillPrompt.build(full, ctx)
  check("knowledge prompt: nothing empty → suggestions only", none.contains("비어 있는 곳은 없어") && !none.contains("채울 곳:") && none.contains("프로젝트: 1개 (Shop)"))
  var noTool = ctx
  noTool.saveTool = nil
  let shown = KnowledgeFillPrompt.build(empty, noTool)
  check("knowledge prompt: no save tool → it saves nothing", shown.contains("아무것도 저장하지 말고") && !shown.contains("needsConfirm"))

  let t0 = Date(timeIntervalSince1970: 1_000_000)
  func outside(_ sha: String, _ applied: String?, age: TimeInterval?, saving: Bool = false, object: Bool = true) -> Bool {
    OutsideConfig.changed(sha: sha, applied: applied, modified: age.map { t0.addingTimeInterval(-$0) }, now: t0, saving: saving, isObject: object)
  }
  check("outside config: a settled change is applied", outside("b", "a", age: 6))
  check("outside config: not the file 설정 read, not a fresh write, not during a save of the app's own",
    !outside("a", "a", age: 60) && !outside("b", "a", age: 1) && !outside("b", "a", age: 60, saving: true))
  check("outside config: not a broken file, not before 설정 has read one, not without a time",
    !outside("b", "a", age: 60, object: false) && !outside("b", nil, age: 60) && !outside("b", "", age: 60) && !outside("b", "a", age: nil))
}
#endif
