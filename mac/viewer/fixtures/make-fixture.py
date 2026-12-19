#!/usr/bin/env python3
"""Writes mac/viewer/fixtures/dashboard/: a fake, live-shaped state folder for dashboard snapshots.

Everything here is invented (ids carry FAKE, people are Alex / Sam / Jordan / Owner, repos are example-org/*). "Now" is
2026-12-11T13:53:00Z (22:53 KST); render with
  TZ=Asia/Seoul SLACKME_TEST_NOW=2026-12-11T13:53:00Z SLACKME_TEST_STATE_DIR=<this>/dashboard \
  SLACKME_TEST_CONFIG=<this>/dashboard/config.json SlackMe --snapshot out.png --view dashboard [--page actions]
with a test build of the app (SELFTEST=1 mac/viewer/build.sh, with its own BUNDLE_ID and APP_OUT): an app built without
SELFTEST has no --snapshot and reads no SLACKME_TEST_* variable, so given these it just starts, on the real data.
Edge cases on purpose: an answer at 2026-12-10T15:30Z (00:30 KST → counts on 12-11), approved actions at
2026-12-11T00:30Z and 2026-12-10T23:30Z (both on 12-11 in KST, though the second is 12-10 in UTC), a review waiting for
✅, a pending approval with no deadline (records carry none yet), an older record with no summary (shown by its type), a
failed review-site publish, two failed searches today. The pack's status line is in health.json packStatus; there is
no packTitle, so the page is 작업.
"""
import json
import os
import random
from datetime import datetime, timedelta, timezone

random.seed(7)
HERE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "dashboard")
os.makedirs(HERE, exist_ok=True)
UTC = timezone.utc
NOW = datetime(2026, 12, 11, 13, 53, tzinfo=UTC)
LIVE_FROM = datetime(2026, 12, 11, 11, 40, tzinfo=UTC)  # the activity log "started" here; earlier = restored
CH = {"eng": "C0FAKECHAN1", "ops": "C0FAKECHAN2", "general": "C0FAKECHAN3", "alerts": "C0FAKECHAN4"}
DM = ["D0FAKEDM001", "D0FAKEDM002"]
PEOPLE = [("U0FAKEUSER1", "Alex"), ("U0FAKEUSER2", "Sam"), ("U0FAKEUSER3", "Jordan")]
OWNER = ("U0FAKEOWNER", "Owner")
REPOS = {"web": "example-org/web-app", "api": "example-org/api-server", "mobile": "example-org/mobile-app"}


def iso(d):
    return d.astimezone(UTC).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def ms(d):
    return int(d.timestamp() * 1000)


def slack_ts(d):
    return f"{d.timestamp():.6f}"


events = []


def answer(at, channel, status, route=None, live=False, latency=None, text=None, who=None):
    latency = latency if latency is not None else random.choice([45, 70, 95, 140, 160, 210, 300, 420])
    asked = at - timedelta(seconds=latency)
    e = {"t": iso(at), "kind": "answer", "channel": channel, "ts": slack_ts(asked), "status": status,
         "reason": "dm" if channel.startswith("D") else random.choice(["mention", "question", "followup"])}
    if live:
        user, name = who or random.choice(PEOPLE)
        e.update({"user": user, "requester": name})
        if status in ("posted", "refused"):
            e.update({"route": route or "quick", "model": "opus" if route == "deep" else "sonnet",
                      "firstMs": int(latency * 1000 * (0.35 if route == "deep" else 0.9)), "doneMs": latency * 1000,
                      "costUsd": round(random.uniform(0.02, 0.4), 3), "text": text or "Where is the staging config documented?"})
            if status == "refused":
                e.update({"note": "personal", "text": "Any plans for the weekend?"})
    else:
        e["backfill"] = True
    events.append(e)
    return asked


# Restored era: 12-05 .. 12-11 11:40Z, metadata only (DMs are most of the traffic, mostly skipped).
day = datetime(2026, 12, 4, 15, 0, tzinfo=UTC)  # 12-05 00:00 KST
while day < LIVE_FROM:
    for _ in range(random.randint(10, 26)):
        at = day + timedelta(minutes=random.randint(0, 24 * 60 - 1))
        if at >= LIVE_FROM:
            continue
        hour_kst = (at.hour + 9) % 24
        if hour_kst < 7 and random.random() < 0.8:
            continue
        ch = random.choice([CH["eng"], CH["eng"], CH["ops"], CH["general"], CH["alerts"], DM[0], DM[1], DM[1]])
        if ch.startswith("D"):
            st = random.choice(["skipped", "skipped", "skipped", "posted"])
        elif ch == CH["alerts"]:
            st = "skipped"
        else:
            st = random.choice(["posted", "posted", "posted", "skipped", "refused"])
        answer(at, ch, st)
    day += timedelta(days=1)

# The KST-midnight edge case: 00:30 KST on 12-11.
answer(datetime(2026, 12, 10, 15, 30, tzinfo=UTC), CH["ops"], "posted")

# Live era.
events.append({"t": iso(LIVE_FROM), "kind": "boot", "status": "live", "user": OWNER[0], "requester": OWNER[1]})
live = [
    (datetime(2026, 12, 11, 11, 52, tzinfo=UTC), CH["eng"], "posted", "deep", 260, f"Can we merge PR #61 today? <@{OWNER[0]}> the CI check is still flaky"),
    (datetime(2026, 12, 11, 12, 5, tzinfo=UTC), DM[0], "posted", "quick", 48, "Where is the staging config documented?"),
    (datetime(2026, 12, 11, 12, 20, tzinfo=UTC), DM[1], "skipped", None, None, None),
    (datetime(2026, 12, 11, 12, 34, tzinfo=UTC), CH["ops"], "posted", "quick", 75, "Which build is on staging right now?"),
    (datetime(2026, 12, 11, 12, 50, tzinfo=UTC), DM[0], "refused", "quick", 40, None),
    (datetime(2026, 12, 11, 13, 10, tzinfo=UTC), CH["eng"], "posted", "deep", 380, "Could you review api-server#3?"),
    (datetime(2026, 12, 11, 13, 31, tzinfo=UTC), CH["alerts"], "skipped", None, None, None),
]
for at, ch, st, route, lat, text in live:
    asked = answer(at, ch, st, route=route, live=True, latency=lat, text=text)
    if st in ("posted", "refused"):
        thread = None if ch.startswith("D") else slack_ts(asked)
        if route == "deep":
            events.append({"t": iso(asked + timedelta(seconds=lat * 0.35)), "kind": "post", "channel": ch, "threadTs": thread,
                           "ts": slack_ts(asked + timedelta(seconds=lat * 0.35)), "status": "sent", "text": ":robot_face: On it, I'll summarize shortly."})
        events.append({"t": iso(at - timedelta(seconds=1)), "kind": "post", "channel": ch, "threadTs": thread,
                       "ts": slack_ts(at - timedelta(seconds=1)), "status": "sent",
                       "text": ":robot_face: Short answer: *yes* :white_check_mark: details are in <https://example.com/docs|the doc>."})
events.append({"t": iso(datetime(2026, 12, 11, 13, 12, tzinfo=UTC)), "kind": "post", "channel": DM[1], "status": "failed",
               "note": "MCP timeout after 60s", "text": ":robot_face: I'll check again tomorrow morning."})
events.append({"t": iso(datetime(2026, 12, 11, 13, 11, tzinfo=UTC)), "kind": "review", "repo": REPOS["api"], "number": 3,
               "channel": CH["eng"], "status": "queued", "requester": PEOPLE[0][1]})
events.append({"t": iso(datetime(2026, 12, 11, 13, 20, tzinfo=UTC)), "kind": "review", "repo": REPOS["mobile"], "number": 12,
               "channel": CH["eng"], "status": "failed", "note": "review tool: no JSON output"})
events.append({"t": iso(datetime(2026, 12, 11, 13, 40, tzinfo=UTC)), "kind": "action", "channel": CH["ops"], "status": "success",
               "requester": OWNER[1], "text": "sent 50 credits to Alex"})
events.sort(key=lambda e: e["t"])
with open(os.path.join(HERE, "activity.jsonl"), "w", encoding="utf-8") as f:
    for e in events:
        f.write(json.dumps({k: v for k, v in e.items() if v is not None}, ensure_ascii=False) + "\n")

PID = 4242
cfg = {"poll": {"daySec": 180, "nightSec": 900, "dayMaxSec": 300, "dayStartHour": 8, "dayEndHour": 23},
       "repoRefreshIntervalSec": 900, "repoMaxAgeSec": 300, "answerTimeoutSec": 360, "knowledgeIntervalSec": 1800,
       "chatDecisionsIntervalMin": 30, "reviewApprovalTtlHours": 24, "reviewAutoApprove": True, "reviewTimeoutMin": 25}
health = {"v": 1, "pid": PID, "mode": "live", "startedAt": ms(LIVE_FROM), "updatedAt": ms(NOW - timedelta(minutes=3)), "cfg": cfg,
          "tick": {"startedAt": ms(NOW - timedelta(minutes=4)), "endedAt": ms(NOW - timedelta(minutes=3)), "okAt": ms(NOW - timedelta(minutes=3)),
                   "ok": True, "streak": 0, "found": 72, "fresh": 1, "ms": 61000},
          "failures": [ms(NOW - timedelta(days=d, hours=h)) for d, h in [(5, 2), (3, 7), (1, 4), (0, 3), (0, 1)]],
          "next": {"at": ms(NOW + timedelta(minutes=2)), "sec": 300},
          "signals": {"count": 4, "lastAt": ms(NOW - timedelta(minutes=41))},
          "packStatus": [{"label": "오늘 보낸 크레딧", "value": "200 / 1000 credits", "warn": False}]}
open(os.path.join(HERE, "health.json"), "w").write(json.dumps(health))
open(os.path.join(HERE, "poll.pid"), "w").write(str(PID))
open(os.path.join(HERE, "signal-auth.json"), "w").write(json.dumps({"port": 1, "token": "fixture-not-a-token"}))


def job(id_, repo, num, status, created, **kw):
    j = {"id": id_, "repo": repo, "number": num, "status": status, "channel": CH["eng"], "threadTs": slack_ts(created),
         "createdAt": ms(created), "attempts": 1, "requester": PEOPLE[0][0], "request": "(fixture)"}
    j.update(kw)
    return j


findings = [{"title": "(fixture)"}] * 2
reviews = {"jobs": [
    job("r1", REPOS["web"], 58, "posted", NOW - timedelta(days=4, hours=2), finishedAt=ms(NOW - timedelta(days=4, hours=1, minutes=48)),
        githubUrl=f"https://github.com/{REPOS['web']}/pull/58#pullrequestreview-1",
        result={"findings": [], "stats": {"minutes": 11}}),
    job("r2", REPOS["web"], 61, "awaiting_approval", NOW - timedelta(hours=8, minutes=20), approvalAt=ms(NOW - timedelta(hours=8)),
        approvalMsgTs=slack_ts(NOW - timedelta(hours=8)), result={"findings": findings, "stats": {"minutes": 9}}),
    job("r3", REPOS["mobile"], 12, "failed", NOW - timedelta(minutes=40), finishedAt=ms(NOW - timedelta(minutes=33))),
    job("r4", REPOS["api"], 2, "not_posted", NOW - timedelta(days=1, hours=3), finishedAt=ms(NOW - timedelta(days=1, hours=2, minutes=50)),
        result={"findings": [], "stats": {"minutes": 8}}),
    job("r5", REPOS["api"], 3, "running", NOW - timedelta(minutes=42), startedAt=ms(NOW - timedelta(minutes=6))),
]}
open(os.path.join(HERE, "reviews.json"), "w").write(json.dumps(reviews, ensure_ascii=False))

# What a pack records: its own intent (never read by the app), a display-ready summary and amount (absent on older records).
approvals = {"approvals": [
    {"id": "a1", "intent": {"type": "send_credits", "reason": "(fixture)"}, "summary": "Sam에게 크레딧 150 보내기", "amount": "150 credits",
     "channel": CH["ops"], "threadTs": "1796950000.000100", "requestMsgTs": "1796950000.000100", "approvalMsgTs": "1796950010.000100",
     "requester": PEOPLE[1][0], "createdAt": ms(datetime(2026, 12, 11, 0, 30, tzinfo=UTC)), "status": "done"},
    {"id": "a2", "intent": {"type": "send_credits", "reason": "(fixture)"}, "summary": "Sam에게 크레딧 50 보내기", "amount": "50 credits",
     "channel": CH["ops"], "threadTs": "1796946400.000100", "requestMsgTs": "1796946400.000100", "approvalMsgTs": "1796946410.000100",
     "requester": PEOPLE[1][0], "createdAt": ms(datetime(2026, 12, 10, 23, 30, tzinfo=UTC)), "status": "done"},
    {"id": "a3", "intent": {"type": "restart_worker", "reason": "(fixture)"}, "channel": CH["eng"], "threadTs": "1796700000.000100",
     "requestMsgTs": "1796700000.000100", "approvalMsgTs": "1796700010.000100", "requester": PEOPLE[2][0],
     "createdAt": ms(NOW - timedelta(days=3)), "status": "failed"},
    {"id": "a4", "intent": {"type": "send_credits", "reason": "(fixture)"}, "summary": "Alex에게 크레딧 30 보내기", "amount": "30 credits",
     "channel": CH["ops"], "threadTs": slack_ts(NOW - timedelta(minutes=10)), "requestMsgTs": slack_ts(NOW - timedelta(minutes=10)),
     "approvalMsgTs": slack_ts(NOW - timedelta(minutes=9)), "requester": PEOPLE[0][0], "createdAt": ms(NOW - timedelta(minutes=10)),
     "status": "pending"},
]}
open(os.path.join(HERE, "approvals.json"), "w").write(json.dumps(approvals))
open(os.path.join(HERE, "site-state.json"), "w").write(json.dumps(
    {"ok": False, "at": ms(NOW - timedelta(hours=5)), "why": "공개 페이지는 사람이 확인해야 다시 게시돼요 — 공유 범위를 조직으로 바꿔 주세요"}, ensure_ascii=False))
open(os.path.join(HERE, "repo-fetch.json"), "w").write(json.dumps({"web-app": ms(NOW - timedelta(minutes=12)), "api-server": ms(NOW - timedelta(minutes=12))}))
open(os.path.join(HERE, "chat-decisions.json"), "w").write(json.dumps({"lastRunAt": ms(NOW - timedelta(minutes=8))}))
open(os.path.join(HERE, "poll.json"), "w").write(json.dumps({"lastDigestAt": ms(NOW - timedelta(minutes=20))}))
# The Swift bot's own files: its session records (counts, times and a warning only) and `slackme-bot doctor`.
open(os.path.join(HERE, "session-memory.json"), "w").write(json.dumps({
    "v": 1, "lastRunAt": ms(NOW - timedelta(minutes=14)), "sessions": {"FAKE-SESSION-1": {}, "FAKE-SESSION-2": {}, "FAKE-SESSION-3": {}},
    "warning": {"kind": "egress", "count": 1, "at": ms(NOW - timedelta(hours=3))}}))
open(os.path.join(HERE, "backends.json"), "w").write(json.dumps({"v": 1, "checkedAt": iso(NOW - timedelta(hours=2)),
    "claude": {"state": "ok", "path": "/opt/fake/bin/claude", "source": "PATH", "version": "2.1.346 (Claude Code)", "problem": None,
               "login": "logged_in", "loginMethod": "oauth", "use": "main", "roles": ["answer", "router", "scope", "text", "reviewB", "reviewVerify"],
               "sandboxAuth": "oauthToken"},
    "codex": {"state": "ok", "path": "/opt/fake/bin/codex", "source": "PATH", "version": "0.120.0", "problem": None, "login": "unknown",
              "loginMethod": None, "use": "detect-only", "roles": []},
    "agy": {"state": "missing", "path": None, "source": None, "version": None, "problem": None, "login": "unknown", "loginMethod": None,
            "use": "review-a", "roles": ["reviewA"]}}, indent=2))
open(os.path.join(HERE, "config.json"), "w").write(json.dumps({"trigger": {"channelNames": {
    CH["eng"]: "#eng", CH["ops"]: "#ops", CH["general"]: "#general", CH["alerts"]: "#alerts"}}}, ensure_ascii=False))
print(f"fixture: {HERE} ({len(events)} activity lines)")
