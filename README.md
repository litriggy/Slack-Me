# SlackMe

Slack에서 **나 대신, 내 말투로** 답해 주는 macOS 메뉴 막대 앱이에요. 내가 등록한 레포의 최신 코드와 내가 남긴 결정을 근거로 답하고, 보내기 전 단계마다 안전장치를 둬요.

*A macOS menu-bar app that answers Slack messages as you, in your own voice, grounded in your repositories and your recorded decisions — with guard rails on everything it sends.*

## 하는 일

- **실시간 답장** — Slack 데스크톱 알림을 감지해서 바로 답해요(전체 디스크 접근 권한 필요). 감지가 꺼져 있으면 주기적으로 확인해요. Slack 읽기·쓰기는 내 claude.ai Slack 커넥터로 해요.
- **내 판단과 말투** — 내가 채널에 쓴 글에서 말투와 최근 입장을 배우고, 내 선호 메모와 가져온 자료(작업 노트·문서)를 참고해서 답해요. 지금은 한국어로 답해요.
- **LLM 작업 기록에서 결정 모으기 (실험적)** — Claude Code 작업 세션에서 내가 내린 결정을 뽑아 둬요. 설정의 프로젝트 목록과, 세션이 끝날 때 기록을 넘겨 주는 Claude Code 훅이 필요해요(아직 자동 설치는 없어요).
- **여러 레포** — 등록한 레포를 최신으로 유지하고, 그 코드를 읽고 근거(커밋)를 달아 답해요.
- **결정 기록** — 지켜보는 채널에서 나온 결정을 링크와 함께 모아요.
- **PR 리뷰** — 요청을 받으면 리뷰하고, 앱 안의 코드 투어 페이지로 보여 줘요. GitHub에는 기본값으로 내가 확인(✅)한 뒤에만 올라가요(설정에서 자동 게시·자동 승인을 켤 수 있어요).
- **pack** — 조직마다 필요한 기능(사내 도구, 사내 문구)은 pack으로 붙여요. 이 레포에는 pack이 들어 있지 않아요.

## 안전장치

- 앱의 시작하기 화면으로 설치하면 **연습 모드**로 시작해요: 답을 쓰기만 하고 보내지 않아요. 설정에서 "실제로 보내기"로 바꿔요.
- **보내기 가드**: 허용한 채널에, 봇이 만든 그 문장만 나가요. 가드가 실패하거나 시간을 넘기면 막혀요. 봇이 켜질 때마다 가드를 실제로 돌려 보고, 이상하면 연습 모드로만 돌아요.
- 시작하기 화면으로 설치하면, 여러 사람이 써도 봇끼리 서로 답하지 않게 보낸 글에 🤖 표시를 붙이고, 아무도 부르지 않은 스레드에는 하루 답 횟수를 제한해요(설정에서 바꿀 수 있어요).
- 개인 정보나 개인 프로젝트에 관한 질문에는 답하지 않아요.
- 답하는 모델은 홈 폴더 아래의 데이터 폴더에서 실행돼서, 그 위 폴더(예: 홈)에 있는 CLAUDE.md·AGENTS.md 지침도 함께 읽어요. 섞이면 안 되는 지침이 있으면 그 파일을 옮겨 두세요.
- Claude 토큰은 이 맥의 데이터 폴더 `.env`(0600)에만 있고, 화면이나 로그에 다시 나오지 않아요.

## 필요한 것

- Apple Silicon 맥, macOS 14 이상
- [Claude Code](https://docs.claude.com/en/docs/claude-code) 2.1.295 이상, 로그인 + claude.ai의 Slack 커넥터 연결 (가드가 실패하면 막히게 하는 설정을 쓰기 때문에 이보다 낮으면 연습 모드로만 돌아요)
- `claude setup-token`으로 만든 토큰
- (선택) Slack 데스크톱 앱, git·gh(레포와 PR 리뷰용)

## 설치

**릴리스 zip**: `SlackMe.app`을 응용 프로그램 폴더로 옮기고, 터미널에서 한 번
`xattr -dr com.apple.quarantine /Applications/SlackMe.app` (Developer ID 서명이 아직 없어요). 앱을 열면 시작하기 화면이 나와요.

**소스에서 빌드**: Xcode Command Line Tools와 공식 Node.js 20 이상(nodejs.org 또는 nvm — Homebrew Node는 다른 맥에서 안 돌아요)이 필요해요. `npm ci` 후 `release/build.sh` → `dist/SlackMe-<날짜>.zip`.
빌드는 타입 검사와 테스트를 돌리고, 앱에 개인 데이터가 섞였는지 검사한 뒤에만 zip을 만들어요. 이 체크아웃에 내 설치 데이터가 있으면 그 데이터(이름, Slack ID, 토큰 등)로 검사하고, 없으면 모양 검사(토큰·ID·이메일 형태)와 이 맥의 사용자 이름·홈 경로 검사만 해요.
`TEAM_PRESET=1`을 주면 내 설정의 레포 목록을 시작하기 화면에 미리 채워 둬요.

## 개발

```
npm ci
npx tsc --noEmit -p .
npm test
mac/viewer/build.sh        # 앱(개발 모드: 이 체크아웃에서 봇을 실행)
```

- `src/` — 봇 (폴링, 답변, 기억, 리뷰, 가드). `src/packs.ts`가 pack을 불러와요.
- `mac/` — 메뉴 막대 앱(대시보드·설정·시작하기·봇 감독)과 Slack 알림 감시 앱.
- `scripts/app-save.ts` — 앱이 설정·문서를 쓰는 유일한 경로(검증, 백업, 확인이 필요한 항목).
- `templates/` — 새 설치의 기본값.
- `release/` — 릴리스 빌드, 개인 정보 검사.

데이터는 코드와 따로 있어요: 앱으로 설치하면 `~/Library/Application Support/SlackMe`, 개발 모드면 체크아웃 폴더(또는 `SLACKME_DATA_ROOT`).

## 상태

초기 버전이에요. 지금은 Claude Code 기준으로 동작해요. 다음 버전 계획:
- **여러 LLM CLI 감지·사용** — Claude Code뿐 아니라 Codex, Antigravity, Gemini CLI 등 설치된 것을 찾아서 역할별로 써요(답변, 요약, 리뷰).
- **Slack 연결 방식 선택** — claude.ai Slack 커넥터(토큰 없음) 또는 Slack 토큰으로 직접(어떤 모델과도 동작).
- **원격 작업** — Rex 세션으로 다른 컴퓨터에서 작업(승인 필수, 허용한 호스트만).
- **다른 LLM 작업 기록 가져오기** — 각 CLI의 작업 세션에서 결정을 모아요(소스마다 켜고 끔).
- **네이티브 봇** — 봇을 Swift로 다시 써서 Node 없이 앱 하나로.

## 라이선스

MIT (`LICENSE`). `vendor/pr-tour/`에는 각자의 라이선스가 있어요: pr-tour(MIT), highlight.js(BSD-3-Clause).
