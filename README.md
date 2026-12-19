# SlackMe

Slack에서 **나 대신, 내 말투로** 답해 주는 macOS 메뉴 막대 앱이에요. 내가 등록한 레포의 최신 코드와 내가 남긴 결정을 근거로 답하고, 보내기 전 단계마다 안전장치를 둬요.

*A macOS menu-bar app that answers Slack messages as you, in your own voice, grounded in your repositories and your recorded decisions — with guard rails on everything it sends.*

## 하는 일

- **실시간 답장** — Slack 데스크톱 알림을 감지해서 바로 답해요(전체 디스크 접근 권한 필요). 감지가 꺼져 있으면 주기적으로 확인해요. Slack 읽기·쓰기는 기본으로 내 claude.ai Slack 커넥터로 해요(Slack 사용자 토큰으로 직접 연결할 수도 있어요 — 아래 "Slack 연결").
- **내 판단과 말투** — 내가 채널에 쓴 글에서 말투와 최근 입장을 배우고, 내 선호 메모와 가져온 자료(작업 노트·문서)를 참고해서 답해요. 지금은 한국어로 답해요.
- **작업 기록 (선택)** — 내 Claude Code 작업 세션에서 결정을 뽑아 모아요. 켜면(기본은 꺼짐) 세션마다 결정·결과·과정을 정리한 기록도 남기고, 그 기록을 답의 근거로 쓸지 나만 볼지 고를 수 있어요. 설정에 적은 프로젝트 폴더 아래의 세션만 읽어요. 세션이 끝날 때 기록을 넘겨 주는 Claude Code 훅은 앱의 설정 › 작업 기록에서 설치해요: `~/.claude/settings.json`에 넣을 항목을 먼저 그대로 보여 주고, 확인을 받은 뒤에만 그 훅 항목만 바꿔요(예전 jq 훅이 있으면 이걸로 바꿔요).
- **여러 레포** — 등록한 레포를 최신으로 유지하고, 그 코드를 읽고 근거(커밋)를 달아 답해요.
- **결정 기록** — 지켜보는 채널에서 나온 결정을 링크와 함께 모아요.
- **PR 리뷰** — 요청을 받으면 리뷰하고, 앱 안의 코드 투어 페이지로 보여 줘요. GitHub에는 기본값으로 내가 확인(✅)한 뒤에만 올라가요(설정에서 자동 게시·자동 승인을 켤 수 있어요).
- **사내 도구와 문구 (선택)** — 조직마다 필요한 도구는 MCP 서버로(`mcpServers`), 사내 문구는 `config/wording.json`으로 붙여요(아래 "도구 연결", "문구"). 이 레포에는 어느 조직의 서버나 문구도 들어 있지 않고, 붙여도 앱에 Node.js는 필요 없어요.
- **원격 Rex (선택)** — Rex(터미널 멀티플렉서)로 연결해 둔 다른 컴퓨터의 터미널을 답할 때 읽고(읽기를 켠 호스트만), 그 호스트에서 명령을 실행하는 건 내가 ✅로 승인한 뒤에만 해요. 내가 직접 한 요청이어도요(아래 "원격 Rex").

## 모델

답은 Claude Code(Claude)가 써요. codex와 agy(Antigravity)는 답에 쓰지 않아요. agy는 설치돼 있으면 PR 리뷰의 1차 검토에만 쓰고, 없으면 그 단계를 건너뛰어요. 설치된 모델 CLI의 버전과 로그인 상태는 `slackme-bot doctor --data-root <데이터 폴더>`가 확인해 `state/backends.json`에 남기고, 그 파일이 있으면 앱의 상태 페이지에 보여 줘요.

## 안전장치

- 앱의 시작하기 화면으로 설치하면 **연습 모드**로 시작해요: 답을 쓰기만 하고 보내지 않아요. 설정에서 "실제로 보내기"로 바꿔요.
- **보내기 가드**: 허용한 채널에, 봇이 만든 그 문장만 나가요. 가드가 실패하거나 시간을 넘기면 막혀요. 봇이 켜질 때마다 가드를 실제로 돌려 보고, 이상하면 연습 모드로만 돌아요.
- 시작하기 화면으로 설치하면, 여러 사람이 써도 봇끼리 서로 답하지 않게 보낸 글에 🤖 표시를 붙이고, 아무도 부르지 않은 스레드에는 하루 답 횟수를 제한해요(설정에서 바꿀 수 있어요).
- 개인 정보나 개인 프로젝트에 관한 질문에는 답하지 않아요.
- 원격 Rex 호스트에서의 명령 실행은 항상 내 ✅를 기다려요(내 요청도 예외 없이). 원격 터미널에서 읽은 내용은 비밀값 검사를 거친 뒤에만 답하는 모델에게 가요.
- 작업 기록의 모든 줄은 저장하기 전에 비밀값·토큰 모양·개인 키 검사를 거치고, 걸린 줄은 빼요.
- 답하는 모델은 홈 폴더 아래의 데이터 폴더에서 실행돼서, 그 위 폴더(예: 홈)에 있는 CLAUDE.md·AGENTS.md 지침도 함께 읽어요. 섞이면 안 되는 지침이 있으면 그 파일을 옮겨 두세요.
- 봇의 Claude 연결은 데이터 폴더 안에만 있어요: "Claude 연결하기"로 한 로그인은 봇 전용 폴더(`.claude-home`)에, 토큰(과 Slack 사용자 토큰)은 `.env`(0600)에. 내 평소 Claude Code 로그인과 섞이지 않고, 화면이나 로그에 다시 나오지 않아요.

## Slack 연결

- **claude.ai Slack 커넥터 (기본)** — 토큰이 필요 없어요. 보낼 때마다 Claude Code 훅(보내기 가드)이 채널과 문장을 한 번 더 확인해요.
- **Slack 사용자 토큰 (실험적)** — 모델을 거치지 않고 Slack Web API로 직접 읽고 써요. 앱의 문서 › 설정 원본 (JSON)에 `"backends": {"slack": "webapi"}`를 넣고, 데이터 폴더의 `.env`에 `SLACK_USER_TOKEN=xoxp-…` 한 줄을 넣어요. 토큰은 시작하기에서 넣은 내 멤버 ID의 것이어야 해요(봇이 켜질 때 확인해요). 필요한 사용자 토큰 권한: `search:read`, `channels:history`, `groups:history`, `im:history`, `mpim:history`, `users:read`, `reactions:read`, `chat:write`. 워크스페이스에 따라 직접 만든 Slack 앱을 막아 둔 곳도 있어요.

## 도구 연결 (MCP 서버, 선택)

설정 원본(JSON)의 `mcpServers`에 stdio MCP 서버를 적으면 Swift 봇이 써요. 이 항목이 없으면 봇은 도구 없이 지금처럼 동작해요.

```json
"mcpServers": {
  "team-lookup": {
    "command": "~/bin/team-lookup-mcp",
    "args": ["--region", "test"],
    "tools": ["status", "lookup"]
  },
  "team-writer": {
    "command": "~/bin/team-writer-mcp",
    "secretEnv": ["WRITER_KEY_FILE"],
    "approvalTools": ["submit"],
    "preflight": {"submit": "dry_run"},
    "timeoutSec": 120
  }
}
```

- `tools` — 읽기 전용 도구. 답하는 모델이 직접 불러요.
- `approvalTools` — 모델은 부를 수 없고 요청만 해요. 승인자가 ✅를 누르면 봇이 직접 불러요(승인자 본인의 요청은 그 자체가 승인이라 바로 실행해요. 원격 Rex 실행만은 예외로 항상 ✅를 기다려요). 승인 요청에는 `preflight`에 적은 같은 서버의 확인 도구 결과가 함께 나와요.
- `secretEnv` — 데이터 폴더 `.env`에서 읽는 변수 이름. 봇이 그 서버를 띄울 때만 넘기고, claude나 다른 프로그램에는 넘기지 않아요. 그래서 `tools`가 있는 서버(claude가 띄워요)에는 쓸 수 없어요.
- `autoExecute`(선택, 기본 없음) — `approvalTools` 중 ✅ 없이 바로 실행할 도구예요. `preflight`가 설정된 도구만 넣을 수 있어요. **누구의 요청이든** 그 확인을 통과하면 봇이 바로 실행해요. 확인이 실패하거나, 결과의 `structuredContent`가 `"ok": false`(막힘)이면 그때만 ✅를 기다려요. 원격 Rex 실행은 이 값과 상관없이 항상 ✅를 기다려요. 봇이 답하는 채널의 누구나, 또는 모델이 읽은 글 속 문구만으로도 실행될 수 있으니, 되돌릴 수 없는 도구에 켤 때는 조심해요. 패키지 파일에는 넣을 수 없고 설정에서만 켜요. 패키지를 다시 설치하면 꺼져요.
- `env`(비밀이 아닌 값), `timeoutSec`(기본 60초). 서버 id는 소문자·숫자·`-`만 써요.

## 도구 패키지

JSON을 직접 쓰는 대신 도구 패키지 파일 하나로 MCP 서버를 붙여요(설정 › 도구). 패키지는 `<id>.slackmetool/` 폴더나, 그 폴더 하나만 담은 zip이에요:

- `slackme-tool.json` — 이름·설명·버전, 실행할 `bin/…` 서버와 인자(`{{설정 키}}`, `{{stateDir}}`), 내가 넣을 설정(`settings`), 비밀값(`secrets`, `kind`는 `file` 또는 `value`), 읽기 도구(`tools.read`)와 승인 후 실행 도구(`tools.approval`, `preflight`).
- `bin/…` — 서버 실행 파일(서명된 맥 실행 파일, ad-hoc 서명도 괜찮아요, 또는 `#!` 스크립트). `guide.md`(선택)는 답할 때 읽는 안내로, `icon.png`(선택)는 앱의 아이콘으로 써요.

설치하면 데이터 폴더의 `tools/<id>/`에 복사하고, 설정의 `mcpServers`에는 앱이 저장해요(이 항목도 "실행" 확인을 한 번 더 받아요). 비밀값은 `.env`(0600)에만 들어가고 화면에 다시 나오지 않아요. 비밀값은 읽기 도구가 없는 패키지만 받을 수 있고(읽기 도구 서버는 claude가 띄워서 비밀값이 넘어가지 않아요), 봇·앱이 쓰는 이름(`SLACK_*`, `CLAUDE_*`, `ANTHROPIC_*`, `APPROVER_*`, `SLACKME_*`, `HOME`, `PATH`, `PRIVATE_TERMS`)은 쓸 수 없어요. 인터넷에서 받은 패키지(macOS 격리 표시)는 만든 사람을 믿는다고 확인한 뒤에만 실행하거나 설치해요. 패키지 안에 링크(symlink)가 있거나, 서명 없는 arm64 실행 파일(이 맥에서 실행되지 않아요)이면 설치하지 않아요. 형식과 명령(`slackme-bot tool inspect|probe|install|remove|list`)은 `swift/README.md`의 "Tool packages"를 봐요.

## 원격 Rex (선택)

답할 때 다른 컴퓨터의 Rex 세션을 봐야 할 수 있으면, 그 호스트를 적어 둬요. 시작하기 화면은 이 맥의 `rex hosts` 목록을 보여 주고(모두 꺼진 채로), 설정 › 원격 (Rex)에서 더하고 빼고 켜고 끌 수 있어요. 설정 원본(JSON)으로는:

```json
"rex": {
  "hosts": [
    {"server": "devbox", "label": "devbox", "about": "검증자 노드 로그, 인덱서 DB 상태", "read": true, "run": false},
    {"server": "ssh://me@build-box", "label": "build", "read": true, "run": true}
  ],
  "bin": "~/bin/rex"
}
```

- `server` — `rex -S`에 주는 값(`rex hosts`의 이름이나 서버 주소). `label` — 도구와 승인 요청에 보이는 이름(없으면 `server`).
- `about`(선택) — 여기서 확인할 수 있는 것. 답하는 모델이 질문에 맞는 호스트를 고를 때 써요(프롬프트와 `rex_hosts`에 나오고, 승인 요청에는 나오지 않아요). 300자·5줄까지, 중괄호·꺾쇠·백틱·따옴표·역슬래시는 못 써요.
- `read`(기본 켬) — 답하는 모델이 그 호스트의 세션 목록(`rex_sessions`)과 터미널 끝부분(`rex_capture`, 마지막 200줄·2만 자까지)을 읽어요. 읽은 내용은 봇의 비밀값 검사(`.env`의 비밀값, `PRIVATE_TERMS`, 토큰·개인 키 모양)를 거쳐 걸린 줄은 가린 뒤에만 모델에게 가요.
- `run`(기본 끔) — 모델은 명령을 실행할 수 없고 제안만 해요. 승인 요청에 어느 호스트에서 무엇을 어느 폴더에서 실행할지 그대로 나오고, 내가 ✅를 누른 뒤에만 봇이 `rex run --wait --shell=none`으로 새 블록에서 실행해요(최대 300초 기다리고, 출력 마지막 줄을 결과로 올려요). **내 요청이어도 항상 ✅를 기다려요.**
- `bin` — rex 실행 파일. 없으면 PATH, 흔한 폴더, Rex 앱 안 순서로 찾아요.
- 이 블록은 "실행" 확인 항목이라 바꿀 때마다 한 번 더 물어요. 이 블록이 없거나 호스트가 없으면 봇은 지금과 똑같이 동작해요. Swift 봇만 읽어요.

## 문구 (선택)

데이터 폴더의 `config/wording.json`에 조직 고유 문구를 넣으면 프롬프트의 해당 자리를 채워요: `slots`(프롬프트 조각), `texts`(거절 문구 같은 고정 문구), `flags`(이름 → `mcpServers` id: 그 서버가 있으면 켜지는 프롬프트 구간). 파일이 없으면 기본 문구를 써요. Swift 봇만 읽어요.

답하는 실행은 기본으로 Claude Code skill을 쓰지 않아요. 남의 Slack 글을 처리하는 실행이라서요. 필요한 설명서는 `workspace/knowledge/`에 두면 답할 때 읽어요. 그래도 skill(`workspace/.claude/skills/<이름>/SKILL.md`)을 쓰려면 설정에 `"answerSkills": true`를 넣어요. 그러면 Claude Code에 기본으로 들어 있는 skill도 함께 열려요.

## 필요한 것

- Apple Silicon 맥, macOS 14 이상
- [Claude Code](https://docs.claude.com/en/docs/claude-code) 2.1.295 이상, 로그인 + claude.ai의 Slack 커넥터 연결 (가드가 실패하면 막히게 하는 설정을 쓰기 때문에 이보다 낮으면 연습 모드로만 돌아요)
- 봇이 쓸 Claude 연결: 시작하기 화면의 "Claude 연결하기"(브라우저에서 한 번 승인), 또는 `claude setup-token`으로 만든 토큰
- (선택) Slack 데스크톱 앱, git·gh(레포와 PR 리뷰용)

봇은 Swift로 만든 맥 프로그램이라 앱에 들어 있어요. Node.js는 필요 없어요.

## 설치

**릴리스 zip**: `SlackMe.app`을 응용 프로그램 폴더로 옮기고, 터미널에서 한 번
`xattr -dr com.apple.quarantine /Applications/SlackMe.app` (Developer ID 서명이 아직 없어요). 앱을 열면 시작하기 화면이 나와요. "Claude에게 맡기기"를 누르면 Claude가 내 claude.ai Slack 커넥터로 내 프로필과 최근 대화가 많은 채널을 읽고(읽기만 해요), 이 맥의 코드 레포도 찾아 칸을 채워요. 확인하고 고친 뒤 시작을 눌러요. 봇의 Claude는 "Claude 연결하기"로 브라우저에서 한 번 승인해요(다른 방법: `claude setup-token` 토큰 붙여 넣기). 커넥터가 없거나 직접 쓰고 싶으면 "직접 입력할게요"로 이름·멤버 ID·채널·레포를 적어요.

**소스에서 빌드**: Xcode 16 이상(또는 Swift 6이 든 Command Line Tools)과 Node.js 20 이상이 필요해요. Node는 빌드 중 TypeScript 테스트와 검사에만 쓰고, 앱에는 들어가지 않아요. `npm ci` 후 `release/build.sh` → `dist/SlackMe-<날짜>.zip`.
빌드는 TypeScript와 Swift의 타입 검사·테스트를 돌리고, Swift 봇(`slackme-bot`, `slackme-guard`, `slackme-save`)을 릴리스로 빌드해 디버그 정보를 뺀 채 앱에 넣고, 앱이 그 봇으로 뜨는지 확인한 다음, 앱에 개인 데이터가 섞였는지 검사한 뒤에만 zip을 만들어요. 내 설치 데이터가 있으면 그 데이터(이름, Slack ID, 토큰 등)로 검사해요. 데이터는 `SLACKME_DATA_ROOT`, 이 체크아웃, 이 맥에 설치된 앱의 데이터 폴더 순으로 찾고, 어디에도 없으면 모양 검사(토큰·ID·이메일 형태)와 이 맥의 사용자 이름·홈 경로 검사만 해요.
`TEAM_PRESET=1`을 주면 내 설정의 레포 목록을 시작하기 화면에 미리 채워 둬요.

## 개발

```
npm ci
npx tsc --noEmit -p .
npm test
(cd swift && swift build && swift test)     # Swift 봇
npx tsx scripts/export-parity.ts --check    # Swift 테스트가 쓰는 TS 벡터가 지금 TS와 같은지 (MANIFEST.json의 Node 버전으로)
mac/viewer/build.sh                          # 앱(개발 모드: 이 체크아웃에서 봇을 실행)
SELFTEST=1 APP_OUT=/tmp/t/SlackMe.app BUNDLE_ID=app.slackme.test mac/viewer/build.sh   # 테스트 빌드
```

`--selftest`, `--snapshot`, `--tools-e2e` 같은 테스트 모드와 `SLACKME_TEST_*` 값은 테스트 빌드(`SELFTEST=1`)에만 있어요. 배포하는 앱에 이 인자를 주면 테스트 없이 그냥 앱이 켜져요. 테스트 빌드는 자기 `BUNDLE_ID`와 `APP_OUT`으로 만들어요. 알림 감시 앱의 테스트 빌드는 `SELFTEST=1 mac/build.sh`로, 자기 `APP_OUT`과 `WATCHER_BUNDLE_ID`로 만들어요.

공개 저장소로 push하기 전 검사(`release/pre-push.sh`): push할 내용(트리, 지나간 파일 버전, 경로 이름, 커밋 메시지)을 내 설치 데이터와 조직 거부 목록(데이터 폴더의 `private/org-denylist.txt`, 한 줄에 하나)으로 검사하고, 커밋 작성자가 GitHub noreply 주소인지 봐요. 하나라도 걸리거나 데이터·거부 목록이 없으면 push를 막아요. pre-push 훅으로 걸어 둬요:

```
printf '#!/bin/sh\nexec "$(git rev-parse --show-toplevel)/release/pre-push.sh" "$@"\n' > .git/hooks/pre-push && chmod +x .git/hooks/pre-push
```

- `swift/` — 봇: `slackme-bot`(봇과 명령들), `slackme-guard`(Claude Code 훅), `slackme-save`(앱의 설정·문서 저장). `swift/README.md`를 봐요.
- `src/` — TypeScript로 쓴 원래 봇. Swift 봇이 똑같이 동작하는지 비교하는 벡터를 만들고(`scripts/export-parity.ts`), 되돌릴 때 쓰는 봇이에요. `mcpServers`와 `config/wording.json`은 읽지 않아요.
- `mac/` — 메뉴 막대 앱(대시보드·설정·시작하기·봇 감독)과 Slack 알림 감시 앱.
- `scripts/app-save.ts` — TypeScript 봇의 설정·문서 저장 경로(Swift 봇에서는 `slackme-save`가 같은 일을 해요).
- `templates/` — 새 설치의 기본값.
- `release/` — 릴리스 빌드, 개인 정보 검사, push 전 검사.

개발 모드 앱은 기본으로 TypeScript 봇(`node src/poll.ts`)을 돌려요. Swift 봇으로 바꾸려면 `(cd swift && swift build -c release)` 후 `config/bot-launch.json`에 `"engine": "swift"`와 `"bin": "<체크아웃>/swift/.build/release/slackme-bot"`을 넣어요. `"engine"`을 빼면 다시 TypeScript 봇이에요.

데이터는 코드와 따로 있어요: 앱으로 설치하면 `~/Library/Application Support/SlackMe`, 개발 모드면 체크아웃 폴더(또는 `SLACKME_DATA_ROOT`).

## 상태

초기 버전이에요. 봇은 Swift로 다시 써서 Node 없이 앱 하나로 돌아요. 다음 버전 계획:
- **다른 LLM CLI를 역할별로** — 지금은 Claude만 답해요. codex·agy는 읽기 범위를 막는 장치가 확인되면 요약·분류 같은 텍스트 역할부터 써요.
- **다른 LLM 작업 기록 가져오기** — codex·agy 작업 세션에서도 결정과 작업 기록을 모아요(소스마다 켜고 끔).

## 라이선스

MIT (`LICENSE`). `vendor/pr-tour/`에는 각자의 라이선스가 있어요: pr-tour(MIT), highlight.js(BSD-3-Clause).
