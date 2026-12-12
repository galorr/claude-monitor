# Claude Monitor

macOS menu-bar app that tracks local Claude Code sessions (terminal + desktop).
Full spec: `docs/SPEC.md`. Deviations and choices: `docs/decisions.md` (log every one).

**Current phase:** all spec phases (0–5) are done; D-017 added background/artifact sections; D-018 added process CPU per session; D-019 names sessions by their Claude Code title; D-020 warns when macOS blocks the notifications; D-021 shows the Claude account per session and adds "Clear closed sessions". D-022 adds the weekly "What shipped" window, the Unchecked marker, the interruptions stats, and counts worktrees under their main repo. D-023 attributes old sessions to the right account from the desktop app's files and the transcripts.

## Rules
- Work phase by phase. Stop at each phase end with test instructions, then commit.
- Never commit secrets (Mongo URI goes in the Keychain). Never commit real events.jsonl.
- No business logic in SwiftUI views.

## Layout
- `hooks/claude-monitor-hook.sh`: appends one JSON line per event to
  `~/Library/Application Support/ClaudeMonitor/events.jsonl` (override: `CLAUDE_MONITOR_EVENTS_FILE`)
- `hooks/settings-snippet.json`: what the app's hook installer writes (manual reference; D-014)
- `fixtures/`: anonymised captured payloads; `fixtures/settings/` = settings.json cases for the installer;
  `fixtures/processes/` = process-table samples for the CPU attribution (D-018)
- `app/scripts/make-icon.swift`: renders AppIcon.icns at build time (D-017)
- `app/`: Swift package (no Xcode, D-009). `ClaudeMonitorCore` = all logic (incl. sync);
  `ClaudeMonitorMongo` = the only MongoKitten code; `ClaudeMonitor` = SwiftUI shell

## Build & test the app
```bash
bash app/scripts/test.sh        # unit + Mongo integration tests (not bare `swift test`, see D-009)
                                # integration tests start their own mongod; skipped if not installed
bash app/scripts/build-app.sh   # → app/build/ClaudeMonitor.app
```
State: `~/Library/Application Support/ClaudeMonitor/` (state.json, transitions.jsonl, sync.json);
log: `~/Library/Logs/ClaudeMonitor/app.log`. Mongo URI: Keychain (service `local.claude-monitor`).

## Test the hook
```bash
bash hooks/test-hook.sh   # smoke tests, writes only to a temp dir
```
