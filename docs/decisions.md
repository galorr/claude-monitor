# Decisions & deviations log

Newest last. Each entry: what, why, spec impact.

## D-001 — Claude Code hooks reference (summary, 2026-10-17, CLI 2.1.292 / desktop-bundled 2.1.295)
Source: https://code.claude.com/docs/en/hooks. Field names below come from the docs;
the Phase 0 capture (fixtures/) is the source of truth where they disagree.

**Where:** user-level hooks go in `~/.claude/settings.json` under `"hooks"`:
`{ "<Event>": [ { "matcher": "...", "hooks": [ { "type": "command", "command": "...", "timeout": N, "async": bool } ] } ] }`.
Matcher omitted / `""` / `"*"` = all. All matching hooks for an event run **in parallel**.

**Common stdin fields (all events):** `session_id`, `transcript_path`, `cwd`,
`permission_mode`, `hook_event_name`; optional `prompt_id`, `effort.level`,
`agent_id` / `agent_type` (subagents).

| Event | Extra fields | Matcher values |
|---|---|---|
| SessionStart | `source` (startup/resume/clear/compact/fork), `model`?, `session_title`? | source |
| UserPromptSubmit | prompt text (docs summary says `prompt_text`; historically `prompt` — verify in capture), `turn_number` | — |
| Notification | `notification_type` (permission_prompt, idle_prompt, auth_success, elicitation_dialog, agent_needs_input, agent_completed, …), `message` | notification_type |
| PermissionRequest | `tool_name`, `tool_input`, `tool_use_id` | tool name |
| Stop | `stop_hook_active`, `last_assistant_message`, `stop_reason`, `turn_number` | — |
| StopFailure | turn ended by API error | — |
| SessionEnd | `reason` (clear/resume/logout/prompt_input_exit/other) | reason |

**Timeouts:** command hooks default 600s; UserPromptSubmit 30s; **SessionEnd has a 1.5s
shared budget** for all its hooks. `"async": true` runs the hook in the background so it
can never delay Claude.
**Exit codes:** 0 = ok (stdout on SessionStart/UserPromptSubmit is injected as context →
our hook must print nothing); 2 = block (must never use); other = non-blocking error.
**Env in hook:** `CLAUDE_PROJECT_DIR`, `CLAUDE_EFFORT`, `CLAUDE_CODE_REMOTE`, plus
the inherited environment.

## D-002 — Mongo database: `agent_memory`, not `claude_monitor`
User instruction (2026-10-17): URI `mongodb://127.0.0.1:27017/agent_memory?directConnection=true`,
store in the existing `agent_memory` db in **new collections**. To avoid clashing with
memory-agent's collections they will be prefixed: `claude_monitor_events`,
`claude_monitor_sessions`. Spec's "dedicated user with readWrite on claude_monitor only"
is not applicable as given (URI has no credentials) — revisit in Phase 3.
Observed: 27017 is a **native mongod** bound to 127.0.0.1/::1 (not Docker); the Docker
`memory-agent-mongodb` container is on 127.0.0.1:27018. Both loopback-only. Confirm in Phase 3.
The URI still goes in the Keychain, never in the repo.
**Confirmed in Phase 3 (2026-10-18):** native mongod 8.3.4 on 127.0.0.1:27017 (Homebrew,
loopback only), database `agent_memory`, prefixed collections. **No auth / no dedicated user**
(the user's choice; the server is loopback-only). Settings warns if a URI is not loopback.

## D-003 — Extra hook events in the spike
Beyond the five spec events we also capture `PermissionRequest`, `PostToolUse` and
`StopFailure`. Reason: after a permission prompt is approved, no spec event fires until
`Stop`, so the session would sit in `needs_permission` for the whole turn.
`PostToolUse` (async, so no added latency) is the signal for "back to working";
`PermissionRequest` may be a faster/more precise permission signal than the
Notification; `StopFailure` avoids a turn that died on an API error looking `working`.
Final event set decided after analysing the capture.

## D-004 — Hook implementation choices
- `async: true` on every event except SessionEnd (async may be dropped at process exit;
  hook takes ~0.1s, inside the 1.5s budget). Consequence: lines can land slightly out
  of order → the app orders per session by `ts`, not by file position.
- Git branch read from `.git/HEAD` in pure bash (handles worktrees' `.git` file),
  no `git` fork → no timeout needed, can't hang on a locked repo.
- One `ps` call; we walk the ancestry to find the `claude` process and record
  `claude_pid`, `tty`, `claude_path`, `proc_chain`. `claude_pid` will let the sweeper
  detect dead sessions with `kill -0` (faster than the 6h timeout).
- Additive fields: `ts`, `event_id`, `hostname`, `hook_version`, `git_root`,
  `git_branch`, `claude_pid`, `tty`, `claude_path`, `proc_chain`, `env_names` (SessionStart).
- Truncation: every string ≤ 400 chars; if the line is still ≥ 3900 bytes, strings ≤ 120
  and drop arrays; final fallback keeps only key fields + `truncated: true`.
- Prints nothing to stdout (stdout would be injected into Claude's context).
- `CLAUDE_MONITOR_EVENTS_FILE` env overrides the output path (tests).

## D-005 — Early `source` signal (pre-capture observation)
`ps` on this Mac shows desktop-spawned sessions as
`~/Library/Application Support/Claude/claude-code/<ver>/<hash>/claude.app/Contents/MacOS/claude`
with parent `/Applications/Claude.app/Contents/Helpers/disclaimer` and no TTY, while
terminal sessions are plain `claude` with a `ttysNNN`. To be confirmed from the capture.

## D-006 — Bug fix: hook wrote nothing when any added field was empty
`select(. != "")` inside a jq object literal yields *no object* if the value is empty, so
the hook silently wrote nothing whenever there was no claude ancestor, no tty or no git
repo. Desktop sessions (no tty) would have looked like "desktop produces no events".
Now all fields are built and empty ones are removed afterwards. Regression tests are in
`hooks/test-hook.sh`.

## D-007 — Capture results (2026-10-18, fixtures/capture-2026-10-18.jsonl)
80 events: 3 terminal sessions in Terminal.app, 2 in the VS Code integrated terminal,
1 full desktop (Code tab, Local) session, and 2 desktop sessions closed by an app quit.
**Desktop sessions DO fire hooks** (all events seen: SessionStart, UserPromptSubmit,
PostToolUse, PermissionRequest, Notification, Stop, SessionEnd), so the design holds.

Observed payloads (they replace the D-001 guesses):
- The prompt field is `prompt` (not `prompt_text`). No `turn_number`, `stop_reason` or `session_title` fields.
- Stop: `stop_hook_active`, `last_assistant_message`, `background_tasks`, `session_crons`.
- PermissionRequest: `tool_name`, `tool_input`, `mcp_server`. It has **no** `tool_use_id`.
- Notification: `notification_type` + `message`. Seen: `permission_prompt`
  ("Claude needs your permission to use …") and `idle_prompt` ("Claude is waiting for your input").
  It carries no `permission_mode`.
- SessionEnd `reason`: `prompt_input_exit` (/exit) and `other` (app quit, VS Code terminal closed).
- Desktop `permission_mode` was `auto`; terminal sessions here were `bypassPermissions`.
- Timing: PermissionRequest fired 6s **before** the `permission_prompt` Notification, and
  `idle_prompt` fires ~60s after Stop when the user does not reply.
- No out-of-order lines in this capture (async hooks). The app still orders by `ts`.
- Largest line: 2.3KB (< 4KB limit).

**`source` rule** (evaluated on every event, first match wins):
1. `desktop` if any `proc_chain` entry contains `/Applications/Claude.app/` or
   `claude_path` contains `/Application Support/Claude/claude-code/`.
2. `terminal` if `tty` is non-empty (Terminal.app, iTerm2, VS Code terminal all have one).
3. otherwise `unknown`.
Backup signal on SessionStart only: `env_names` contains `CLAUDE_CODE_DESKTOP_APP_VERSION` (desktop only).

**Gaps** (the user chose to move on, so these are accepted): no StopFailure, no `idle_prompt`/user-initiated
SessionEnd from a desktop session. Sessions can appear with **no SessionStart** (started
before hooks were installed) or SessionEnd-only (VS Code terminals). The app must create
a session from any first event.
Added during Phase 1 testing: `fixtures/terminal-permission-2026-10-18.jsonl`, a terminal session
in `default` mode with two prompts. The first had PermissionRequest followed 6s later by the Notification,
as on desktop. The second was approved within 6s, so **no Notification fired at all**: PermissionRequest
is required, not just faster.

## D-008 — Event → state mapping (refines the spec's Phase 1 state machine)
| Event | Transition |
|---|---|
| SessionStart (startup/resume/clear) | → idle |
| SessionStart (compact) | no change (mid-turn compaction must not reset `working`); a closed or new session → idle |
| UserPromptSubmit | → working |
| PermissionRequest | → needs_permission (primary signal, 6s earlier than the Notification) |
| Notification `permission_prompt` | → needs_permission (fallback) |
| Notification `elicitation_dialog`, `agent_needs_input` | → waiting_input |
| Notification `idle_prompt` | → waiting_input **only if** the session was idle/working/needs_permission. After Stop (done_unreviewed/reviewed) it is just the 60s reminder and does not change state, otherwise every finished turn would flip to waiting_input |
| PostToolUse | needs_permission / waiting_input / idle → working (the permission was answered) |
| Stop | → done_unreviewed |
| StopFailure | → done_unreviewed (last_message = the error) |
| SessionEnd | → closed |
| "Mark reviewed" | done_unreviewed / waiting_input → reviewed |
| any event on a closed session | reopens it (resume) |
Events with `ts` older than the session's `last_event_at` update the metadata only, not the state.

## D-009 — No Xcode: SwiftPM-only build (deviation from "SwiftPM + Xcode project")
This Mac has the Command Line Tools only (Swift 6.4, macOS 27 SDK), and no Xcode.
- `app/` is a plain Swift package: `ClaudeMonitorCore` (all logic, no UI imports),
  `ClaudeMonitor` (SwiftUI shell), `ClaudeMonitorCoreTests` (Swift Testing).
- `app/scripts/build-app.sh` wraps the release binary into `app/build/ClaudeMonitor.app`
  (Info.plist with `LSUIElement`, ad-hoc `codesign`). This also gives the bundle identity
  that UNUserNotificationCenter needs in Phase 2.
- The CLT have no SwiftUI macro plugins, so `@State` and `@Observable` fail to compile.
  The UI therefore uses `ObservableObject` + `@Published` + `@ObservedObject` (property wrappers, not macros).
- `swift test` intermittently fails with "plugin for module 'TestingMacros' not found":
  SwiftPM sometimes omits `-plugin-path` for the test module. `app/scripts/test.sh`
  passes it explicitly, and it passed 5 out of 5 runs. Always use the script.
- If Xcode is installed later, an Xcode project can be added; nothing here depends on its absence.

## D-010 — Persistence of live state across relaunches
The spec persists `read_offset`, but sessions live in memory, and `acknowledged_at`
(Mark reviewed) exists nowhere in the events file. So the app saves one snapshot,
`~/Library/Application Support/ClaudeMonitor/state.json` = {cursor (offset + inode), sessions},
written atomically after each ingest. On launch it loads the snapshot and continues from the cursor.
If the snapshot is missing, unreadable or from another version, it replays events.jsonl from 0
(the file is the source of truth). Rotation is detected when the inode changes or the size drops below
the offset: reading restarts at 0 and a line is logged.
File watching: a DispatchSource on the file (write/extend/delete/rename) for instant updates,
plus a 2s poll that catches a file that doesn't exist yet or was replaced.
"Mark reviewed" is in the Phase 1 UI (the spec puts it in Phase 2) because without it the
badge can only grow. "Review all done" stays in Phase 2.

## D-011 — Sweeper and notification rules (Phase 2)
**Sweeper** runs at launch, then every 60s, and whenever settings change. For each session not closed/presumed_dead, the first matching rule wins:
1. no event for `deadAfter` (default 6h) → presumed_dead, in any open state (spec rule);
2. **an active session (idle/working/needs_permission/waiting_input/stale) whose `claude_pid`
   no longer exists** (`kill(pid,0)` fails with anything other than EPERM) → presumed_dead. This is an addition to the spec: without it a killed
   terminal would show `working` → `stale` for 6h, failing the spec's own Phase 2 test.
   done_unreviewed/reviewed are exempt because the result still needs reviewing after the process exits.
   A session without a pid (old hook lines) is judged only by time. PID reuse could keep a dead session "alive"
   until the 6h rule; this is accepted.
3. working with no event for `staleAfter` (default 10 min) → stale.
Any later event revives the session through the normal transitions. closed/presumed_dead sessions are hidden from
the list once their last event is older than `hideEndedAfter` (24h); they stay in state.json.
Thresholds and a notifications on/off switch are in an inline Settings panel, saved in UserDefaults.

**Notifications** go out on a transition INTO needs_permission / waiting_input / done_unreviewed, with these extra rules:
- at most one per session per ingest batch, and only if the session is *still* in that state at the end of the batch
  (a prompt approved in the same batch stays silent);
- not for changes older than 5 min. Replaying the file at launch and the backlog after the app was off stay silent;
- the `idle_prompt` reminder after Stop changes no state, so it can't send a second notification;
- the identifier is `<session>.<state>`, so a repeat replaces the banner instead of stacking. Banners are removed when the
  session leaves an attention state or is marked reviewed.
"Review all done" reviews done_unreviewed only. waiting_input still needs an answer.

## D-012 — Notification click opens a session window
SwiftUI has no API to open a MenuBarExtra window programmatically. The first attempt clicked the
status item's button (found by walking `NSStatusBarWindow`'s views). The log proved the click arrived and
the button was pressed, but the MenuBarExtra ignored the synthetic click and nothing opened (2026-10-18).
Now a notification click opens a small floating `NSWindow` (`SessionWindow`) at the top right of the
screen, hosting the same `SessionListView` with the clicked session highlighted and scrolled into view.
It uses public API only. The menu-bar dropdown is unchanged. Notifications need the .app bundle; when run unbundled (`swift run`) they are
disabled with a log line.
Authorization is requested on `NSApplication.didFinishLaunchingNotification`, not in `App.init`.
Requesting from `App.init` failed immediately with UNErrorDomain Code=1 "Notifications are not allowed
for this application", and no prompt was shown (seen in testing on 2026-10-18).

Testing note: closing a terminal window is NOT a kill. claude gets SIGHUP, fires SessionEnd
(`reason: other`) and the session is `closed`. Only an abrupt death (`kill -9`, crash, power loss)
leaves no SessionEnd, so that is the case where the pid check turns it `presumed_dead`.
Headless `claude -p` (seen in Phase 2 testing): the process exits right after the turn, so the
async `Stop` hook is sometimes dropped and only SessionStart/UserPromptSubmit/SessionEnd arrive.
Interactive sessions are unaffected. Headless runs are not a target of this app.

## D-013 — Phase 3: Mongo sync design
- **MongoKitten 7.16.3** (released 2026-05-20, maintained). Checked before writing code: it builds with the
  CLT-only Swift 6.4 toolchain and talks to mongod 8.3.4 (insert/count/drop spike).
- **Targets:** `ClaudeMonitorCore` defines `PersistenceStore`, `InMemoryStore` (reference
  implementation for tests) and `SyncEngine`. `ClaudeMonitorMongo` is the only target that
  imports MongoKitten (`MongoStore`). The app shell wires them together.
- **Raw commands** instead of MongoKitten's helpers: `insertMany` cannot set `ordered:false`,
  and the duplicate-key handling must be explicit (11000 = already synced).
- **Collections** (in `agent_memory`, D-002): `claude_monitor_events` (the full hook line plus `ts` as
  a BSON date; unique `event_id`, `{session_id:1, ts:-1}`, TTL on `ts`), `claude_monitor_sessions`
  (`_id` = session id; state, repo, epic_key, updated_at), and **`claude_monitor_transitions`
  (an addition to the spec)**.
- **Why a transitions collection:** the medians need the time of each state change, and some
  changes (reviewed, stale, presumed_dead) are made by the app, not by a hook. The engine
  appends every change to a local `transitions.jsonl`, which the sync tails exactly like
  events.jsonl. So app-made changes survive a Mongo outage too. Ids are
  `<session>|<state>|<ms>`, so a replay deduplicates. On first launch with no journal, it is
  backfilled from the part of events.jsonl the snapshot has already consumed. TTL on `at`, same retention as events.
- **Sync progress:** `sync.json` holds a cursor per file, separate from state.json (contract #3).
  Batches of ≤200 lines; the cursor advances after each batch the store accepted, so a
  failure re-sends at most one batch. Exponential backoff 1s→60s, then reconnect. sync.json
  stores a SHA-256 of the URI (never the URI): a different URI syncs everything again.
- **Sessions:** upserted with filter `{_id, updated_at: {$lte: new}}` + upsert. If the stored copy
  is newer, the upsert collides on `_id` (11000) = skipped. The engine's first update carries all
  sessions, so a relaunch re-sends anything that was pending at quit.
- **Medians:** from transitions with `$setWindowFields` + `$shift`, ordered by (at, _id) per session:
  needs_permission until the next transition; done_unreviewed until the next one, only when the next one is
  reviewed. Mongo returns the durations and Swift (`StatsMath`) takes the median, so Mongo and
  InMemoryStore agree exactly (an integration test checks this). Session counts = sessions with
  `updated_at` in the range.
- **History:** paged by an `(ts, event_id)` cursor, so events with equal timestamps are not skipped.
- **Dates:** BSON stores milliseconds and MongoKitten truncates `seconds*1000`, so a parsed
  `.811` (held as .81099…) became `.810`. Every date written or queried is rounded to the nearest
  millisecond first (`bsonDate`). Transition times are whole milliseconds from the start.
- **Integration test:** starts its own throwaway mongod (free port, temp dbpath, loopback) and
  stops/starts it. The real server is never touched. It is skipped if mongod is not installed.
- **Known gap:** if events.jsonl is rotated while Mongo is down, the unsynced tail of the old file is
  not synced (nothing rotates it today).

## D-014 — Phase 4: hook installer
- **Marking our entries:** the hook command carries a trailing shell comment:
  `bash "$HOME/Library/Application Support/ClaudeMonitor/bin/claude-monitor-hook.sh" # managed by Claude Monitor`.
  An extra JSON key on the hook object could break Claude Code's settings validation, while a comment can't;
  the shell ignores it (checked with `/bin/sh -c`). Ours = any hook whose command runs
  `claude-monitor-hook.sh`; managed = it also has the marker.
- **Hand-added entries** (Phase 0 told the user to merge `settings-snippet.json`, which ran the
  repo copy) are shown as "added by hand". **Take over** replaces each of them where it is with
  the managed command. Otherwise every event would fire twice. This is the one case where the
  installer changes an entry it did not write, and only entries that run our own script.
- **Merge rules:** other hooks are never removed, reordered or changed. An existing entry of ours is
  updated where it is, a missing one is appended as its own group at the end of that event's list,
  and duplicates of ours are dropped. Our entries under events this version no longer uses are
  removed. Uninstall removes only ours, plus any group, event list or `hooks` object that became
  empty because of that. So install → uninstall gives back the original file byte for byte (tested).
- **Formatting:** Claude Code writes settings.json as `JSON.stringify(v, null, 2)` + newline. An
  order-preserving parser and printer (`JSONValue`, numbers kept as written) reproduces that
  exactly, so the diff is only our lines. Checked read-only against the real file: byte-identical
  round trip, and only the 8 Claude Monitor hook objects change.
- **Writing:** a timestamped backup goes to `~/Library/Application Support/ClaudeMonitor/backups/`
  (not next to settings.json, to keep ~/.claude clean). The file is re-read just before writing; if
  Claude Code changed it meanwhile, nothing is written. The write is atomic (temp file + rename),
  keeps the file mode, and follows a symlinked settings.json (so the link stays a link). Then it is validated
  (JSONSerialization + our entries present/absent). On failure the backup is restored. Malformed
  settings are never touched.
- **Script:** bundled in the .app (`Contents/Resources`), installed to `…/ClaudeMonitor/bin` by an
  atomic rename (a hook starting at that moment runs the old or the new script, never half a
  file). "Outdated" = our entries differ from what this version writes, or the installed script
  differs from the bundled one. Uninstall also deletes the installed script.
- `hooks/settings-snippet.json` now matches exactly what the installer writes (a test checks this).
- Running Claude sessions keep the hooks they started with (Claude Code reads hooks at startup).
  The repo copy of the script stays in place, so sessions still running the old command keep working.
- Not handled: `CLAUDE_CONFIG_DIR` (a GUI app doesn't see the shell's environment). Only `~/.claude/settings.json` is used.

## D-015 — Phase 5: jump, epics, hotkey
- **Where a click goes** (`JumpPlan`, pure, in Core): from the session's tty and **host app**, the
  outermost `.app` in the hook's process chain (new `Session.hostApp`).
  Terminal.app / iTerm2 + tty → AppleScript selects the tab whose `tty` matches, un-minimises and
  raises its window. Another host (VS Code's built-in terminal) → just activate that app (its
  tabs can't be targeted). Desktop → activate Claude.app. tty without host → search Terminal,
  then iTerm2. Ended sessions don't jump (the tty may belong to something else by now).
- The tty is validated (`/dev/tty` + letters/digits only) before it goes into AppleScript, since
  events.jsonl is input.
- Only running terminals are searched (`tell application` would otherwise launch them).
- **Automation permission:** Info.plist has `NSAppleEventsUsageDescription`, and macOS asks the
  first time. If denied (-1743), the terminal is still activated and the menu explains where to allow it.
  Ad-hoc signing: a rebuilt app may be asked again.
- **Epics:** `ListItem.items` groups sessions with an epic_key. Each epic sits where its most
  urgent session would sit in the flat list, so urgency order still holds. The header shows the
  session count and how many need attention; rows inside show the task id first. Collapsed
  epics are remembered (UserDefaults). A notification for a session in a collapsed epic expands it.
- **Hotkey:** default ⌃⌥M, configurable (recorded from a key press; needs ⌘, ⌃ or ⌥) and can be
  turned off. Carbon `RegisterEventHotKey` = global and needs no Accessibility permission. Since
  the MenuBarExtra can't be opened from code (D-012), the hotkey toggles the same session window a
  notification click opens. If the shortcut is taken, Settings says so.
- **Sync hardening (found while testing):** one full test run hung once and could not be
  reproduced (4/4 runs passed after). Every store call in `SyncEngine` now has a time limit
  (30 s, then reconnect), so a hung connection can't stall the sync while it says "connected". The
  Mongo test suite has a 2-minute limit.

## D-016 — Opaque background for the menu-bar list
- The MenuBarExtra window's default glass background turned a muddy, low-contrast grey when the
  list was short and the window sat over a light page. `SessionListView` now draws
  `windowBackgroundColor` behind its content (follows light/dark mode).

## D-017 — Background work, artifacts, notification icon, window sizing
- **Background section:** Claude Code reports background work in the hook payloads the app
  already receives, so no new hook event is registered. A Bash call with
  `run_in_background` returns `backgroundTaskId`; an async `Agent` call returns `agentId`
  (`status: async_launched`); and every `Stop` carries `background_tasks`, the list of what
  is still running (`id`, `type` shell|subagent, `status`, `description`, `command`,
  `agent_type`). Hook lines were already passing `tool_input` / `tool_response` through.
- **Completion is inferred**, since no registered hook fires when a task ends: a Stop whose
  `background_tasks` no longer lists a task finishes it at that Stop (a task-complete notice
  wakes the model, so a Stop follows soon after); SessionEnd and a presumed-dead session
  finish all their tasks. A truncated Stop line (no field) changes nothing. Out-of-order
  async hooks: a Stop older than a task's start leaves it running; a task first seen in a
  Stop snapshot is created from it. Finished tasks stay listed for 1 h and are dropped by the
  sweep after `hideEndedAfter`. Sync `Agent` calls are not tasks (the turn waited for them).
- **Artifacts section:** `PostToolUse` for the `Artifact` tool with `action` publish (or
  omitted) and a `url` in the response records an artifact keyed by URL (title, icon, repo,
  publish count); `delete` removes it; read/list/open/pin are ignored. Newest 20 shown, 30-day
  retention. Click opens the URL in the browser.
- Both live in `SessionStore` (so they replay with the events file and persist in state.json);
  old snapshots decode with them empty. Existing state.json is not replayed, so the sections
  fill as new events arrive. Task ids are only unique per session: the key is `<session>:<id>`.
  Sections are collapsible (remembered) and hidden when empty.
- **Notification icon:** each banner gets a `UNNotificationAttachment` thumbnail drawn from an
  SF Symbol on a tile in the row's state colour (red hand = permission, orange bubble = input,
  blue check = done). The attachment file is moved by the system, so a cached render is
  copied per post. The subtitle shows where the terminal is (the cwd folder name, then the branch); the
  body is the last message. The app also gets an icon now (`scripts/make-icon.swift`, rendered at build
  time with AppKit + iconutil, `CFBundleIconFile`), which is what the banner's app badge shows. That badge is macOS's own app-icon slot and
  cannot be removed or replaced per notification; Notification Center caches it per bundle id,
  so after the first build with an icon it needed `lsregister -f` + a restart of
  usernoted/NotificationCenter (or a logout) to stop showing the old blank tile.
- **Window sizing (the "empty area" bug):** the MenuBarExtra `.window` panel grows with its
  content but never shrinks back; after Settings was folded away the list sat in the middle
  of a tall window. `MenuBarWindowFitter`, an NSView behind the content, resizes the panel to
  the content on every layout, top edge fixed. Titled windows (hotkey / notification click) are
  left alone. The empty state is now a centred message (events path in its tooltip) and the
  header says "Nothing needs you" when all is quiet.
- **Noted, not changed:** the hook writes `tool_input.command` verbatim (truncated at 400
  chars), so secrets passed on a command line end up in events.jsonl and Mongo.

## D-018 — Process CPU per session (which Claude shells burn the CPU)
- **Goal:** show which shells and servers the Claude sessions started are using CPU, which
  are left running, and which have run for hours. Display only: no kill action (user's call).
  claude's own CPU is not counted (user's call), only what it started.
- **App-side sampling, no hook change:** the hook writes one line per event and cannot watch
  CPU over time. `ProcessMonitor` (Core, own queue, 5 s timer) reads the process table through
  libproc (`proc_listallpids`, `proc_pidinfo` BSD + task info) and `KERN_PROCARGS2`; no `ps`
  fork. Only processes of the current user are read; no entitlement is needed. `pti_total_*`
  are mach ticks (125/3 ns on Apple Silicon), converted with `mach_timebase_info`.
  Measured on a real machine (≈ 570 own processes, 8 claude processes): ≈ 10 ms per sample,
  ≈ 55 command lines read; command lines are cached per (pid, start time, name).
- **Spike findings (2026-11-05):** Bash tool shells, foreground and `run_in_background`,
  are direct children of the session's claude and run
  `zsh -c "source ~/.claude/shell-snapshots/snapshot-zsh-….sh … && eval '<command>' < /dev/null && pwd -P >| …"`.
  The command comes from the single-quoted word after `eval` (`'\''` unescaped). MCP servers
  are also direct children, started with claude. `claude bg-pty-host` / `bg-spare` are
  pre-warmed claude processes; once a session claims one, its `claude_pid` is that process
  and the normal walk applies.
- **Attribution (pure, `ProcessTree`):** each session's `claude_pid` is a root, if the process
  started no later than the session's last event (+5 s): otherwise the pid was reused. Several
  sessions on one claude (`/clear`): the newest owns it. Each direct child of a root is a group
  with its whole subtree, stopping at another session's claude (`claude -p` from a shell
  belongs to its own session). Kind: `shell` (snapshot marker in its args), `mcp` (started
  within 30 s of claude), `other`. A Claude shell whose parent is launchd is `orphaned`; its
  session is found through its snapshot file, learned while that claude was alive (in memory
  only, so not across app restarts).
- **CPU %:** difference of CPU time between two samples, per core like `top` (200 = two
  cores). A process born since the last sample is averaged over its own life. Keys are
  (pid, start time), so a reused pid never yields a bogus delta.
- **Shown:** a "Processes" section (busiest first) lists groups at ≥ 10 % CPU, leftovers, and
  shells older than 60 s (user processes in a tab: only at ≥ 10 %). Each row shows the command (first line), repo, CPU, age, the busiest
  process below it (`eslint .`), and "claude exited" / "session ended". Click opens the session.
- **Leftover** = a shell that is orphaned or whose session is closed / presumed dead. MCP
  servers are never leftovers: a live claude that outlived its session (an idle `bg-spare`
  after a presumed-dead session) keeps its servers by design.
- **Alerts** (Settings, on by default, also gated by the notifications switch): a group at
  ≥ `cpuAlertPercent` (150) for `cpuAlertMinutes` (2), with hysteresis (the clock restarts
  only below half the threshold); a leftover shell after 60 s of grace; a shell older than
  `longShellHours` (3). Each fires once per group. Identifier `proc.<kind>.<pid>@<start ms>`;
  click opens the session.
- **Not stored:** samples stay in memory. Nothing goes into events.jsonl (the hook's file) or
  Mongo.
- **Limits:** a child that outlives its Claude shell (the zsh exits, the child is reparented to
  launchd) has no snapshot marker and is not attributed. Processes of other users are invisible.
- **Per terminal tab (follow-up):** the Processes section is grouped by terminal tab, with a
  CPU total per tab (header: repos, host app, tty; click jumps to the tab), and a tab counts
  *everything* in it: also what the user runs there (`.terminal` groups, "yours"). Claude's
  Bash shells have no controlling tty (own session, `??` in ps), while its MCP servers keep
  the tab's, so a tab = claude's descendants ∪ processes whose controlling tty is the tab's,
  minus claude itself and the shell chain above it (login, -zsh). Only terminals of sessions
  with a running claude are scanned (a closed tab's tty can be reused); the newest live session
  on a tty owns it. The tty name from the hook (`ttys003`) is turned into a device with
  `stat(/dev/…)`. Sessions without a terminal (desktop app, `claude -p`) are a tab of their own;
  orphans of a forgotten session go under "Unknown session".
- **Badge always on:** a session with a running claude always shows `CPU n%` (grey, purple from
  25 %), counting everything in its tab; before, it appeared only from 25 %, so a quiet
  session looked like the feature was missing.
- **Seen during testing:** after a rebuild, the ad-hoc signature changes and the Keychain
  read of the Mongo URI at launch blocks on a macOS "allow access" prompt until it is answered.
  Pre-existing, not changed here.

## D-019 — Session titles from the transcript
- **Problem:** rows were named `repo · branch`. Several sessions in one checkout (five in
  `ace`) showed the same name and the branch the folder was on, not what each was doing.
- **Source:** Claude Code keeps a name per session in its transcript: `{"type":"ai-title",
  "aiTitle":…}` (auto titling) and `{"type":"custom-title","customTitle":…}` (`/rename`).
  Both are re-appended through the session, so the file's end holds the current one. Every
  hook payload carries `transcript_path`; no hook change.
- **Read:** `TranscriptTitle` reads the last 512 KB of the file (lines can be large API
  blobs), newest `custom-title` wins, else newest `ai-title`. If the tail has neither, the last
  known title is kept. The engine re-reads it for every session touched by a batch and for all
  sessions at launch; `SessionStore` stays pure (`setTitle`). Sessions saved before this have no
  `transcript_path`: the path is derived from cwd (`~/.claude/projects/<cwd, non-alphanumerics
  → "-">/<id>.jsonl`).
- **Shown:** the row keeps `repo · branch` (or epic) as its first line, and the title is a
  second line under it (user's call: folder first); no title → the row is as before. Same
  order in the History window. Notification titles use the title (subtitle keeps
  folder · branch). Synced to Mongo as `title`.

## D-020 — Say when macOS drops the notifications
- **Problem:** from 31 Oct to 28 Nov no banner was shown: the permission for the app was
  "denied" in System Settings (`granted=false status=1` at every launch), while the log kept
  writing `notified: …`. `UNUserNotificationCenter.add` reports no error for a notification
  the system drops, and nothing in the panel said so. What flipped the permission is not
  known (it happened during the D-017 icon work).
- **Check:** `NotificationPermission` (Core, pure) is derived from the system's settings:
  `allowed`, `denied`, `notDetermined` (prompt never answered), `hidden` (allowed, but banners
  off and not kept in Notification Center), `unavailable` (no .app bundle). The Notifier reads
  the settings at launch, before every post, and whenever a window of the app becomes key
  (the permission changes in System Settings, behind the app's back).
- **Shown:** an orange line under the panel header and under the Notifications toggle in
  Settings, with a button: "Open Settings" (System Settings → Notifications, on the app's
  entry: `x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=<bundle id>`)
  or "Allow…" (the system prompt again) when it was never answered. No line when
  notifications are turned off in the app's own settings.
- **Log:** a post that would be dropped is not sent and is logged as
  `notification not shown (<why>): <id>`; `notified:` now means it was handed to a system
  that shows it. The launch line is `notifications: <state>` and is repeated only on a change.
  Skipping the post also stops the thumbnail copies piling up in the temp folder (an
  attachment's file is only taken over by the system when the notification is delivered).

## D-021 — Which Claude account a session runs under; clearing closed sessions
- **Problem:** two Claude accounts on one Mac (desktop app and terminal), and nothing in the
  list said which one a session used.
- **Source (hook v2):** the desktop app puts `CLAUDE_CODE_ACCOUNT_UUID`,
  `CLAUDE_CODE_ORGANIZATION_UUID` and `CLAUDE_CODE_USER_EMAIL` in the hook's environment
  (they were already in `env_names`). Terminal and IDE sessions don't have them; the account is
  whoever is logged in to the config dir, `${CLAUDE_CONFIG_DIR:-$HOME}/.claude.json` →
  `.oauthAccount` (`accountUuid`, `organizationUuid`, `emailAddress`). The env wins; the file is
  read only on SessionStart and UserPromptSubmit (one `jq` over a ~300 KB file), so a `/login`
  to another account shows up at the next prompt, as it really does switch the running session.
  A set `CLAUDE_CONFIG_DIR` never falls back to `~/.claude.json` (that would name the other
  account). Written as `account_uuid`, `account_org`, `account_email`; kept in the
  truncated-line fallback.
- **Stored:** `Session.account` (`ClaudeAccount`), newest event wins, late events never
  overwrite. The uuid is the identity. The email is stored too (state.json and the user's own
  Mongo: `account_uuid` / `account_org` / `account_email`); it's the default name.
- **Shown:** a coloured capsule on each row with the user's label, else the email, only once
  more than one account has been seen (with one, it's noise). Colour = a stable hash of the
  uuid over a 6-colour palette (not `hashValue`, which changes per launch). Settings lists every
  account seen, each with a label field (`MonitorSettings.accountLabels`, uuid → label).
  History shows the email; Stats has "By account" (email, else uuid, else "(unknown)").
- **Old sessions:** see D-022 (filled from the config dir's login).
- **Clear closed sessions:** a Settings button removes every closed and presumed-dead session
  (also those already hidden by "Hide ended after") and their background tasks from the
  store and the snapshot, now. Mongo keeps their history. A later event for one of them
  creates it afresh. If the snapshot is ever lost, the events-file replay brings them back.

## D-022 — What shipped, unchecked turns, interruptions; worktrees count as their repo
- **Asked for after** the talk "Your attention is the bottleneck, not your agents" (Zack
  Proser, AI Engineer Europe 2026): see what shipped in a week, flag work no check covered,
  and find the interruptions worth removing.
- **Stats regrouped in Core:** stores now return raw reads (`sessionRows`, `permissionPrompts`,
  `transitions`, `pullRequests`; Mongo and the in-memory reference agree, checked by the
  integration test) and the SyncEngine groups them. By repo and by account are no longer
  Mongo `$group`s, so old documents get the same fixes as new ones without a migration.
- **Worktrees → their repo (`SourceRepo`):** `<repo>/.claude/worktrees/<x>` and
  `<repo>/.worktrees/<x>` by path alone (works after the worktree is deleted); otherwise the
  first `.git` up from the cwd: a `.git` *file* whose `gitdir:` is `<main>/.git/worktrees/<x>`
  belongs to `<main>` (sibling worktrees like `ace-wt-…`). A deleted sibling worktree keeps its
  own folder name. Stored as `Session.sourceRepo` / Mongo `source_repo`; resolved per cwd
  (cached) for rows without it. The row still shows the folder (D-019).
- **Accounts for old sessions:** replaced by D-023 (the first version gave them the
  config dir's *current* login, which merged two accounts into one).
- **Unchecked:** per turn (reset on each prompt) the session keeps the time of the last
  file edit (Edit / Write / MultiEdit / NotebookEdit) and of the last check: a Bash command
  whose command words name a test runner, build, linter or type checker (`test.sh`,
  `npm run lint`, `swift build`, `pytest`, `tsc`…; `git`/`cat`/`grep`… lines don't count),
  the `verify` / `code-review` / `simplify` / `security-review` / `run` skills, or a browser
  tool (behaviour check). Done with an edit after the last check → orange "Unchecked" on the
  row and ", unchecked" in the notification title. Edits made through Bash (`sed -i`,
  scripts) are invisible to it. Synced as `unchecked` for the recap.
- **What keeps interrupting you (Stats):** every PermissionRequest in the range, with the
  wait until the session's next event, grouped by what was asked: `Bash(<command prefix>)`
  (skips `cd … &&`, `VAR=…`, `sudo`; two words for git/npm/gh/docker/…), else the tool name;
  AskUserQuestion is "Questions from Claude" (no rule). Sorted by total waiting; each row can
  copy the permission rule (`Bash(npm test:*)`, `WebFetch`) for `permissions.allow`.
- **What shipped (`This week…` window):** sessions whose last event is in the week (Monday
  start; this / last / 2 weeks ago), by day, each with title, main repo, branch, account,
  working time (time in `working` from the transitions, clipped to the week; a stretch with
  no later transition counts at most 2 h) and the PRs it opened (`tool_response.gitOperation.pr`
  with action `created`). A session with neither working time nor a PR is left out. Totals
  and per-repo counts on top; "Copy as Markdown" for a standup or note. Needs Mongo, like Stats.
- **Hook v3:** when a line is still over 4 KB after the second pass, the last fallback now
  keeps `tool_name`, the scalar fields of `tool_input` / `tool_response` (120 chars) and
  `gitOperation`, instead of dropping them. 1,661 PostToolUse lines in the log had lost their
  tool name that way (large Edit patches), which would have hidden edits and PRs.
- **Settings scroll (follow-up):** with the Accounts list and the clear button, Settings no
  longer fit under a long list. It now sits in a ScrollView sized to its measured height,
  capped to the screen's visible height minus the list (≤ 520), header and footer (at least
  220 pt), the same measure-then-cap trick as the list (a bare ScrollView collapses to zero in
  the MenuBarExtra window).

## D-023 — Old sessions' account from what Claude Code left on disk
- **Problem:** D-022 gave every session without a hook-reported account the config dir's
  current login (`gal.claude`). The user has two accounts on one config dir and switched
  around 5 Dec, so ~830 `gal.orr` sessions were shown as `gal.claude`.
- **Sources, most exact first (`AccountDirectory`):**
  1. what the hook reported (v2+), never overridden;
  2. the desktop app files each session under
     `~/Library/Application Support/Claude/claude-code-sessions/<account uuid>/<org>/local_*.json`,
     whose head names the CLI session (`"cliSessionId"`): exact for desktop sessions;
  3. the transcript: Claude Code puts the login in the context ("The user's email address
     is <email>"); the first occurrence in the first 8 MB is read once per session (misses
     retried after a minute, as a new session writes it later). 1,162 of 1,236 transcripts
     have it;
  4. the timeline (stats and recap only): the one account all known sessions within ±3
     days used, or, with none that close, the nearest known sessions on both sides if they
     agree. When both accounts were in use, the session stays "(unknown)". Needed because
     Claude Code had already deleted ~214 old transcripts.
  The current login is no longer used as a fallback anywhere.
- **uuid ↔ email:** paired from `~/.claude.json` and its backups (`~/.claude.json*`, oldest
  first, so the current login wins) and from accounts the hook reported. An email with no
  known uuid becomes `email:<email>`.
- **Result on the real data (1,431 sessions):** 584 `gal.orr` + 560 `gal.claude` exact
  from disk, 244 more `gal.orr` by timeline, 43 unknown. The first pass reads ~1,400
  transcript heads in ~0.7 s; later passes are cached (ms).
- **Live store:** the engine shares the directory with the sync; a session whose account was
  only a guess gets the directory's answer, or none (the D-022 guesses are dropped).
- **Follow-up:** Settings → Accounts listed only the accounts of sessions currently in the
  panel, so an account with no session there (gal.orr) could not be labelled. It now lists
  every account known on disk (logins in `~/.claude.json*`, hook reports) too. The
  transcript scan now requires Claude Code's own wording after the email (". Use this email
  address…" / ". Use it only to identify…"), so an email quoted in a conversation (test
  strings, pasted text) is never taken for the login.
