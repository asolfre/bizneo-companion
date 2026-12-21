# Plan: Clock in and out from the command line

*Planned and challenged in conversation (two review rounds on the plan, one on the
built branch); no pending stage.*

## Problem

Every clock action needed the menu: no alias or Terminal script could check in, take
a break, resume or check out.

## Findings

- `BizneoClient.performChrono` (`BizneoClient.swift:309`) already re-reads Bizneo's
  clock, refuses an action the state no longer allows (`ChronoAction.isAllowed`,
  `Models.swift:235`) and sends the request the web app sends. A CLI only needs to
  map a word to a `ChronoAction` and report the outcome.
- The menu's quick check-in and the reminder's **Check in** button pick the project
  the user last chose from the submenu, then the Settings default, and treat an empty
  id as no project. That choice lived in two separate expressions of
  `StatusItemController`. The last pick is in the app's UserDefaults, which a binary
  run outside the bundle (`swift run`, a symlink, a copy) doesn't see: `--version`
  shows `+dev` there.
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
| Word missing or unknown: usage. Checked before `Config.load()`, which replaces an unreadable `config.json` with defaults | 2 |
| Run together with `--demo` (the demo never sends) | 2 |
| `in` from outside the app bundle: use the full path or an alias | 2 |
| Settings → Clock → **Show clock in/out actions** is off | 2 |
| Tenant or User ID empty, before any Keychain prompt | 2 |
| The clock's state doesn't allow the action: "Nothing sent: you're working; use --clock break or --clock out." A refused `in` adds the project it would use | 3 |
| Not logged in (names host and Chrome profile, or the manual cookie), Chrome blocked (names the Files & Folders permission), HTTP 404 (check the User ID), clock unreadable (check with `--probe`), any other error (says a retry is safe) | 1 |
| Sent, and a fresh read of the clock shows the expected state: "Checked in: project 123, telework." / "On a break." / "Working again." / "Checked out." | 0 |
| Sent, but the fresh read shows another state, or fails | 1 |

1. `ChronoAction.quickProjectId(lastProjectId:config:)` and
   `ChronoAction.lastProjectIdKey` in BizneoCore (`Models.swift:254`). The menu's
   label and quick check-in use them, and so does `--clock in`, so the two can't
   drift apart.
2. `ChronoAction.resultingStatus` (`Models.swift:245`), shared with `Demo.perform`.
3. `ClockCLI` (`ClockCLI.swift`): pure `action(for:)`, `refusal(word:demo:bundled:)`
   (arguments only), `refusal(config:)`, `failure(_:action:config:)` and `done(_:)`,
   plus `run`, which sends from a `Task`, calls `exit` there and parks the main
   thread in `dispatchMain()`.
4. After sending, `send` reads the clock the way every refresh does
   (`fetchChronoState`) instead of trusting Bizneo's reply to the action, so an
   action Bizneo didn't take can't report success.
5. `main.swift`: the `--clock` branch runs after `--version`, before `--probe`.
6. After every run that got as far as `send`, the CLI posts the distributed
   notification `com.asolfre.bizneocompanion.refresh` (`ClockCLI.refreshRequest`).
   A running app (`StatusItemController.start`, not in `--demo`) listens with
   `.deliverImmediately`, since macOS holds distributed notifications for inactive
   apps, and refreshes: the bar, Slack and the reminders follow within seconds. Any
   process can post it, so the app takes at most one per 5 seconds.

## Decisions

- [x] Scope: four words, no `--project` or `--office` flags, no Shortcuts,
  launchers or cron.
- [x] `in` uses the menu's project: last picked, then the default.
- [x] Outside the app bundle `in` refuses (exit 2) rather than silently using the
  Settings default. Reading the app's preferences by bundle id was the other option;
  it would repeat the id that `build_app.sh` writes, with nothing keeping the two in
  step.
- [x] Nothing sent gets its own exit code, 3, for every refused combination; the
  message names the state and the word that works.
- [x] **Show clock in/out actions** off: the CLI refuses too (exit 2). The setting
  makes the app read-only, and the CLI follows it.
- [x] Run directly, with the terminal's own Chrome permission, not through `open`.
- [x] Confirm with a fresh read, not the reply: one more request per action.
- [x] Tell the running app to refresh. First decided against, as more work than
  it turned out to be; changed after the live test, where the break showed in the
  menu only after **Refresh now**.
- [x] No confirmation on `out`: typing the command is the confirmation.
- [x] The self-test covers the Settings refusal with a made-up config, so no live
  check has to switch the user's setting off.

## Tests

`--selftest`, sections *quick check-in project* and *clock CLI*: the project choice
(last pick, default, `""` either side, none); each word's action and unknown words;
each action's resulting status; each refusal (usage, `--demo`, `in` outside the app,
setting off, empty Tenant or User ID); exit 3 with its message for `in` while working
(with the project), `resume` while checked out and `break` on a break; exit 1 for an
unreadable clock and every other error; the login (Chrome and manual cookie), 404,
Chrome-access and retry messages; the success lines.

## Verification

- `swift build` and `swift test` (13 tests) pass; `--selftest` passes. Sixteen
  negative controls each fail the check they target: default before the last pick,
  empty id kept, `in` ignoring the last pick, break → working, the `--demo`,
  setting, empty User ID and outside-the-app refusals skipped, `out` refused outside
  the app, an unreadable clock as exit 3, the wrong word after a refusal, no project
  in a refused `in`, no retry hint, no 404 hint, the Chrome login hint despite a
  manual cookie, no project in the success line.
- Changed-line coverage 83 % (74 % without the self-test). Not covered offline:
  `send` and the refresh ping (both need live Bizneo), and the menu-bar app's
  listener and five rewired lines; the live checks below cover them.
- Offline: `--clock`, `--clock junk` and `--clock --demo working` print the usage,
  `--demo working --clock break` and `--clock break --demo` refuse; all exit 2 at
  once, with no Keychain prompt. Through a symlink `--version` shows `+dev` (no
  bundle); `--clock in` there was not run, since past the check it would read the
  real config.
- Review of the built branch: merges without conflict with the redirect-loop fix
  (which turns a redirect loop into "Not logged in").
- Live, 2026-12-18, the test build run from Terminal.app (Files & Folders →
  Terminal → Google Chrome allowed, Keychain **Allow** each run): while working,
  `--clock in` and `--clock resume` exit 3 with nothing sent. With no last pick, `in`
  named the Settings default; with "No project" written as the last pick, it named
  no project, so the binary in the bundle reads the app's preferences. `break` →
  "On a break." (0), `break` again → 3, `resume` → "Working again." (0); the menu's
  **Refresh now** showed the break.
- Refresh ping: a stand-in with the CLI's code (post from a `Task`, `exit` right
  after, main thread in `dispatchMain()`) reached a listener 3 times out of 3 and
  kept its exit code. Live, 2026-12-21, with the test build running as the menu-bar
  app: `--clock in` run from OpenChamber's terminal moved the menu's "Updated" time
  to that minute without **Refresh now**. That terminal first failed with the
  Chrome-blocked message and worked once it had its own **Files & Folders → Google
  Chrome** permission: the permission belongs to each terminal app.

## Known limits

- **Only a running app is told.** If it isn't running, a Slack status it set can
  stay up to twice the refresh interval. Two runs less than 5 seconds apart refresh
  it once.
- **Each run reads the cookie afresh**, so the Keychain asks every time unless the
  app has **Always Allow**.
- **A timeout after sending** reads as a failure (exit 1) even if Bizneo took the
  action. Running the same command again is safe: the state check refuses a repeat.
- **Two clock actions at the same moment** (CLI and menu, or two terminals) could
  both pass the state check, as the menu and the phone already can.
- **Any program running as the user** can start the app with
  `open -a BizneoCompanion --args --clock …`, which uses the app's own Chrome and
  Keychain access, so nothing asks. `--probe` already reads the timesheet that way.
  Any such program can also post the refresh ping; the app takes one per 5 seconds.
