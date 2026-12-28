# AGENTS.md

Bizneo Companion — a macOS menu-bar app (Swift / AppKit) that reads your Bizneo HR
time balance and drives clock in/out by parsing Bizneo's **undocumented internal
HTML endpoints**, authenticated by reusing the Chrome session cookie.

## Build & verify

- **Local toolchain is Xcode 27.1** (`xcode-select -p` →
  `/Applications/Xcode.app/Contents/Developer`), so the full set runs locally:
  ```
  swift build                      # debug build
  swift test                       # XCTest ParserTests
  swift run BizneoCompanion --selftest Tests/BizneoCompanionTests/Fixtures
  ./build_app.sh
  ```
  The self-test covers parsers, calculator, chrono state, year aggregation, day-off
  logic, config defaults, Chrome profile listing — offline, no Keychain/network.
- **Check menu changes with `--demo`, not real clock actions:**
  `swift run BizneoCompanion --demo <state>` from the repo root draws the menu from
  the fixtures, in any clock state, with clock actions faked in memory. After a UI
  change, regenerate the README images with `swift docs/screenshots.swift` (it
  briefly switches the system appearance; see `docs/README.md`). Drive the demo
  through Accessibility (click, `AXSelected`, `AXCancel` on its own process), never
  System Events keystrokes: those go to whichever app is in front.
- **`--clock` sends real clock actions** to the user's timesheet. Agents run only
  `--clock junk` and `--demo … --clock …`: both exit 2 before reading the config,
  the Keychain or the network. Every other `--clock` run is the user's, from a built
  `.app` in Terminal. Outside a bundle (`swift run`, a symlink or a copy; `--version`
  shows `+dev`) UserDefaults is another domain without the menu's last project, so
  `--clock in` refuses to run there. Even when the user asks an agent to clock
  ("start a break"), hand them the menu action or the Terminal command: an agent's
  run shows the Keychain prompt where the user may not see it, and on 2026-12-22 it
  waited 3+ minutes, then failed "Keychain access … was denied", nothing sent.
- **Don't build with the Command Line Tools alone.** Since CLT 27.0 the macOS 27
  SDK's SwiftUI needs the `SwiftUIMacros` compiler plugin, which only Xcode ships:
  every `@State` fails with "plugin for module 'SwiftUIMacros' not found", and
  `swift test` can't find XCTest. If the active developer directory flips back to
  the CLT, either `sudo xcode-select -s /Applications/Xcode.app/Contents/Developer`
  or prefix commands with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`.
- CI is `.github/workflows/ci.yml` on the **preview** `xcode-27` image with Xcode
  pinned to 27.1 (the local version) through `DEVELOPER_DIR`: build (debug) →
  `swift test` → `--selftest` → universal `./build_app.sh` → `lipo` + `codesign`
  checks. CI runs only on PRs and `main`, not on branch pushes. If that image queues
  repeatedly or breaks, fall back in **both** `ci.yml` and `release.yml` at once:
  `runs-on: macos-26`, `DEVELOPER_DIR` → that image's `Xcode_26.x.app`, and the
  version check pattern to match (`'^Xcode 26\.x'`). When the image gets no machine,
  the check shows as failed after 15 minutes, but the job was cancelled before any
  step ran: `gh run view --log-failed` prints nothing, and only the job's annotation
  says why ("The job was not acquired by Runner of type hosted even after multiple
  attempts"; `gh api repos/{owner}/{repo}/check-runs/<job id>/annotations`). One
  `gh run rerun <run id>` (a `gh` write, so as `asolfre`) passed (2026-12-25); fall
  back only if it happens again.
- Package the app: `./build_app.sh` → release build + assembles & ad-hoc-signs
  `BizneoCompanion.app` at repo root (`LSUIElement` agent, no Dock icon).
  `UNIVERSAL=1 ./build_app.sh` builds arm64 + x86_64 (CI and releases do). Nothing
  runs the x86_64 slice: CI only checks it's there.
- Repo lives under Google Drive: keep build output off the synced folder with
  `--scratch-path /tmp/bc` on `swift build`/`test`/`run`. SwiftPM ignores
  `BUILD_PATH`; only `build_app.sh` reads it (`BUILD_PATH=/tmp/bc ./build_app.sh`).
  `swift test` needs the flag anyway: inside the Drive folder it fails code-signing
  the test bundle.
- Drive leaves conflict copies named `<name> 2.<ext>`, sometimes empty, when a script
  rewrites files it's syncing (an empty `docs/demo 2.gif` after a re-shoot). Check
  `git status` after regenerating images; delete them, never commit them. A
  `git clone` of this checkout once hung for 30+ minutes; a retry worked.
- Drive has also left stale `*.lock` files under `.git` (seen 2026-12-16, weeks old).
  A leftover `refs/heads/main.lock` made `main` fall back to an old packed ref, so
  `git status` listed every later change as staged and the branch as behind; others
  broke `git pull`'s clean-up (`reflog-expire`) and would block commits. Before
  deleting one, make sure no git process is running and compare it with its ref
  (`cat` both): if they differ, `git update-ref` the ref to the lock's commit. Check
  `git diff --summary` for lost executable bits too (`build_app.sh` lost its own).
- **Testing a build on recent macOS (seen on 27):** reading Chrome's data needs a
  Files & Folders permission, and macOS ties it to one build (the app is ad-hoc
  signed). A test build won't inherit the installed app's grant, and toggling it on
  in System Settings didn't stick for one. Quit every copy, run
  `tccutil reset All com.asolfre.bizneocompanion`, open the build to test and click
  **Allow**; after testing, do the same for `/Applications/BizneoCompanion.app`. If
  the restored copy shows no prompt, allow it in System Settings → Privacy &
  Security: that held for the installed app (2026-12-02). Quit the `/Applications`
  copy while testing anyway: both copies would refresh, remind and sync Slack.
- **`--probe` on macOS 27:** `swift run … --probe` from a shell failed with "macOS
  is blocking access to Chrome's data". Launching the bundle through `open` uses
  the app's own grant and still captures the report:
  `open -n -W --stdout /tmp/probe.out --stderr /tmp/probe.err BizneoCompanion.app --args --probe --dump`.
  `--probe` exits before macOS can show its Allow prompt, so after a `tccutil reset`
  open the build normally once (click **Allow**, quit) before probing. A direct run
  from Terminal.app works once **Files & Folders → Terminal → Google Chrome** is
  allowed (macOS asked on the first read, 2026-12-16); `open` loses the exit code.
- macOS-only: links AppKit, Security, SQLite3, CommonCrypto. Won't build on Linux.

## Git & GitHub for this repo

- The remote is the SSH alias `git@github-asolfre:asolfre/bizneo-companion.git`
  (defined in `~/.ssh/config`, forcing the personal key via `IdentitiesOnly yes` +
  `IdentityFile ~/.ssh/github_asolfre`). **Don't switch it back to HTTPS:** this
  machine's git credential helper is macOS `osxkeychain` (inherited from the Command
  Line Tools system gitconfig, not from `~/.gitconfig`) and it resolves to a
  different GitHub account, so HTTPS pushes fail with
  `403 … denied to <other-user>`.
- `git` is covered by that alias, but **`gh` is not** — it always uses its globally
  active account. Before any `gh` write (`pr create`, `pr merge`, `workflow run`):
  ```
  gh auth switch --user asolfre       # ... make the change ...
  gh auth switch --user <other-user>  # switch back
  ```
  Read-only `gh` calls against this public repo work under either account.
- Commit identity comes from the **repo-local** `user.email`
  (`git config --local user.email` → the `asolfre` noreply address); the global
  `user.email` belongs to the other account. Don't rely on the global config.
- The `asolfre` token's scopes are `gist, read:org, repo` — **no `workflow`**. SSH
  pushes are unaffected, but editing `.github/workflows/*` through the `gh` API needs
  `gh auth refresh -h github.com -u asolfre -s workflow` first.
- **Push, open or merge PRs, and push tags only when the user asks.** "Commit" means
  a local commit; an OK to push once doesn't carry over to the next change.
- **Squash merges re-date the commit:** the commit on `main` gets the merge time. A
  date set on the branch commit (set both `GIT_AUTHOR_DATE` and
  `GIT_COMMITTER_DATE`) only shows in the PR's commit list.

## Releasing

`.github/workflows/release.yml` publishes a release for every pushed `v*` tag:
`BizneoCompanion-<version>-macos-universal.dmg` and `.zip`, each with a `.sha256`.
It fails unless the tag is `v` + `AppInfo.version` and the app is a release build
(empty `BCBuild`). It doesn't re-run the tests.

1. Bump `AppInfo.version` in a PR; merge it and wait for CI on `main` to pass.
2. Write the release notes (Markdown) to a file **outside the repo**, then tag that
   commit: `git tag -a vX.Y.Z --cleanup=verbatim -F <notes-file>`.
   `--cleanup=verbatim` matters: git's default cleanup deletes every line starting
   with `#`, so `## Changes` headings would vanish.
3. `git push origin vX.Y.Z` (SSH alias; the workflow publishes with its own token,
   no `gh auth switch`). A lightweight tag works too, but then the release notes are
   the commit message.

Tag the merged commit by its SHA (`git tag -a vX.Y.Z … <sha>`), not `main`'s tip:
another PR can land between the merge and the tag (#30 did, 2026-12-21). A patch
release while a feature PR also bumps the version leaves that PR conflicting on
`AppInfo.version` (0.6.1 vs #31's 0.7.0): merge `main` into it, keep the higher
version, and let its release notes cover everything merged after the patch tag.

Before changing packaging, test it without publishing: run `release.yml`'s steps in
a fresh clone with a local tag (`GITHUB_REF_NAME`, `RUNNER_TEMP` and `GITHUB_ENV` set
by hand), then mark the zip and DMG as downloaded
(`xattr -w com.apple.quarantine "0083;$(printf %x $(date +%s));Safari;" <file>`) and
install from each. On macOS 27 a quarantined, unsigned DMG still opens; the app
copied out of it stays quarantined. Details: `docs/plans/done/release-downloads.md`
→ Verify. Check the installed app's icon from a copy outside `/var/folders`: Finder
and `NSWorkspace.icon(forFile:)` show a generic document icon for apps in temp
folders, even after `lsregister`.

## Layout

- `Package.swift` at root (SwiftPM, **no external deps**).
- `AppIcon.svg` at root — the app icon's source, hand-written. `build_app.sh` renders
  it with `sips` (macOS's SVG renderer ignores filters) and packs `AppIcon.icns` with
  `iconutil`. Don't draw SF Symbols into it: Apple's licence forbids them in app icons.
- `Sources/BizneoCore/` — logic: `TimesheetParser` (HTML parsing), `Calculator`
  (today/week/month/year math), `Models`, `Config`, `BizneoClient`, `ChromeCookies`
  (cookie decrypt), `TimeFmt`.
- `Sources/BizneoCompanion/` — executable: `main`, `StatusItemController` (menu-bar
  UI), `Probe` (`--probe`/`--dump`), `SelfTest` (`--selftest`), `Demo` (`--demo`),
  `ClockCLI` (`--clock`).
- `docs/plans/` — feature design docs, tracked. `pending/` = designed but not
  implemented, `done/` = shipped (kept as an archive, **never deleted**). When a plan
  ships, `git mv docs/plans/pending/<x>.md docs/plans/done/` in the same PR that
  implements it and update the tables in `docs/plans/README.md`. A plan **abandoned
  or superseded before shipping** is folded into its successor as a `## Rejected
  design` section (see `done/leave-by-scope.md`) — never dropped silently.

## Gotchas when editing

- **Self-test/XCTest assertions hardcode exact fixture numbers** (e.g. month `-861`,
  reconcile `+134`, day-off correction `+360`). Changing `Calculator` or parsers
  means updating the magic numbers in `Sources/BizneoCompanion/SelfTest.swift`
  **and** `Tests/BizneoCompanionTests/ParserTests.swift`.
- **Adding a `Config` field requires a matching `decodeIfPresent` line in the custom
  `init(from:)`** (`Config.swift`) — the synthesized decoder is overridden, so a
  missing line silently drops the field and breaks old `config.json`.
- **Parsing: convert `NSRange`→`String.Index` with `Range(nsRange, in: html)`, never
  `index(_:offsetBy:)`.** Bizneo HTML has multibyte chars; offset math crashes
  ("String index out of bounds"). Guard regex capture-group ranges too.
- Parsers anchor on Bizneo CSS classes/labels (`schedule-issues`,
  `is-negative-balance`, `data-bulk-element`, `Until today`, and the configurable
  day-off schedule name). When Bizneo's markup changes, re-capture HARs and update
  `TimesheetParser`.
- **Plans are tracked docs, not scratch files.** New feature plans go straight to
  `docs/plans/pending/`, never the repo root.
- **No tooltip on the status item** (`statusItem.button.toolTip`). On macOS 27.2 it
  can stick on screen after the pointer leaves and jumps to the pointer each time it's
  set again, and the bar re-renders every second while clocked in (Apple Developer
  Forums thread 856187; removed in #32). `--demo` doesn't reproduce it. Menu-row
  tooltips stay: the reports are about status items only.

## Data / privacy

- Fixtures `Tests/BizneoCompanionTests/Fixtures/*.html` are **anonymized** (real
  ids/names/projects scrubbed to placeholders like `Project A..H`). Originals are
  the raw HARs in `captures/` (gitignored). **Never re-introduce real PII** into
  tracked files.
- `Config` defaults are intentionally empty (`tenant`/`userId` = `""`); real values
  live only in `~/Library/Application Support/BizneoCompanion/config.json` (outside
  the repo). Don't hardcode a real tenant/userId.
- `--probe` hits the live Bizneo session (needs Chrome cookie + Keychain prompt +
  network); `--selftest` does not.
- Plans in `docs/plans/` are public like the fixtures: no real tenant/`userId`, no
  absolute local paths, no real project or people names.
