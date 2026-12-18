# Plan: Clock in and out from the command line

*Planned and challenged in conversation (two review rounds), saved to `pending/` at
the start of the build and moved here in the same branch.*

## Problem

Every clock action needed the menu: no alias, script or keyboard launcher could
check in, take a break, resume or check out.

## Findings

- `BizneoClient.performChrono` (`BizneoClient.swift:309`) already re-reads Bizneo's
  clock, refuses an action the state no longer allows (`ChronoAction.isAllowed`,
  `Models.swift:235`) and sends the request the web app sends. A CLI only needs to
  map a word to a `ChronoAction` and report the outcome.
- The menu's quick check-in and the reminder's **Check in** button pick the project
  the user last chose from the submenu, then the Settings default, and treat an empty
  id as no project. That choice lived in two separate expressions of
  `StatusItemController`.
- On macOS 27 a process started from a shell reads Chrome's data as its terminal. A
  read from a shell without that permission fails with "Operation not permitted".
  In Terminal.app the first read made macOS ask; once **Files & Folders → Terminal →
  Google Chrome** was allowed, the read worked.
- Launching the bundle through `open` uses the app's own permission, but `open`
  returned 0 where a direct run of the same arguments returned 2, so it can't carry
  an exit code.
- No shipped code read `performChrono`'s return value: the menu refreshes instead.

## Design

`BizneoCompanion --clock in|break|resume|out`, run directly from Terminal
(0.7.0 and later). Checked in this order; messages and errors go to stderr, the
success line to stdout.

| Case | Exit |
|---|---|
| Word missing or unknown: usage | 2 |
| Run together with `--demo` (the demo uses its own config and never sends) | 2 |
| Settings → Clock → **Show clock in/out actions** is off | 2 |
| Tenant or User ID empty, before any Keychain prompt | 2 |
| The clock's state doesn't allow the action: "Nothing sent: you're working; use --clock break or --clock out." A refused `in` adds the project it would use | 3 |
| Clock state unreadable, not logged in (names host and Chrome profile), Chrome blocked (names the Files & Folders permission), any other error (says a retry is safe) | 1 |
| Sent, and the reply or one fresh read shows the expected state: "Checked in: project 123, telework." / "On a break." / "Working again." / "Checked out." | 0 |
| Sent, but the state still differs, or the fresh read fails | 1 |

1. `ChronoAction.quickProjectId(lastProjectId:config:)` and
   `ChronoAction.lastProjectIdKey` in BizneoCore (`Models.swift:254`). The menu's
   label and quick check-in use them, and so does `--clock in`, so the two can't
   drift apart.
2. `ChronoAction.resultingStatus` (`Models.swift:245`), shared with `Demo.perform`.
3. `ClockCLI` (`ClockCLI.swift`): pure `action(for:)`, `refusal(word:demo:config:)`,
   `failure(_:action:config:)` and `done(_:)`, plus `run`, which sends from a `Task`,
   calls `exit` there and parks the main thread in `dispatchMain()`.
4. `main.swift`: the `--clock` branch runs after `--version`, before `--probe`.

The running menu-bar app isn't told: it catches up at its next refresh, or with
**Refresh now**.

## Decisions

- [x] Scope: four words, no `--project` or `--office` flags, no Shortcuts.
- [x] `in` uses the menu's project: last picked, then the default.
- [x] Nothing sent gets its own exit code, 3, for every refused combination; the
  message names the state and the word that works.
- [x] **Show clock in/out actions** off: the CLI refuses too (exit 2). The setting
  makes the app read-only, and the CLI follows it.
- [x] Run directly, with the terminal's own Chrome permission, not through `open`.
- [x] No message to the running app.
- [x] No confirmation on `out`: typing the command is the confirmation.
- [x] The self-test covers the Settings refusal with a made-up config, so no live
  check has to switch the user's setting off.

## Tests

`--selftest`, sections *quick check-in project* and *clock CLI*: the project choice
(last pick, default, `""` either side, none); each word's action and unknown words;
each action's resulting status; each refusal (usage, `--demo`, setting off, empty
Tenant or User ID); exit 3 with its message for `in` while working (with the
project), `resume` while checked out and `break` on a break; exit 1 for an
unreadable clock and every other error; the login, Chrome-access and retry messages;
the success lines.

## Verification

- `swift build` and `swift test` (13 tests) pass; `--selftest` passes. Twelve
  negative controls each fail the check they target: default before the last pick,
  empty id kept, `in` ignoring the last pick, break → working, the `--demo`, setting
  and empty User ID refusals skipped, an unreadable clock as exit 3, the wrong word
  after a refusal, no project in a refused `in`, no retry hint, no project in the
  success line.
- Changed-line coverage 87 % (80 % without the self-test). Not covered offline:
  `send` (needs live Bizneo) and the menu's five rewired lines.
- Offline: `--clock`, `--clock junk` and `--clock --demo working` print the usage,
  `--demo working --clock break` and `--clock break --demo` refuse; all exit 2 at
  once, with no Keychain prompt.

## Known limits

- **The menu bar lags** until its next refresh (10 minutes by default, paused while
  the Mac sleeps). A Slack status set before can stay up to twice that long.
- **Each run reads the cookie afresh**, so the Keychain asks every time unless the
  app has **Always Allow**.
- **A timeout after sending** reads as a failure (exit 1) even if Bizneo took the
  action. Running the same command again is safe: the state check refuses a repeat.
- **A `swift run` binary** has no bundle id (`--version` shows `+dev`), so it doesn't
  read the app's last-picked project. Test `--clock` from a built `.app`.
- **Two clock actions at the same moment** (CLI and menu, or two terminals) could
  both pass the state check, as the menu and the phone already can.
