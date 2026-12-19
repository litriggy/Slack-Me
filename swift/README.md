# SlackMe in Swift

The SlackMe bot as a SwiftPM package: macOS 14, Swift 6 language mode, no dependencies beyond the toolchain and the
macOS SDK. It reproduces the TypeScript bot's behaviour exactly where it matters (prompts, fixed Slack texts, state
files, config validation), and checks that against parity vectors the TS code writes itself.

```
swift build                     # debug
swift test                      # swift-testing; needs this checkout's test/fixtures and Tests/Vectors
swift build -c release -Xswiftc -file-prefix-map -Xswiftc "$PWD=."   # what ships: no build paths in the binaries
```

Products: `slackme-bot` (the bot and its subcommands), `slackme-guard` (Claude Code hooks; never loads a pack),
`slackme-save` (the app's settings writer). `slackme-test-stub` is test support only (the end-to-end tests' stub
`claude`/`gh` and a stub MCP server) and never ships.

## Modules

| Target | What |
|---|---|
| JSCompat | exact JavaScript behaviour: ordered JSON values, `JSON.parse` with V8's messages, `JSON.stringify`, number formatting, UTF-16 string helpers, JS regex semantics on ICU, dates, `node:path`, dotenv, BigInt strings, sha256 |
| SlackMeKit | paths, config (zod-identical validation), env, state files, logging, processes, persona and prompts, fixed texts, egress checks, records, the shared contracts |
| SlackMeGuards, SlackMeLLM, SlackMeSlack, SlackMeKnowledge, SlackMeReview, SlackMeCore | guards, model backends, Slack transports, knowledge, PR reviews, the poll loop |
| SlackMePack | the install's extension, native: `LocalPack` from the config's `mcpServers`, its `rex` hosts and `<data-root>/config/wording.json` (prompt wording, read-only MCP tools for answers, `mcp_call` actions run after ✅), its stdio MCP client, the built-in Rex MCP server (`slackme-bot mcp rex`), tool packages (`slackme-bot tool`; the manifest itself is SlackMeKit's `ToolManifest`); nothing configured → no pack |
| SlackMeTesting | fakes (model, Slack, pack, services, clock), a scratch data root, stub CLIs, the vector loader |

## Parity vectors

`Tests/Vectors/*.jsonl` hold lines `{"fn","input","output"}` computed by the TS code; the Swift tests compare byte for
byte. `Sources/SlackMeKit/Persona/PromptTemplates.generated.swift` is generated from the TS prompt templates (each with
its SHA-256). Both come from `scripts/export-parity.ts` at the repository root:

```
npx tsx scripts/export-parity.ts           # regenerate after a TS change (from a tree whose tests pass)
npx tsx scripts/export-parity.ts --check   # verify the checked-in vectors are current (deterministic output)
```

The exporter runs the TS code in a child process on a scratch copy of `test/fixtures/data-root`, a scratch state dir,
`TZ=UTC`, a fixed clock and stub model CLIs that exit 99; `Tests/Vectors/MANIFEST.json` records the Node and package
versions and the SHA-256 of every TS source it could import.

## JS behaviour rules

Where TS parity matters, never use `String.count`, `split(separator:)`, `==` on user text, `Set<String>`,
`hasPrefix`, `lowercased()` or `NSRegularExpression` directly: Swift works on grapheme clusters with canonical
equivalence ("\r\n" is one Character, "é" equals "e\u{301}"), ICU's `\w`/`\b`/`\s` are Unicode-aware. Use the JSCompat
helpers (`jsLength`, `jsSlice`, `jsSplit`, `jsStrictEquals`, `JSKey`, `jsStartsWith`, `jsToLowerCase`, `JSRegex`,
`JSONWriter`…) instead.

## First-time setup: `slackme-bot onboard`

So that Claude, not the owner, fills in the setup screen. Usable before any config exists (`--data-root <dir>` is
optional; the default is the bot's own resolution). Each subcommand prints exactly ONE JSON line on stdout (progress and
the bot log go to stderr) and exits 0; a soft failure is `"ok":false` with `"error"`. A usage error exits 2 with nothing
on stdout. Nothing from `.env` is ever printed except a boolean, and no problem line quotes model or CLI output.

`onboard status` makes no model call:

```json
{"ok":true,"claude":{"path":"/Users/alex/.local/bin/claude","version":"2.1.352 (Claude Code)","user":{"loggedIn":true,"authMethod":"claude.ai","email":"alex@example.com"},"bot":{"loggedIn":false,"authMethod":"none","token":false}},"gh":{"path":"/opt/homebrew/bin/gh","loggedIn":true}}
```

- `claude.user` is `claude auth status --json` with the owner's normal login (the connector env: their HOME, every
  secret stripped). `claude.bot` is the same command with exactly the sandbox env answering runs get (HOME and
  CLAUDE_CONFIG_DIR under `<data>/.claude-home`). A token in the env counts there, so read `bot.authMethod`
  (`claude.ai`, `oauth_token`, `api_key`, `none`; `unknown` when claude did not answer) together with `bot.token`
  (`<data>/.env` itself has `CLAUDE_CODE_OAUTH_TOKEN` or `ANTHROPIC_API_KEY`).
- CLIs are found as `doctor` finds them: a configured `backends.bins.claude` when a config loads, then PATH,
  `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin`, the newest nvm node, `~/.bun/bin`, `~/.volta/bin`.
  `gh.loggedIn` is `gh auth status --hostname github.com`.

`onboard discover [--no-slack] [--no-repos] [--model <m>]`:

```json
{"ok":true,"profile":{"userId":"U0FAKEOWNER","name":"alex","realName":"Alex Example","title":"Backend engineer","teamUrl":"https://example.slack.com/"},"channels":[{"id":"C0FAKECHAN1","name":"team-backend","link":"https://example.slack.com/archives/C0FAKECHAN1","reason":"최근 30일 내가 쓴 글 14개 · 나에게 온 질문 3개","suggested":true}],"repos":[{"url":"https://github.com/example-org/example-repo","localPath":"/Users/alex/code/example-repo","reason":"최근 90일 내 커밋 37개","suggested":true}],"problems":[]}
```

- Slack: the owner's login is checked first (no model run without it), then ONE `claude -p` run (default model
  `haiku`, 120 s) made like every connector run: the connector env, an empty cwd (`state/mcp`, 0700),
  `--permission-mode dontAsk`, the send guard as the PreToolUse hook on every Slack tool, `--setting-sources project`,
  `--no-session-persistence`. Only `slack_read_user_profile`, `slack_search_public_and_private` and
  `slack_search_public` are allowed (the profile read passes the send guard as `SendPolicy.onboardingReads`); every
  file, shell, web, agent and scheduling tool is denied. `--json-schema` makes the model return facts (ids, names,
  counts, one permalink) and the code enforces the contract: SaveInit's id shapes, no DMs or social/announcement
  channels, ranked by own messages + 2 × questions to the owner in the last 30 days, at most 12 listed and 5
  suggested, `name` by SaveInit's rule (no leading `#`), `link` = `teamUrl` + `archives/<id>` (Slack's
  `app_redirect` link when no permalink showed the workspace address; `teamUrl` is then `""`).
- The run uses `--output-format stream-json --verbose`: its init event says whether the Slack tools are there at all,
  so "connect Slack" is a fact, not the model's guess. It sets `MCP_CONNECTION_NONBLOCKING=false`: claude 2.1.35x
  connects claude.ai connectors in the background in `-p` mode, and a turn that starts first has no Slack tools.
- Repos (no model): git work trees up to 3 levels below `~`, `~/code`, `~/dev`, `~/src`, `~/projects`,
  `~/Developer`, `~/work`, `~/git`; never hidden folders, `Library/`, `node_modules/`, links, or (under home) the
  folders macOS guards with a privacy prompt (Desktop, Documents, Downloads, Pictures, Movies, Music, Public) and
  Applications. A GitHub remote (origin first; https, ssh, scp-like, git://) becomes `https://github.com/<o>/<r>`
  (what the app's parseRepos and SaveInit accept; credentials dropped); ranked by the owner's commits in the last 90
  days (`git log --all -F --author=<user.email of that repo, else global> --since=…`; none without a user.email),
  then by the newest commit; one per URL; at most 12 listed and 5 suggested (with own commits). Only directory names
  and git metadata are read.
- `problems` are fixed Korean lines (claude missing or not logged in, Slack not connected, a timeout, a failed run, no
  profile, git missing). Either part failing still returns the other.

- Rex (no model; `--no-rex` turns it off): `"rex":{"available":true,"hosts":["devbox","studio"]}` after `"repos"`, the
  owner's Rex host labels from `rex --autostart=false --color=never hosts list --json` (rex as the Rex server finds it:
  the config's `rex.bin`, PATH, `~/.local/bin`, the system dirs, the Rex app under the owner's home), run with the owner's
  HOME and no secret. Labels only, each a value `rex.hosts` takes as a server; `available` false (no hosts) without rex,
  `"error"` (a fixed line) when rex did not answer. The JSON shape of `rex hosts list --json` was read from rex's help and
  schema strings (a list of hosts, or an object with `hosts`; a host has `label`), not from a real list.

`onboard login`: the bot's own Claude login, so no token is pasted:

```json
{"ok":true,"bot":{"loggedIn":true,"authMethod":"claude.ai"}}
```

- Runs `claude auth login --claudeai` with the sandbox env answering runs get (HOME and CLAUDE_CONFIG_DIR under
  `<data>/.claude-home`; a token in the env is left out, since it would win over the stored login and mask the result).
  claude opens the default browser and waits for its localhost callback: no TTY and nothing to paste (stdin is
  closed). Its own lines go to stderr as progress (the sign-in link is there when no browser opened). Up to 5 minutes;
  then `claude auth status --json` with the same env decides (not the exit code).
- Failures are `{"ok":false,"error":"…"}`: claude missing, it failed, it finished without a login, the time ran out, or
  it was cancelled. Cancel = SIGTERM or SIGINT to `slackme-bot`: claude is stopped and the run still prints its line.
- Where the login lands: with that HOME, `security` finds no login keychain, so claude keeps it in its plaintext
  fallback, `<data>/.claude-home/.claude/.credentials.json`, which is what the bot's `.login` auth mode reads. Reading
  it there is verified (a fake file under that env reads as logged in to claude.ai); that a real login writes it there
  is inferred from claude's fallback, not yet seen end to end. The answering model cannot read it (its reads are
  confined to the workspace).

`onboard channel <link-or-id>…` (one or more; no option): the channels the owner pastes, each resolved to its id and
name, one entry per input in their order. Names are looked up for the first 20 distinct ids; a later one keeps its id
and link with the name-not-found problem (stderr says how many):

```json
{"ok":true,"channels":[{"input":"https://example.slack.com/archives/C0FAKECHAN1/p1764000000000100","id":"C0FAKECHAN1","name":"team-backend","link":"https://example.slack.com/archives/C0FAKECHAN1","teamUrl":"https://example.slack.com/","problem":null},{"input":"https://app.slack.com/client/T0FAKETEAM/G0FAKEPRIV1","id":"G0FAKEPRIV1","name":null,"link":null,"teamUrl":null,"problem":"이름을 못 찾았어요 · ID로 저장해요"},{"input":"https://example.slack.com/archives/D0FAKEDM001","id":null,"name":null,"link":null,"teamUrl":null,"problem":"DM은 채널로 추가할 수 없어요"}]}
```

- `id` comes from the input alone, never a model: a channel or message link of the desktop or web app
  (`https://<ws>.slack.com/archives/C…[/p…][?thread_ts=…]`, also `<…>` as Slack writes links), the browser client
  (`https://app.slack.com/client/T…/C…[/…]`), `https://slack.com/app_redirect?channel=C…`,
  `slack://channel?team=T…&id=C…`, or a bare `C…`/`G…` id in SaveInit's shape. A DM (`D…`) and anything else get nulls
  and a fixed Korean `problem`.
- `name` is stored the way SaveInit stores it (one line, no `#`, trimmed, at most 80); one that cannot be a channel's
  name (a space, a `#`, the id itself) is no name, and an old `mpdm-` name (a group DM) is refused like a DM. Not found:
  `name` null with `problem` "이름을 못 찾았어요 · ID로 저장해요" (save it by id), never a failure of the command.
  - With the owner's Slack user token (`SLACK_USER_TOKEN`, `xoxp-…`) in the bot's env: `conversations.info` per
    channel, as the digest names channels (a short 429 budget: at most 2 retries, 10 s of waiting).
  - Otherwise ONE `claude -p` run (`haiku`, 60 s) for every id at once, made like discover's (the connector env with
    `MCP_CONNECTION_NONBLOCKING=false`, `state/mcp`, `dontAsk`, the send guard as the hook, stream-json, `--json-schema`):
    `slack_read_channel` (limit 1, concise; its result names the channel: a real run found the name with it, one id in
    ~8 s), and for an id that showed no name `slack_search_public_and_private` with `in:<#id>` (limit 1). Both are
    already `SendPolicy.reads`, so the guard's list is unchanged. Without `slack_read_channel` in the run's init event no name counts. The run's cause when it
    found nothing (claude missing, Slack not connected, a timeout, a failed run) and the names found per tool go to
    stderr.
- `teamUrl` (SaveInit's `workspaceUrl` shape) is the input's own workspace address, else the config's
  `slack.workspaceUrl`, else (Web API, name found) `auth.test`'s; `link` = `teamUrl` + `archives/<id>`. Both are null
  when nothing says (a browser-client link or a bare id before setup).

The bot's boot: with no token in its env, it asks `claude auth status --json` with the sandbox env. If claude says
`"loggedIn": false` (only its own JSON counts), the log says `[boot] Claude 연결이 필요해요 (설정 › Claude 연결)`, the
dashboard gets a "Claude 연결" row, and the boot hook canary (which would only fail misleadingly) waits. It is checked
again every tick; once the login is there the row goes, `[boot] Claude 연결됨` is logged and the hook check starts.

## Remote Rex: `slackme-bot mcp rex`

The config's `rex.hosts` (README "원격 Rex") makes LocalPack add one MCP server, `rex`: this very binary,
`slackme-bot mcp rex --data-root <D> --state-dir <S>` (RexServer, newline-delimited JSON-RPC on stdio, MCPClient's wire
format). No `rex` key, or no hosts: no server, and every prompt, argv and state file stays as without.

- A host's optional `about` (what can be checked there: the label's characters plus line breaks, ≤300, ≤5 lines) is
  listed with it in the answering prompt ("<label>: <about>", one line) and in `rex_hosts`, so the model picks the host a
  question is about; the approval request never shows it. No host described: the prompt lines are as before.
- Tools: `rex_hosts`, `rex_sessions(host)` (`rex ls --json`), `rex_capture(host, session, block?, lines?)` (`rex capture
  --trim --unwrap`, streamed: only the last 200 lines / 20000 UTF-16 units are kept) for hosts with `read`; answering runs
  get them through `--mcp-config`, with `--read-only` added, so that instance neither lists nor serves `rex_run`.
- `rex_run(host, argv | command, cwd?, session?, summary?)` is an approval tool (denied to claude), with `rex_run_check`
  as its preflight: the approval request shows the host, the exact command line, the folder and the session. It runs
  `rex run --wait --shell=none --json --keep-open --focus=false --label=slackme-<id> -- <argv>` (300 s, then "still
  running", never retried), then captures the block for the output's last lines. Exit 0 → done; another exit →
  `structuredContent.status` "exited" (failed, the server's text is the post); no creation result → nothing ran.
- Approval: `Pack.alwaysAsk` (Swift only, default false) is true for rex_run, so `Core.proposal` never takes the
  approver's own request (or `autoExecute`) as its approval: it waits for ✅ like anyone else's. The server checks it
  again: a rex_run runs only when its `requestId` names a record in `<S>/approvals.json` that is `executing`, bound to a
  posted request (`approvalMsgTs`), for `rex.rex_run` with exactly these arguments. LocalPack's policy refuses a run the
  config does not allow (unknown host, no `run`, no command, a line too long to show whole) before anyone is asked.
- rex itself: always `--autostart=false --color=never`, the host as `--server=<value>` from the config only (never a
  model's), a model's session / block / cwd as `--name=value` (one line, no leading `-`), a command only after `--`.
  Its env is exactly HOME (the owner's: a sandbox HOME does not reach the local Rex server or its host labels), PATH
  (rex's folder first), LANG, and USER / LOGNAME / SSH_AUTH_SOCK when the bot has them; no token, no `REX_*`.
- Everything rex prints (stdout and stderr) goes through RexFilter before a model or a post sees it: a line the egress
  checks refuse (known secrets incl. the `.env`'s, `PRIVATE_TERMS`, PEM headers, token shapes) is hidden, so is every
  line of a private key from BEGIN to END (filtered before the tail is cut) and any long bare base64 line.
- Not verified against a real Rex here: the JSON of `rex hosts list` and `rex ls`, which session `rex run` uses without
  `--session` on a remote host, and the environment claude gives an MCP server it starts.

## Tool packages: `slackme-bot tool`

A tool package is an `mcpServers` entry the owner adds from a file in 설정 › 도구 instead of writing JSON (README "도구
패키지"). Format 1 is a folder `<id>.slackmetool/`, or a `.zip` holding exactly that one folder:

```
fake-notes.slackmetool/
  slackme-tool.json    the manifest
  bin/fake-notes-mcp   its stdio MCP server
  guide.md             optional: answer knowledge, installed as workspace/knowledge/tools/<id>.md
  icon.png             optional: the app shows it
```

```json
{"format":1,"id":"fake-notes","name":"Fake Notes","description":"Reads the team's invented notes.","version":"1.0.0",
 "command":"bin/fake-notes-mcp","args":["--project","{{project}}","--state","{{stateDir}}"],"env":{"FAKE_NOTES_MODE":"read"},
 "settings":[{"key":"project","label":"프로젝트","placeholder":"demo","required":true}],
 "tools":{"read":["notes_search","notes_get"]},"guide":"guide.md"}
```

The manifest's rules (SlackMeKit `ToolManifest.parse`; each broken rule is one Korean line `"<field>: <why>"`; a key the
format does not have is refused anywhere):

- `format` 1. `id` `^[a-z0-9][a-z0-9-]{0,31}$`, the mcpServers id, never `rex`. `name` one line ≤ 60, `description` ≤ 500,
  `version` like `1.2.0` (letters, digits, `.+_-`, ≤ 40). `command` `bin/…`, a relative path inside the package.
- `args` (≤ 64) and `env` (≤ 64; names as the config's, never a reserved one) hold one line ≤ 1000 each, never a token
  shape, and may use `{{key}}` (a declared setting) and `{{stateDir}}` (`<data-root>/state/tools/<id>`, made 0700, kept
  across reinstalls and removal).
- `settings[]`: `key` `^[A-Za-z][A-Za-z0-9_]{0,31}$` (not `stateDir`, once), `label` (one line ≤ 60), `help` (≤ 300),
  `placeholder` (≤ 100), `required` and `multiple` (both default false). A `multiple` one takes `--set` again and again:
  an arg holding it is repeated once per value (one multiple setting per arg; `--repo={{repos}}` gives `--repo=a
  --repo=b`, while `"--repo", "{{repos}}"` gives `--repo a b`), and an env value joins the values with `,`. A setting
  left without a value passes nothing: the arg holding it is left out together with a bare flag right before it
  (`"--acct", "{{acct}}"` → neither), and so is an env var holding it.
- `secrets[]`: `env` `^[A-Z][A-Z0-9_]{1,63}$`, `label`, `kind` `file` (.env holds the path of a file holding the secret) or
  `value` (.env holds the secret), `required` (default false). Only in a package without `tools.read` (claude starts a
  read server and passes it no secret), never also in `env`, never reserved: `SLACK_*`, `CLAUDE_*`, `ANTHROPIC_*`,
  `APPROVER_*`, `SLACKME_*`, `PRIVATE_TERMS`, `HOME`, `PATH` (nor as an `env` name).
- `tools`: `read` and `approval` (tool names as the config's), none in both, at least one tool; `preflight` keys are
  approval tools, its values are not.
- The files (SlackMePack `ToolFiles`): no link (symlink) anywhere, nothing but files and folders, ≤ 10000 entries and
  512 MB; the folder is named `<id>.slackmetool` (or is this install's `tools/<id>`, below); the command is an executable
  regular file, a Mach-O or a `#!` script; a Mach-O with arm64 code needs a valid signature on an arm64 Mac
  (`codesign --verify`; ad-hoc is fine: macOS kills unsigned arm64 code); `signed` is that check on a Mach-O (a script
  runs unsigned); the guide is UTF-8 ≤ 256 KB, `icon.png` a PNG ≤ 1 MB.
- A zip is read before anything is unpacked (its central directory: no absolute path or `..`, no link, no encryption, no
  zip64, one top `<id>.slackmetool` folder; `__MACOSX/` and `.DS_Store` ignored), unpacked with `ditto -x -k` into
  `$TMPDIR/slackme-tools/<fingerprint>/` and checked again as a folder. The same zip lands in the same place, so the
  `package.path` that inspect prints stays good for probe and install (each also takes the zip itself).
- Quarantined: `com.apple.quarantine` on the zip, the folder or anything in it (a zip's is copied onto what it unpacks).
  macOS kills a quarantined program that never ran before (SIGKILL at exec: seen here with an ad-hoc signed server
  unpacked from a quarantined zip), so probe and install refuse a quarantined package until the owner says they trust it
  (`--trust`).

Each subcommand prints exactly ONE JSON line on stdout and exits 0; a soft failure is `"ok":false` with `"error"` (the
first problem) and `"problems"`; a usage error exits 2 with nothing on stdout. Every subcommand but `inspect` needs the
data root named (`--data-root` or SLACKME_DATA_ROOT; never the code root by default), and inside the app bundle even
`inspect` does: the app always passes it. Nothing from `.env` is ever printed.

`tool inspect <path>`: the manifest and the file checks; nothing in the package runs. `ok:false` only when there is no
manifest to show (no such path, not a package, no `slackme-tool.json`, not JSON); a package that breaks rules is
`ok:true` with its `problems`. `installed` is the version installed under its id (null: none).

```json
{"ok":true,"package":{"path":"/Users/alex/Downloads/fake-notes.slackmetool","format":1,"id":"fake-notes","name":"Fake Notes","description":"Reads the team's invented notes.","version":"1.0.0","command":"bin/fake-notes-mcp","args":["--project","{{project}}","--state","{{stateDir}}"],"env":{"FAKE_NOTES_MODE":"read"},"settings":[{"key":"project","label":"프로젝트","help":null,"placeholder":"demo","required":true,"multiple":false}],"secrets":[],"tools":{"read":["notes_search","notes_get"],"approval":[],"preflight":{}},"guide":true,"icon":false,"quarantined":false,"signed":true,"installed":null},"problems":[]}
```

`<path>` may also be this install's folder of an installed package (`<data-root>/tools/<id>`, `list`'s `path`; another
data root's is no package): inspect shows its settings, secrets and tools again, and install from it with new `--set`,
`--read` or `--approval` changes them (the folder is copied before it is swapped in; `state/tools/<id>/` kept).

`tool probe <path> [--set key=value]… [--trust]`: not run when the package has problems, a setting is wrong or missing,
or it is quarantined without `--trust` (with it: a scratch copy without the quarantine runs, the package stays as it
is). Otherwise its server is started once with the settings filled in, exactly HOME, PATH and its `env` (LocalPack's
environment for a server the bot starts, without secrets even when .env has them), cwd the data root, and asked
`tools/list` (MCPClient, 20 s). Declared tools it does not list are a problem; the line is still ok.

```json
{"ok":true,"tools":[{"name":"notes_search","description":"Search the team's invented notes","inputSchema":{"type":"object","properties":{"q":{"type":"string"}},"required":["q"]}},{"name":"notes_get","description":"One note by id","inputSchema":{"type":"object","properties":{"id":{"type":"string"}}}}],"problems":[]}
```

`mcpServers.<id>.autoExecute` (config only, never a manifest's; default none; each must be in `approvalTools` and have a
`preflight`): those approval tools run on anyone's request without the ✅ (`LocalPack.autoExecute` → `Core.proposal`
runNow), but only when their preflight passes — it ran, is not `isError`, and its `structuredContent` does not say
`"ok": false` (a blocked call); otherwise the ✅ request is posted as usual. `alwaysAsk` (rex_run) still wins.
The answering prompt's `actions` slot then names them, so the reply says it is being sent rather than waiting for ✅.
An install or reinstall writes the server verbatim, so it drops the key.

`tool install <path> [--set key=value]… [--read a,b] [--approval c] [--trust]`: the owner's choice of tools is checked
(`--read` only the package's read tools; `--approval` its approval tools, or read ones that should wait for ✅ too;
none in both; never a chosen approval tool's preflight tool; at least one), then the package is copied to
`<data-root>/tools/<id>/` (a fresh copy swapped in for an older version; `state/tools/<id>/` kept), its quarantine
removed only with `--trust`, `.slackme-install.json` written in it (0600; the only place the setting values live
besides the rendered args and env: `{"version":"1.0.0","settings":{"project":["demo"]},"read":["notes_search"],"approval":[]}`),
the guide copied to `workspace/knowledge/tools/<id>.md` (removed when the new version has none). Refused: a package with
problems, a quarantined one without `--trust`, and an id the config already uses for a server that is not this
package's. It prints the entry for the app to save; this command never writes the config:

```json
{"ok":true,"id":"fake-tx","server":{"command":"/Users/alex/Library/Application Support/SlackMe/tools/fake-tx/bin/fake-tx-mcp","args":[],"env":{"FAKE_TX_NETWORK":"fakenet"},"secretEnv":["FAKE_TX_KEY_FILE","FAKE_TX_CREDENTIAL"],"tools":[],"approvalTools":["send_tx"],"preflight":{"send_tx":"simulate_tx"}},"secrets":[{"env":"FAKE_TX_KEY_FILE","label":"서명 키 파일","kind":"file","required":true},{"env":"FAKE_TX_CREDENTIAL","label":"API 자격 증명","kind":"value","required":true}]}
```

The app saves `server` as `mcpServers.<id>` (app-save `config` patch, `confirmedPaths: ["mcpServers"]`: the loader
checks it like any entry), THEN each secret with app-save `secret` (`{"kind":"secret","key":"FAKE_TX_CREDENTIAL",
"value":"…"}`): besides `CLAUDE_CODE_OAUTH_TOKEN`, `ANTHROPIC_API_KEY` and `SLACK_USER_TOKEN` (their own shapes, as
before), it takes a key in some configured `mcpServers.*.secretEnv` that is upper-case and not reserved (never
`APPROVER_*` and the rest through this door). Its kind is the installed package's (a server written by hand: its first
secretEnv is a key file, the others values). A value is one line ≤ 4096 without `"` or `\` (written as `KEY="v"` when
not plain, which dotenv reads back as is); a key file's value is the absolute or `~/` path of an existing file. .env stays
0600; the reply is `{"ok":true,"changed":["FAKE_TX_CREDENTIAL"]}` or a fixed error, never the value.

`tool remove <id>`: deletes `<data-root>/tools/<id>/` and the guide (`state/tools/<id>/` stays): `{"ok":true}`, or
`ok:false` when nothing is installed under that id. The app removes `mcpServers.<id>` itself; the secrets' `.env`
lines stay (app-save has no op that deletes one).

`tool list`: every installed package, by id. `configured`: the config's `mcpServers.<id>` runs this package (its command
lies in the package's folder); `commandOk`: the installed command passes the command checks; `settingsMissing`: required
settings install was not given (`.slackme-install.json`); `secretsMissing`: required secrets with no `.env` value, and
`kind: file` ones whose value names no file (an optional secret left unset is not missing). Values are never printed.

```json
{"ok":true,"tools":[{"id":"fake-tx","name":"Fake TX","version":"0.3.0","description":"Sends invented transfers after the approver's ✅.","path":"/Users/alex/Library/Application Support/SlackMe/tools/fake-tx","configured":true,"commandOk":true,"settingsMissing":[],"secretsMissing":["FAKE_TX_CREDENTIAL"]}]}
```

At run time an installed package is an ordinary `mcpServers` entry, with two Swift-only differences: LocalPack reads its
secrets' kinds from the installed manifest (`ToolLayout.package`: the server's command lies in `tools/<id>/`), so it is
ready when every required secret is set and every set `kind: file` one names an existing file ("키 없음 (NAME)" on the
dashboard for a missing value; a server written by hand keeps the first-secretEnv-is-a-key-file rule); and the egress
checks know a `secretEnv` value that is no path and names no readable file (`Egress.knownSecrets`), so a `kind: value`
secret is refused in posts whatever its name, within the known-secret check's limits: 16 characters or more (after a
`0x`), and not starting with `/` or `~/` (such a value is taken for a key file's path).
