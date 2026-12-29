# Runner iOS Agent Guide

This file is the repo-wide guide for any coding assistant working on Runner for iPhone. `CLAUDE.md` is a symlink to it; keep shared conventions here, never only in a tool-specific file.

## Product Context

Runner for iPhone (`yicheng47/runner-ios`, `AGPL-3.0-only`) is the native Swift and SwiftUI iPhone companion to [Runner](https://github.com/yicheng47/runner), the desktop app where terminal agents work together. Users monitor chats, missions, and shells, answer crew asks, start sessions, and take control of live terminals over encrypted LAN, Tailscale, or Runner Relay channels.

Vocabulary follows the desktop. A **host** is a computer running `runnerd`. **Role**, **crew**, **mission**, **session**, **tab**, **pane**, and **event** mean what they mean in Runner's [AGENTS.md](https://github.com/yicheng47/runner/blob/main/AGENTS.md).

## Public Client, Closed Hosted Service

Both this repository (`yicheng47/runner-ios`, `AGPL-3.0-only`) and Runner desktop (`yicheng47/runner`, MIT, including `runnerd` and `runner-core`) are public open-source repositories. The optional hosted relay service is closed source. Keep hosted service internals, pricing, personal handles, live codes, credentials, and absolute home-directory paths out of public code, tests, PR descriptions, and issues: describe only what the client sends and receives over the wire.

Keep end-to-end encryption in `runnerd` and this app so no relay can read session content or test PIN guesses offline. Shared companion protocol fixtures live under `RunnerTests/Fixtures/companion` and are refreshed from a local desktop `runner` checkout via `scripts/copy-companion-fixtures.py`.

## Stack

- Native iOS in Swift 6 and SwiftUI targeting iPhone (`iOS 18.0+`, bundle ID `com.wycstudios.runner.ios`), built with Xcode 26+ and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`project.yml`).
- Terminal rendering via [libghostty-spm](https://github.com/Lakr233/libghostty-spm) and CPace/Noise cryptography via `CryptoKit` + `swift-sodium`.
- Keep local code signing overrides in the gitignored `Signing.local.xcconfig`; never commit team IDs or personal signing files.

## Project Map

- `Runner/Models/`: Swift wire types for companion protocol v1, pairing links, route policies, and `LocalComputerDirectory`.
- `Runner/Services/`: `KeychainStore`, encrypted `SecureChannel` (CPace + Noise), `HostClient` route racing/upgrading, account enrollment, and terminal bridge.
- `Runner/Stores/`: `AccountStore`, `Hosts`, and `HostStore` state machines.
- `Runner/Views/`: SwiftUI screens, onboarding/pairing, Sessions sidebar, Mission Feed, Computers/routes, and live terminal views.
- `RunnerTests/`: Swift Testing and XCTest suites using mock connections and shared companion protocol fixtures.
- `project.yml`, `Makefile`, `scripts/`: XcodeGen definition, build/test/simulator targets, fixture importer, and TestFlight release script.
- `.agents/skills/`: repo skills (symlinked at `.claude/skills`), including the [release skill](.agents/skills/release/SKILL.md) for TestFlight uploads and release notes.

## Development Commands

- `make project`: regenerate `Runner.xcodeproj` and `Info.plist` from `project.yml`.
- `make build`: Simulator Debug compile check (`./build` local DerivedData).
- `make release`: Simulator Release compile check.
- `make test`: run `RunnerTests` on an iOS Simulator (override device with `SIM="iPhone 17 Pro"`).
- `make sim`: build Debug, install on the iOS Simulator, and launch (`SIM="iPhone 17 Pro"`).
- `make device`: build, install, and launch on a physical iPhone (maintainer only; never run by crews).
- `make archive` / `make upload`: Release archive and App Store Connect / TestFlight upload (maintainer only; never run by crews without explicit authorization). Release uploads and TestFlight/WeChat release notes follow the [release skill](.agents/skills/release/SKILL.md) (keep WeChat user group notes concise — state what updated, not how it behaves — and save drafts under `~/repos/yicheng47/social/runner/releases/ios-<version>-<build>/`).
- `make clean`: remove local `./build` DerivedData.

## Test Scope & Live Simulator QA

List changed behaviors and the checks that cover them, including direct regressions. Run `make build` and `make test` after Swift or project changes. Require live iOS Simulator QA (`make sim`) for any UI change or behavior a user can exercise in the running app. Only the maintainer runs `make device` on a physical iPhone or uploads builds to TestFlight.

- **Shared dev Runner under `script/qa-lock`:** Desktop and mobile QA share the development app and screen. Before launching or touching the dev Runner, iOS QA asks the mission operator to acquire `script/qa-lock` from the local desktop checkout and provide the disposable `Runner Smoke Dev.app` wrapper (`com.wycstudios.runner.smoke-dev`). Leave installed Runner and pre-existing dev sessions untouched.
- **Hosted Hub sign-in & disposable dev PIN:** Live Hub checks run against the real hosted Hub (never a local fake stub) using desktop Chrome's designated test account (never a personal account), with QA approving disposable emulator/simulator codes directly in Chrome. When a check needs a 6-digit Relay PIN on the shared dev Runner, QA has standing authorization to set a disposable 6-digit test PIN directly on the dev host via **Settings → Remote → Change PIN** (or `runner-dev remote pin`) without asking the maintainer to enter or hand off a PIN; keep the disposable PIN out of the mission feed, repository, and screenshots, never touch the installed Runner's PIN, and do not block on restoring the prior dev PIN.
- **Teardown & evidence:** Close QA-created terminals, forget QA test hosts on the simulator, revoke only QA simulator trust entries on dev Runner back to baseline, sign out of disposable Hub enrollments (verifying Hub counts return to baseline), close QA Chrome tabs, shut down the QA simulator, and notify the operator to quit/unregister `Runner Smoke Dev.app` and release `script/qa-lock`. Keep redacted QA notes and screenshots under `/tmp/` and summarize results in the PR description (preserve failures and disclose skipped or pre-existing unrelated failures honestly).

## Engineering Conventions

- Follow existing local patterns before adding abstractions; keep changes scoped to the request.
- Do not revert user changes. Inspect dirty working trees first and preserve unrelated edits.
- Keep comments rare; explain non-obvious intent, not mechanics.
- Markdown prose is one paragraph per line, with no hard wraps.

## Branches And Worktrees

The root checkout stays on `main`. Every branch of work gets its own linked worktree under `.worktrees/`, named after the branch with slashes flattened:

```sh
git worktree add .worktrees/<flattened-branch> -b <branch> origin/main
```

Each worktree uses its own local `./build` DerivedData directory via `Makefile`. Post-mission cleanup of a merged mission branch is authorized as part of merging it once clean and merged into `origin/main`; removing any other worktree or unmerged branch needs approval each time.

## Commit And PR Conventions

- An authorized crew mission ends in an open pull request by default: the crew works on its own branch in its own worktree, commits, pushes, opens a non-draft PR against `main` after clean review and QA, and drives any configured CI green, then stops for the maintainer to review and merge. Outside a crew mission, commit, push, open a PR, or merge only when explicitly authorized; while a fix is being tested live on a physical device, wait for confirmation before committing.
- Destructive commands (`git reset --hard`, `git checkout .`, `git clean -f`, force pushes, deleting data outside temp paths) need confirmation each time.
- Focused commits with an imperative subject. Common scopes: `ui`, `terminal`, `pairing`, `protocol`, `channel`, `route`, `store`, `build`, `docs`.
- Link the issue in the PR with `Fixes #<n>` for completed work or `Refs #<n>` for partial work. Include automated test results, review status, live Simulator QA results, and any honest scope disclosures in the PR body.
- When a branch needs updating, rebase onto `origin/main` and push with `--force-with-lease` only when authorized. Authorized mission PRs land as merge commits (`gh pr merge --merge`), never squashed or rebased.

## Crew Missions

Confirm the crew before starting a mission (use a trio when live Simulator QA applies, or a duo for test-only/mechanical changes). Before launch, create the branch worktree from `origin/main` and keep the mission goal under 8 KB.

```sh
runner mission start --crew <crew> --cwd <absolute-worktree> --goal-file <brief>
```

A crew mission ends in an open pull request by default. The crew works on its own branch in its own worktree, commits, pushes, opens a non-draft PR against `main` after clean review and live Simulator QA, and drives any configured CI green; then it stops. The maintainer reviews the PR and merges it, or explicitly asks to merge after review and checks are clean. Crews do not tag, run `make device`, or run `make upload` without explicit authorization. A brief's authorization states only what is specific to its mission: the approved crew and any exception to these defaults.

Keep the whole crew in that worktree. Use Runner messages for handoffs. A linked chat receives mission reports directly; do not start an extra feed watcher.

1. The coder owns implementation and automated checks (`make build` and `make test`), then hands the frozen candidate (base revision, patch SHA-256, file manifest) to the reviewer.
2. The reviewer inspects that candidate, reports concrete findings, and names required live Simulator checks or explains why none apply. Only the coder makes fixes.
3. After clean review, QA verifies the exact reviewed candidate on the iOS Simulator against the operator-provisioned dev Runner, completes teardown, and posts pass/fail/skipped results with redacted evidence under `/tmp/`.
4. Return failures to the coder, repeat affected review and checks, and report unresolved gaps. After clean review and QA, commit the changes cleanly on the branch, push, open a non-draft PR linking the issue, and stop for the maintainer to review and merge.
