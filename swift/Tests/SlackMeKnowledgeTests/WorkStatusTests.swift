// 진행 현황: who did what and what is in progress, from the repos' pull requests (a stub gh) and the Slack decisions
// log, without a model; only registered people (the owner without an entry) are written down, each with a monthly
// record. FAKE people, repos and links only.
import Foundation
import SlackMeKnowledge
import SlackMeTesting
import Testing

private let WT0 = 1_768_446_245_678  // 2026-01-15T03:04:05.678Z (the fixture's time zone is UTC)
private let BOT_POSTED_10 = 1_768_019_400_000.0  // 2026-01-10T04:30:00Z: the bot posted a review on shop #10
private let OWNER_SKIPPED_12 = 1_768_294_800_000.0  // 2026-01-13T09:00:00Z: a review job on #12 that posted nothing

private let SHOP_PRS = #"""
  [
    {"number":12,"title":"결제  재시도\n추가","author":{"login":"alice-gh","is_bot":false},"state":"OPEN","isDraft":false,
     "createdAt":"2026-01-05T01:00:00Z","updatedAt":"2026-01-14T10:00:00Z","mergedAt":null,"url":"https://github.com/acme/shop/pull/12",
     "reviewDecision":"REVIEW_REQUIRED",
     "latestReviews":[{"author":{"login":"bob"},"state":"COMMENTED","submittedAt":"2026-01-13T09:00:00Z"},
                      {"author":{"login":"alice-gh"},"state":"COMMENTED","submittedAt":"2026-01-13T09:30:00Z"},
                      {"author":{"login":"carol"},"state":"COMMENTED","submittedAt":"2026-01-11T00:00:00Z"}]},
    {"number":13,"title":"정산 배치 초안","author":{"login":"BOB","is_bot":false},"state":"OPEN","isDraft":true,
     "createdAt":"2025-12-20T00:00:00Z","updatedAt":"2026-01-12T00:00:00Z","mergedAt":null,"url":"https://github.com/acme/shop/pull/13",
     "reviewDecision":"","latestReviews":[]},
    {"number":10,"title":"로그인 개선","author":{"login":"alice-gh","is_bot":false},"state":"MERGED","isDraft":false,
     "createdAt":"2026-01-08T00:00:00Z","updatedAt":"2026-01-11T00:00:00Z","mergedAt":"2026-01-10T05:00:00Z",
     "url":"https://github.com/acme/shop/pull/10","reviewDecision":"APPROVED",
     "latestReviews":[{"author":{"login":"bob"},"state":"APPROVED","submittedAt":"2026-01-10T04:00:00Z"},
                      {"author":{"login":"owner-gh"},"state":"APPROVED","submittedAt":"2026-01-10T04:30:20Z"},
                      {"author":{"login":"carol"},"state":"APPROVED","submittedAt":"2026-01-10T04:31:00Z"},
                      {"author":{"login":"ci-helper[bot]"},"state":"APPROVED","submittedAt":"2026-01-10T04:00:00Z"}]},
    {"number":9,"title":"오래된 머지","author":{"login":"alice-gh","is_bot":false},"state":"MERGED","isDraft":false,
     "createdAt":"2025-12-28T00:00:00Z","updatedAt":"2026-01-02T00:00:00Z","mergedAt":"2025-12-30T05:00:00Z",
     "url":"https://github.com/acme/shop/pull/9","reviewDecision":"APPROVED",
     "latestReviews":[{"author":{"login":"carol"},"state":"DISMISSED","submittedAt":"2026-01-02T00:00:00Z"}]},
    {"number":8,"title":"닫힌 PR","author":{"login":"carol","is_bot":false},"state":"CLOSED","isDraft":false,
     "createdAt":"2026-01-03T00:00:00Z","updatedAt":"2026-01-09T00:00:00Z","mergedAt":null,"url":"https://github.com/acme/shop/pull/8",
     "reviewDecision":"","latestReviews":[]},
    {"number":7,"title":"Bump lib","author":{"login":"app/dependabot","is_bot":true},"state":"OPEN","isDraft":false,
     "createdAt":"2026-01-14T00:00:00Z","updatedAt":"2026-01-14T00:00:00Z","mergedAt":null,"url":"https://github.com/acme/shop/pull/7",
     "reviewDecision":"","latestReviews":[]}
  ]
  """#

private let DECISIONS = """
  # 결정·사실 기록

  Slack 채널에서 자동 추출한 기록이다.

  ## 2025-12-31
  - [할일] 오래된 할일 — Alice Kim · #dev · https://example.slack.com/archives/C0FAKE001/p1
  ## 2026-01-14
  - [변경] shop PR #12를 올렸다 — GitHub · #dev · https://example.slack.com/archives/C0FAKE001/p2
  - [할일] 배포 전에  설정 확인 — Alice Kim · #dev · https://example.slack.com/archives/C0FAKE001/p3
  - [사실] API는 200을 준다 — Bob · #dev · https://example.slack.com/archives/C0FAKE001/p4
  - [결정] 캐시는 매번 조회 — 정산 — bob · #ops · https://example.slack.com/archives/C0FAKE002/p5
  - [변경] 의존성 갱신 — Renovate [bot] · #dev · https://example.slack.com/archives/C0FAKE001/p6
  - [할일] 문서 정리 — Eve · #dev · https://example.slack.com/archives/C0FAKE001/p7
  - [결정] 리뷰는 금요일까지 — owner-slack · #dev · https://example.slack.com/archives/C0FAKE001/p9

  """

private let ROSTER = ["Alice: alice-gh, Alice Kim", "bob", "Dana"]
private let OWNER = WorkStatusText.Owner(name: "Owner", spellings: ["owner-slack", "owner-gh"])

private let BODY = """
  누가 무엇을 했고 무엇이 진행 중인지, 출처의 상태를 그대로 옮겼어요. 각 줄의 링크가 근거이고, 근거와 다르면 근거가 맞아요.
  정리한 뒤에 바뀐 것은 빠져 있을 수 있어요. 답할 때는 날짜를 같이 말하고, 지금 상태가 중요하면 링크로 확인해요.
  형식: `- [상태] 사람 · 무엇 (자세히) — 어디 · 날짜 · 링크`
  상태: 진행 중·초안 = 열린 PR · 끝남 = 머지된 PR · 리뷰 = 그 사람이 남긴 PR 리뷰(봇이 올림 = 봇이 그 계정으로 올린 리뷰) · 할일·결정·변경 = Slack에서 정리한 말(진행 여부는 원문을 확인)
  등록한 사람만 있어요(다른 사람의 일은 knowledge/decisions.md와 knowledge/history/*/prs에서 찾아요). 사람마다 지난 기록은 knowledge/team/<이름>/<YYYY-MM>.md에 달마다 쌓여요.
  못 읽은 레포: api — 이 레포의 PR은 빠져 있어요.

  ## Owner
  - [결정] Owner · 리뷰는 금요일까지 — #dev · 2026-01-14 · https://example.slack.com/archives/C0FAKE001/p9
  - [리뷰] Owner · 로그인 개선 (승인 · 봇이 올림) — shop PR #10 · 2026-01-10 · https://github.com/acme/shop/pull/10

  ## Alice
  - [진행 중] Alice · 결제 재시도 추가 (리뷰 대기) — shop PR #12 · 2026-01-14 · https://github.com/acme/shop/pull/12
  - [할일] Alice · 배포 전에 설정 확인 — #dev · 2026-01-14 · https://example.slack.com/archives/C0FAKE001/p3
  - [끝남] Alice · 로그인 개선 — shop PR #10 · 2026-01-10 · https://github.com/acme/shop/pull/10

  ## bob
  - [초안] bob · 정산 배치 초안 — shop PR #13 · 2026-01-12 · https://github.com/acme/shop/pull/13
  - [결정] bob · 캐시는 매번 조회 — 정산 — #ops · 2026-01-14 · https://example.slack.com/archives/C0FAKE002/p5
  - [리뷰] bob · 결제 재시도 추가 (의견) — shop PR #12 · 2026-01-13 · https://github.com/acme/shop/pull/12
  - [리뷰] bob · 로그인 개선 (승인) — shop PR #10 · 2026-01-10 · https://github.com/acme/shop/pull/10

  ## Dana
  - 최근 14일 동안 활동 없음

  """

/// BODY's lines by project: Shop (repo shop, channel #dev; members Dana, Alice, Zed), Ops (channel #ops), Empty;
/// 팀 전체 has a line of a channel in no project and the person listed nowhere else.
private let GROUPED_BODY = """
  누가 무엇을 했고 무엇이 진행 중인지, 출처의 상태를 그대로 옮겼어요. 각 줄의 링크가 근거이고, 근거와 다르면 근거가 맞아요.
  정리한 뒤에 바뀐 것은 빠져 있을 수 있어요. 답할 때는 날짜를 같이 말하고, 지금 상태가 중요하면 링크로 확인해요.
  형식: `- [상태] 사람 · 무엇 (자세히) — 어디 · 날짜 · 링크`
  상태: 진행 중·초안 = 열린 PR · 끝남 = 머지된 PR · 리뷰 = 그 사람이 남긴 PR 리뷰(봇이 올림 = 봇이 그 계정으로 올린 리뷰) · 할일·결정·변경 = Slack에서 정리한 말(진행 여부는 원문을 확인)
  등록한 사람만 있어요(다른 사람의 일은 knowledge/decisions.md와 knowledge/history/*/prs에서 찾아요). 사람마다 지난 기록은 knowledge/team/<이름>/<YYYY-MM>.md에 달마다 쌓여요.
  프로젝트별로 나눴어요: 프로젝트의 레포 PR과 채널의 Slack 줄이 그 프로젝트에 있어요(두 프로젝트에 넣은 레포·채널이면 둘 다에). 어느 프로젝트에도 없는 줄과 다른 곳에 없는 사람은 '팀 전체'에 있어요.
  못 읽은 레포: api — 이 레포의 PR은 빠져 있어요.

  ## 프로젝트: Shop
  레포 SHOP · 채널 #dev · 팀원 Dana, Alice, Zed

  ### Dana
  - 최근 14일 동안 활동 없음

  ### Alice
  - [진행 중] Alice · 결제 재시도 추가 (리뷰 대기) — shop PR #12 · 2026-01-14 · https://github.com/acme/shop/pull/12
  - [할일] Alice · 배포 전에 설정 확인 — #dev · 2026-01-14 · https://example.slack.com/archives/C0FAKE001/p3
  - [끝남] Alice · 로그인 개선 — shop PR #10 · 2026-01-10 · https://github.com/acme/shop/pull/10

  ### Zed
  - 최근 14일 동안 활동 없음

  ### Owner
  - [결정] Owner · 리뷰는 금요일까지 — #dev · 2026-01-14 · https://example.slack.com/archives/C0FAKE001/p9
  - [리뷰] Owner · 로그인 개선 (승인 · 봇이 올림) — shop PR #10 · 2026-01-10 · https://github.com/acme/shop/pull/10

  ### bob
  - [초안] bob · 정산 배치 초안 — shop PR #13 · 2026-01-12 · https://github.com/acme/shop/pull/13
  - [리뷰] bob · 결제 재시도 추가 (의견) — shop PR #12 · 2026-01-13 · https://github.com/acme/shop/pull/12
  - [리뷰] bob · 로그인 개선 (승인) — shop PR #10 · 2026-01-10 · https://github.com/acme/shop/pull/10

  ## 프로젝트: Ops
  채널 #ops

  ### bob
  - [결정] bob · 캐시는 매번 조회 — 정산 — #ops · 2026-01-14 · https://example.slack.com/archives/C0FAKE002/p5

  ## 프로젝트: Empty
  레포·채널·팀원을 아직 넣지 않은 프로젝트예요.
  - 최근 14일 동안 활동 없음

  ## 팀 전체
  어느 프로젝트에도 넣지 않은 레포·채널의 줄과, 다른 곳에 없는 사람이에요.

  ### bob
  - [할일] bob · 회고 준비 — #random · 2026-01-13 · https://example.slack.com/archives/C0FAKE003/p8

  ### Yuna
  - 최근 14일 동안 활동 없음

  """

private let PROJECTS = [
  Config.Project(name: "Shop", dirs: ["~/work/shop"], repos: ["SHOP"], channels: ["C0FAKE001"], members: ["Dana", "Alice: alice-gh, Alice Kim", "Zed: zed-gh"]),
  Config.Project(name: "Ops", channels: ["c0fake002"]),
  Config.Project(name: "Empty"),
]
private let RANDOM = WorkItem(
  state: .todo, actor: "bob", title: "회고 준비", place: "#random", day: "2026-01-13", url: "https://example.slack.com/archives/C0FAKE003/p8",
  channel: "C0FAKE003")

private let HEADER = "# 진행 현황\n\n정리: 2026-01-15 03:04 · 최근 14일(2026-01-01부터) · PR: 레포 2개 · Slack: 결정 기록에서 사람이 쓴 할일·결정·변경\n"

private let RECORD_HEAD = """
  Alice의 2026-01 기록이에요. 봇이 PR과 Slack 결정 기록에서 모아 쌓고, 이미 있는 줄은 지우지 않아요.
  형식: `- 날짜 [종류] 무엇 (자세히) — 어디 · 링크` · 열림·끝남 = 그 사람이 연 PR, 머지된 PR · 리뷰 = 그 사람이 남긴 PR 리뷰 · 할일·결정·변경 = Slack에서 정리한 말
  """

private let ALICE_RECORD = """
  # Alice · 2026-01

  \(RECORD_HEAD)

  - 2026-01-14 [할일] 배포 전에 설정 확인 — #dev · https://example.slack.com/archives/C0FAKE001/p3
  - 2026-01-10 [끝남] 로그인 개선 — shop PR #10 · https://github.com/acme/shop/pull/10
  - 2026-01-08 [열림] 로그인 개선 — shop PR #10 · https://github.com/acme/shop/pull/10
  - 2026-01-05 [열림] 결제 재시도 추가 — shop PR #12 · https://github.com/acme/shop/pull/12

  """

private final class WorkLogLines: @unchecked Sendable {
  private let lock = NSLock()
  private var lines: [String] = []
  func add(_ l: String) { lock.withLock { lines.append(l) } }
  var all: [String] { lock.withLock { lines } }
}

@Suite("진행 현황")
struct WorkStatusTests {
  static let utc = TimeZone(identifier: "UTC")!
  static let bot = [WorkStatusText.botKey("ACME/shop", 10): [BOT_POSTED_10]]

  static func shopItems() throws -> [WorkItem] {
    try WorkStatusText.prItems(SHOP_PRS, repo: "shop", slug: "acme/shop", since: "2026-01-01", timeZone: utc, botReviews: bot, ownerLogin: "OWNER-gh")
  }

  @Test("pull requests: open and draft, merged and opened in the window for the author, each review for its reviewer (the owner's the bot posted marked); bots, closed and old left out")
  func prItems() throws {
    let pr12 = "https://github.com/acme/shop/pull/12"
    let pr10 = "https://github.com/acme/shop/pull/10"
    #expect(
      try Self.shopItems() == [
        WorkItem(state: .open, actor: "alice-gh", title: "결제 재시도 추가", detail: "리뷰 대기", place: "shop PR #12", day: "2026-01-14", url: pr12, repo: "shop"),
        WorkItem(state: .opened, actor: "alice-gh", title: "결제 재시도 추가", place: "shop PR #12", day: "2026-01-05", url: pr12, repo: "shop"),
        WorkItem(state: .review, actor: "bob", title: "결제 재시도 추가", detail: "의견", place: "shop PR #12", day: "2026-01-13", url: pr12, repo: "shop"),
        WorkItem(state: .review, actor: "carol", title: "결제 재시도 추가", detail: "의견", place: "shop PR #12", day: "2026-01-11", url: pr12, repo: "shop"),
        WorkItem(state: .draft, actor: "BOB", title: "정산 배치 초안", place: "shop PR #13", day: "2026-01-12", url: "https://github.com/acme/shop/pull/13", repo: "shop"),
        WorkItem(state: .merged, actor: "alice-gh", title: "로그인 개선", place: "shop PR #10", day: "2026-01-10", url: pr10, repo: "shop"),
        WorkItem(state: .opened, actor: "alice-gh", title: "로그인 개선", place: "shop PR #10", day: "2026-01-08", url: pr10, repo: "shop"),
        WorkItem(state: .review, actor: "bob", title: "로그인 개선", detail: "승인", place: "shop PR #10", day: "2026-01-10", url: pr10, repo: "shop"),
        WorkItem(state: .review, actor: "owner-gh", title: "로그인 개선", detail: "승인 · 봇이 올림", place: "shop PR #10", day: "2026-01-10", url: pr10, repo: "shop"),
        WorkItem(state: .review, actor: "carol", title: "로그인 개선", detail: "승인", place: "shop PR #10", day: "2026-01-10", url: pr10, repo: "shop"),
      ], "a teammate's review in the bot's minutes is still the teammate's own")
    let plain = try WorkStatusText.prItems(SHOP_PRS, repo: "shop", slug: "acme/shop", since: "2026-01-01", timeZone: Self.utc, ownerLogin: "owner-gh")
    let byBot = { (items: [WorkItem]) in items.filter { ($0.detail ?? "").contains("봇이 올림") }.count }
    #expect(byBot(plain) == 0, "without the bot's record a review is the reviewer's own")
    let anyone = try WorkStatusText.prItems(SHOP_PRS, repo: "shop", slug: "acme/shop", since: "2026-01-01", timeZone: Self.utc, botReviews: Self.bot)
    #expect(byBot(anyone) == 0, "without the owner's login nothing is marked")
    #expect(throws: (any Error).self) { try WorkStatusText.prItems("{}", repo: "shop", slug: "acme/shop", since: "2026-01-01", timeZone: Self.utc) }
    #expect(
      WorkStatusText.prArgs(slug: "acme/shop", since: "2025-12-31") == [
        "pr", "list", "--repo", "acme/shop", "--state", "all", "--search", "updated:>=2025-12-31", "--limit", "200", "--json",
        "number,title,author,state,isDraft,createdAt,updatedAt,mergedAt,url,reviewDecision,latestReviews",
      ])
  }

  @Test("Slack: 할일·결정·변경 in the window under their author; apps (GitHub, [bot]) counted and left out; 사실 left out")
  func slack() {
    let r = WorkStatusText.slackItems(DECISIONS, since: "2026-01-01")
    #expect(r.apps == 2)
    #expect(
      r.items == [
        WorkItem(state: .todo, actor: "Alice Kim", title: "배포 전에 설정 확인", place: "#dev", day: "2026-01-14", url: "https://example.slack.com/archives/C0FAKE001/p3", channel: "C0FAKE001"),
        WorkItem(state: .decision, actor: "bob", title: "캐시는 매번 조회 — 정산", place: "#ops", day: "2026-01-14", url: "https://example.slack.com/archives/C0FAKE002/p5", channel: "C0FAKE002"),
        WorkItem(state: .todo, actor: "Eve", title: "문서 정리", place: "#dev", day: "2026-01-14", url: "https://example.slack.com/archives/C0FAKE001/p7", channel: "C0FAKE001"),
        WorkItem(
          state: .decision, actor: "owner-slack", title: "리뷰는 금요일까지", place: "#dev", day: "2026-01-14", url: "https://example.slack.com/archives/C0FAKE001/p9", channel: "C0FAKE001"),
      ])
    #expect(WorkStatusText.isApp(" GitHub ") && WorkStatusText.isApp("GitHub [BOT]") && !WorkStatusText.isApp("GitHub Fan"))

    // An older log line names its channel as a mention: the mention's own label, else the config's name, else as written.
    let older = "## 2026-01-14\n- [결정] a — Alice Kim · <#C0FAKE001> · https://example.slack.com/archives/C0FAKE001/p1\n"
    let names = ["C0FAKE001": "dev"]
    #expect(WorkStatusText.slackItems(older, since: "2026-01-01", channelNames: names).items.map(\.place) == ["#dev"])
    #expect(WorkStatusText.slackItems(older, since: "2026-01-01").items.map(\.place) == ["<#C0FAKE001>"])
    #expect(WorkStatusText.channelPlace("<#C0FAKE002|ops>", names: names) == "#ops" && WorkStatusText.channelPlace("#dev", names: names) == "#dev")
  }

  @Test("people: registered names in the config's order with their spellings, case folded; unnamed spellings only counted; long tails cut")
  func people() {
    let p = WorkStatusText.People(["Alice: alice-gh, Alice Kim", "  ", ": nobody", "Dana", "bob: dana, zoe", "ALICE: other"])
    #expect(p.registered == ["Alice", "Dana", "bob"], "a blank line, a nameless entry and a repeated name register nobody new")
    #expect(p.name("ALICE-GH") == "Alice" && p.name("alice kim") == "Alice" && p.name("nobody") == nil)
    #expect(p.name("other") == "Alice", "a name given again (another project's member, say) adds its spellings to the person")
    #expect(p.name("dana") == "Dana" && p.name("Zoe") == "bob", "a person's own name beats another entry's alias")
    let old = (1...30).map { n in
      WorkItem(state: .merged, actor: "dana", title: "t\(n)", place: "shop PR #\(n)", day: "2026-01-0\(n % 9 + 1)", url: "https://github.com/acme/shop/pull/\(n)")
    }
    let open = WorkItem(state: .open, actor: "DANA", title: "열림", place: "shop PR #99", day: "2025-12-01", url: "https://github.com/acme/shop/pull/99")
    let opened = WorkItem(state: .opened, actor: "dana", title: "열림", place: "shop PR #99", day: "2026-01-09", url: "https://github.com/acme/shop/pull/99")
    let zed = WorkItem(state: .todo, actor: "zed", title: "x", place: "#dev", day: "2026-01-03", url: "https://example.slack.com/archives/C0FAKE001/p9")
    let g = WorkStatusText.group(old + [open, opened, zed, zed], people: p)
    #expect(g.people.map(\.name) == ["Alice", "Dana", "bob"] && g.people[0].items.isEmpty && g.people[2].items.isEmpty)
    #expect(g.people[1].omitted == 5 && g.people[1].items.count == 26 && g.people[1].items[0] == open && g.people[1].items[1].day == "2026-01-09")
    #expect(!g.people[1].items.contains(opened), "열림 is the record's, not the status's")
    #expect(g.unregistered == [.init(name: "zed", lines: 2, lastDay: "2026-01-03")])

    // The owner: first under their own name, or folded into the entry that has their name or a spelling of theirs.
    let alone = WorkStatusText.People(["Alice"], owner: OWNER)
    #expect(alone.registered == ["Owner", "Alice"] && alone.name("OWNER-GH") == "Owner" && alone.name("owner-slack") == "Owner")
    let listed = WorkStatusText.People(["Alice", "Me: owner-slack"], owner: OWNER)
    #expect(listed.registered == ["Alice", "Me"] && listed.name("owner-gh") == "Me" && listed.name("owner") == nil)
    let byName = WorkStatusText.People(["owner: x"], owner: OWNER)
    #expect(byName.registered == ["owner"] && byName.name("owner-gh") == "owner" && byName.name("x") == "owner")
    #expect(WorkStatusText.People([], owner: .init(name: " ", spellings: ["x"])).registered.isEmpty)
  }

  @Test("work-status.md: registered people only, one listed even with nothing; the JSON names the spellings no entry names")
  func files() throws {
    let items = try Self.shopItems() + WorkStatusText.slackItems(DECISIONS, since: "2026-01-01").items
    let g = WorkStatusText.group(items, people: .init(ROSTER, owner: OWNER))
    #expect(g.unregistered == [.init(name: "carol", lines: 2, lastDay: "2026-01-11"), .init(name: "Eve", lines: 1, lastDay: "2026-01-14")])
    let s = WorkStatusText.Sources(days: 14, since: "2026-01-01", repos: 2, failedRepos: ["api"], slackLines: 4, appLines: 2)
    let body = WorkStatusText.body(g.people, s)
    #expect(body == BODY)
    #expect(WorkStatusText.markdown(body: body, s, at: "2026-01-15 03:04") == HEADER + BODY)
    let none = WorkStatusText.body([], .init(days: 7, since: "2026-01-08", repos: 0, slackLines: 0, appLines: 0))
    #expect(jsEndsWith(none, "<YYYY-MM>.md에 달마다 쌓여요.\n\n등록한 사람이 없어요.\n") && none.contains("knowledge/decisions.md와 knowledge/history/*/prs에서 찾아요"))
    let j = WorkStatusText.json(g.people, unregistered: g.unregistered, s, checkedAt: 5, changedAt: 4, bodySha: "sha", mark: "m")
    let o = try #require(j.objectValue)
    #expect(o["enabled"] == true && o["checkedAt"] == 5 && o["failedRepos"] == ["api"] && o["filtered"] == 0 && o["people"]?.arrayValue?.count == 4)
    #expect(o["unregistered"] == [["name": "carol", "lines": 2, "lastDay": "2026-01-11"], ["name": "Eve", "lines": 1, "lastDay": "2026-01-14"]])
    #expect(o["people"]?.arrayValue?.first?.objectValue?["name"] == "Owner")
    let first = try #require(o["people"]?.arrayValue?[1].objectValue?["items"]?.arrayValue?.first?.objectValue)
    #expect(first["state"] == "open" && first["label"] == "진행 중" && first["detail"] == "리뷰 대기" && first["day"] == "2026-01-14")
    #expect(o["people"]?.arrayValue?.last?.objectValue?["items"] == [])
  }

  @Test("the monthly record: an event once (a newer wording replaces it), newest day first, unreadable lines kept; safe folder names")
  func record() {
    let old = """
      # Alice · 2026-01

      (헤더는 다시 써요)

      - 2026-01-03 [끝남] 예전 일 — shop PR #5 · https://github.com/acme/shop/pull/5
      - 2026-01-13 [리뷰] 결제 재시도 추가 (의견) — shop PR #12 · https://github.com/acme/shop/pull/12
      - 직접 적은 메모

      """
    let merged = WorkStatusText.record(
      existing: old, name: "Alice", month: "2026-01",
      lines: [
        "- 2026-01-13 [리뷰] 결제 재시도 추가 (승인) — shop PR #12 · https://github.com/acme/shop/pull/12",
        "- 2026-01-14 [결정] 캐시는 매번 조회 — #ops · https://example.slack.com/archives/C0FAKE002/p5",
      ])
    #expect(
      merged == """
        # Alice · 2026-01

        \(RECORD_HEAD)

        - 2026-01-14 [결정] 캐시는 매번 조회 — #ops · https://example.slack.com/archives/C0FAKE002/p5
        - 2026-01-13 [리뷰] 결제 재시도 추가 (승인) — shop PR #12 · https://github.com/acme/shop/pull/12
        - 2026-01-03 [끝남] 예전 일 — shop PR #5 · https://github.com/acme/shop/pull/5
        - 직접 적은 메모

        """)
    let it = WorkItem(state: .review, actor: "bob", title: "t", detail: "의견", place: "shop PR #1", day: "2026-01-02", url: "https://github.com/acme/shop/pull/1")
    #expect(WorkStatusText.recordLine(it) == "- 2026-01-02 [리뷰] t (의견) — shop PR #1 · https://github.com/acme/shop/pull/1")
    #expect(WorkStatusText.folder("Alice Kim") == "Alice Kim" && WorkStatusText.folder("김 철수") == "김 철수")
    #expect(WorkStatusText.folder("../x/y") == "-x-y" && WorkStatusText.folder("a:b") == "a-b" && WorkStatusText.folder("  ") == "-")
  }

  @Test("the pass: the owner from gh and setup, gh per repo (a failed one named), the decisions log, the bot's reviews; a secret line left out; records kept; off removes only the status") @BotActor
  func pass() async throws {
    let w = try KnowledgeFixture.World(nowMs: WT0, env: ["APPROVER_NAME": "owner-slack"]) { cfg in
      cfg.repos = [.init(name: "shop", slug: "acme/shop"), .init(name: "api", slug: "acme/api")]
      cfg.workStatus.people = ROSTER
      cfg.principal.name = "Owner"
    }
    defer { w.remove() }
    let secret = "fake-known-value-" + String(repeating: "7", count: 12)
    try FS.mkdirp(w.knowledge)
    try FS.writeFile(
      JSPath.join(w.knowledge, "decisions.md"),
      DECISIONS + "- [결정] 토큰 \(secret) 교체 — Alice Kim · #ops · https://example.slack.com/archives/C0FAKE002/p8\n")
    let job: (Int, Double, String?) -> JSONValue = { n, at, note in
      var o: JSObject = [
        "id": .string("r\(n)"), "repo": "acme/shop", "number": .number(Double(n)), "status": "posted", "finishedAt": .number(at),
        "githubUrl": .string("https://github.com/acme/shop/pull/\(n)#pullrequestreview-\(n)"),
      ]
      if let note { o["note"] = .string(note) }
      return .object(o)
    }
    try FS.mkdirp(w.state)
    try FS.writeFile(
      JSPath.join(w.state, "reviews.json"), JSONWriter.stringify(["jobs": [job(10, BOT_POSTED_10, nil), job(12, OWNER_SKIPPED_12, "이미 승인됨")]]))
    let gh = HistoryStubRunner()
    let login = ["api", "user", "--jq", ".login"]
    gh.on({ $0 == "gh" && $1 == login }, .success("owner-gh\n"))
    gh.on({ $0 == "gh" && $1.contains("acme/shop") }, .success(SHOP_PRS))
    gh.on({ $0 == "gh" && $1.contains("acme/api") }, .failure(BotError("Command failed: gh pr list\nFAKE auth required")))
    let logs = WorkLogLines()
    let work = WorkStatus(ctx: w.ctx, runner: gh, log: { logs.add($0) })
    let md = JSPath.join(w.knowledge, WorkStatusText.file)
    let team = JSPath.join(w.knowledge, WorkStatusText.teamDir)

    await work.maybeRun(secrets: [secret])
    #expect(gh.calls.map { $0.args } == [login, WorkStatusText.prArgs(slug: "acme/shop", since: "2025-12-31"), WorkStatusText.prArgs(slug: "acme/api", since: "2025-12-31")])
    #expect(try FS.readText(md) == HEADER + BODY)
    let st = try #require(JsonStore("work-status.json", dir: w.state) { [:] }.read().objectValue)
    #expect(st["checkedAt"] == .number(Double(WT0)) && st["changedAt"] == .number(Double(WT0)) && st["slackLines"] == 5 && st["appLines"] == 2)
    #expect(st["filtered"] == 1 && st["unregistered"]?.arrayValue?.compactMap { $0["name"]?.stringValue } == ["carol", "Eve"])
    #expect(logs.all.contains { $0.contains("api PR을 못 읽었어요: Command failed: gh pr list") })
    #expect(logs.all.contains("진행 현황: 등록한 사람 4명 · 진행 중 2 · Slack 5줄 · 등록 안 된 이름 2개 · 못 읽은 레포 1개 · 걸러 낸 줄 1개"))
    #expect(logs.all.contains("팀원 기록: 파일 3개 갱신"))
    #expect(try FS.readText(JSPath.join(team, "Alice", "2026-01.md")) == ALICE_RECORD)
    let ownerRecord = try FS.readText(JSPath.join(team, "Owner", "2026-01.md"))
    #expect(ownerRecord.contains("- 2026-01-10 [리뷰] 로그인 개선 (승인 · 봇이 올림) — shop PR #10") && ownerRecord.contains("- 2026-01-14 [결정] 리뷰는 금요일까지 — #dev"))
    #expect(try FS.readText(JSPath.join(team, "bob", "2026-01.md")).contains("- 2026-01-13 [리뷰] 결제 재시도 추가 (의견) — shop PR #12"))
    #expect(!FS.exists(JSPath.join(team, "Dana")) && !FS.exists(JSPath.join(team, "carol")) && !FS.exists(JSPath.join(team, "Eve")))

    // Not due within the interval; due after it, and an unchanged body keeps the file (and its 정리 time) and the records.
    w.clock.advance(10 * 60_000)
    await work.maybeRun(secrets: [secret])
    #expect(gh.calls.count == 3)
    w.clock.advance(25 * 60_000)
    await work.maybeRun(secrets: [secret])
    #expect(gh.calls.count == 5, "the login is asked once per process")
    #expect(try FS.readText(md) == HEADER + BODY)
    let st2 = try #require(JsonStore("work-status.json", dir: w.state) { [:] }.read().objectValue)
    #expect(st2["checkedAt"] == .number(Double(WT0 + 35 * 60_000)) && st2["changedAt"] == .number(Double(WT0)))
    #expect(logs.all.filter { $0.hasPrefix("팀원 기록") }.count == 1)

    // A new process runs at once; turned off, the status goes (the dashboard learns it is off) and the records stay.
    var off = w.ctx
    off.cfg.workStatus.enabled = false
    await WorkStatus(ctx: off, runner: gh, log: { logs.add($0) }).maybeRun()
    #expect(!FS.exists(md) && gh.calls.count == 5 && FS.exists(JSPath.join(team, "Alice", "2026-01.md")))
    #expect(JsonStore("work-status.json", dir: w.state) { [:] }.read() == ["v": 1, "enabled": false])
  }

  @Test("projects: a line is each project's whose repo or channel it has; members listed even with nothing, then others with lines there; 팀 전체 has the rest and whoever is listed nowhere else")
  func projects() throws {
    let items = try Self.shopItems() + WorkStatusText.slackItems(DECISIONS, since: "2026-01-01").items + [RANDOM]
    let roster = WorkStatusText.People(ROSTER + ["Yuna"] + PROJECTS.flatMap(\.members), owner: OWNER)
    #expect(roster.registered == ["Owner", "Alice", "bob", "Dana", "Yuna", "Zed"] && roster.name("ZED-GH") == "Zed")
    let groups = WorkStatusText.groups(items, people: roster, projects: PROJECTS, channelNames: ["C0FAKE001": "dev", "C0FAKE002": "ops"])
    #expect(groups.map(\.project) == ["Shop", "Ops", "Empty", nil])
    #expect(groups[0].members == ["Dana", "Alice", "Zed"] && groups[0].channels == ["#dev"] && groups[1].channels == ["#ops"])
    #expect(WorkStatusText.channelLabel("C0FAKE009", names: [:]) == "C0FAKE009", "an id no name is known for stays as written")
    #expect(groups.map { $0.people.map(\.name) } == [["Dana", "Alice", "Zed", "Owner", "bob"], ["bob"], [], ["bob", "Yuna"]])
    let s = WorkStatusText.Sources(days: 14, since: "2026-01-01", repos: 2, failedRepos: ["api"], slackLines: 4, appLines: 2)
    let flat = WorkStatusText.group(items, people: roster)
    #expect(WorkStatusText.body(flat.people, s, groups: groups) == GROUPED_BODY)
    #expect(WorkStatusText.body(flat.people, s) == WorkStatusText.body(flat.people, s, groups: []), "no projects: one list, as before")
    #expect(WorkStatusText.groups(items, people: roster, projects: []) == [])

    // A repo or channel in two projects counts for both; a project with no one in 팀 전체 leaves it out.
    let both = [Config.Project(name: "A", repos: ["shop"]), Config.Project(name: "B", repos: ["shop"], channels: ["C0FAKE001", "C0FAKE002", "C0FAKE003"])]
    let g2 = WorkStatusText.groups(items, people: WorkStatusText.People(ROSTER), projects: both)
    #expect(g2.map(\.project) == ["A", "B", nil] && g2[0].people.map(\.name) == ["Alice", "bob"] && g2[1].people.map(\.name) == ["Alice", "bob"])
    #expect(g2[2].people.map(\.name) == ["Dana"] && g2[2].people[0].items.isEmpty, "Dana is in no project and has nothing: still listed")
    let g3 = WorkStatusText.groups(items, people: WorkStatusText.People(["Alice: alice-gh, Alice Kim"]), projects: both)
    #expect(g3.map(\.project) == ["A", "B"], "everyone is somewhere and no line is outside: no 팀 전체")

    // The JSON: groups beside the flat list (the counts), only with projects.
    let json = WorkStatusText.json(
      flat.people, unregistered: flat.unregistered, s, checkedAt: WT0, changedAt: WT0, bodySha: "x", mark: "m", groups: groups)
    let jg = try #require(json["groups"]?.arrayValue)
    #expect(jg.count == 4 && jg[0]["project"] == "Shop" && jg[3]["project"] == .null && jg[0]["members"] == ["Dana", "Alice", "Zed"])
    #expect(jg[0]["people"]?.arrayValue?.compactMap { $0["name"]?.stringValue } == ["Dana", "Alice", "Zed", "Owner", "bob"])
    #expect(json["people"]?.arrayValue?.count == 6)
    let plain = WorkStatusText.json(flat.people, unregistered: flat.unregistered, s, checkedAt: WT0, changedAt: WT0, bodySha: "x", mark: "m")
    #expect(plain["groups"] == nil)
  }

  @Test("the pass with projects: by project in the file and the JSON; the members' records kept; a project change reruns at once") @BotActor
  func passProjects() async throws {
    let w = try KnowledgeFixture.World(nowMs: WT0, env: ["APPROVER_NAME": "owner-slack"]) { cfg in
      cfg.repos = [.init(name: "shop", slug: "acme/shop")]
      cfg.workStatus.people = ["bob"]
      cfg.principal.name = "Owner"
      cfg.projects = [.init(name: "Shop", repos: ["shop"], members: ["Alice: alice-gh, Alice Kim", "Dana"])]
    }
    defer { w.remove() }
    try FS.mkdirp(w.knowledge)
    try FS.writeFile(JSPath.join(w.knowledge, "decisions.md"), DECISIONS)
    let gh = HistoryStubRunner()
    gh.on({ $0 == "gh" && $1 == ["api", "user", "--jq", ".login"] }, .success("owner-gh\n"))
    gh.on({ $0 == "gh" && $1.contains("acme/shop") }, .success(SHOP_PRS))
    let logs = WorkLogLines()
    let work = WorkStatus(ctx: w.ctx, runner: gh, log: { logs.add($0) })
    await work.maybeRun()
    let md = try FS.readText(JSPath.join(w.knowledge, WorkStatusText.file))
    #expect(md.contains("\n## 프로젝트: Shop\n레포 shop · 팀원 Alice, Dana\n\n### Alice\n- [진행 중] Alice · 결제 재시도 추가"))
    #expect(md.contains("\n## 팀 전체\n") && md.contains("\n### bob\n- [결정] bob · 캐시는 매번 조회 — 정산 — #ops"))
    #expect(logs.all.contains("진행 현황: 등록한 사람 4명 · 프로젝트 1개 · 진행 중 2 · Slack 4줄 · 등록 안 된 이름 2개"))
    let st = try #require(JsonStore("work-status.json", dir: w.state) { [:] }.read().objectValue)
    #expect(st["groups"]?.arrayValue?.map { $0["project"] } == ["Shop", .null] && st["people"]?.arrayValue?.count == 4)
    #expect(FS.exists(JSPath.join(w.knowledge, WorkStatusText.teamDir, "Alice", "2026-01.md")), "a member is registered: their record is kept")
    let calls = gh.calls.count
    var moved = w.ctx
    moved.cfg.projects[0].members.append("Zed")
    await WorkStatus(ctx: moved, runner: gh, log: { logs.add($0) }).maybeRun()
    let after = try FS.readText(JSPath.join(w.knowledge, WorkStatusText.file))
    #expect(gh.calls.count > calls && after.contains("\n### Zed\n- 최근 14일 동안 활동 없음"))
  }

  @Test("config: on by default (30 min, 14 days, no people); values parsed; an unknown key or a bad value refused")
  func config() throws {
    let d = Config.defaults.workStatus
    #expect(d.enabled && d.intervalMin == 30 && d.days == 14 && d.people.isEmpty)
    let c = try ConfigLoader.parse(text: #"{"workStatus":{"enabled":false,"days":7,"people":["Alice: alice-gh"]}}"#)
    #expect(!c.workStatus.enabled && c.workStatus.days == 7 && c.workStatus.intervalMin == 30 && c.workStatus.people == ["Alice: alice-gh"])
    #expect(throws: (any Error).self) { try ConfigLoader.parse(text: #"{"workStatus":{"days":0}}"#) }
    #expect(throws: (any Error).self) { try ConfigLoader.parse(text: #"{"workStatus":{"surprise":true}}"#) }
  }
}
