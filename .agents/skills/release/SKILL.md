---
name: release
description: Upload a Runner iOS TestFlight build when explicitly authorized and draft Chinese WeChat/linux.do and English TestFlight What to Test release notes in the social repo. Uploading and publishing remain the maintainer's actions.
---

# Release

A Runner iOS TestFlight release is a Release archive built from clean, pushed `main` via `make upload` (`scripts/upload.sh`), uploaded to App Store Connect, and tagged `ios/<version>-<build>` (where `<version>` comes from `MARKETING_VERSION` in `project.yml` and `<build>` increments from the latest `ios/<version>-*` tag).

Only the maintainer runs `make archive`, `make upload`, or `make device`. An explicit `upload` request authorizes running `make upload` after preflight checks pass and drafting the release notes. An explicit `post` request authorizes writing and committing the release draft in `~/repos/yicheng47/social`. Nothing in this skill deletes or moves a tag, answers App Store Connect forms, or posts to any forum or social platform. Record only observed results.

## Usage

`/release [upload | post <version>-<build>]` — `post` drafts release notes for an existing `ios/<version>-<build>` tag; `upload` requires explicit maintainer authorization.

## `upload`

1. **Preflight — stop on any failure and report it.**
   - `git fetch --tags origin main`; require branch `main`, a clean tree, and `git rev-parse HEAD` equal to `git rev-parse origin/main`.
   - Confirm `HEAD` does not already carry an `ios/<version>-*` tag.
   - Confirm `make test` and `make release` pass on the candidate commit.
2. **Upload.** Run `make upload` (`scripts/upload.sh`). Confirm the archive exports cleanly, uploads to App Store Connect, and pushes `ios/<version>-<build>`.
3. **Notes.** Follow `post <version>-<build>` below to draft the Chinese WeChat/linux.do announcement and English TestFlight What to Test copy in `~/repos/yicheng47/social`.
4. **Report.** State the uploaded `<version> (<build>)` tag and commit SHA, remind the maintainer to confirm TestFlight processing and tester availability in App Store Connect, and link the saved draft.

## `post <version>-<build>`

Source user-facing changes from `git log ios/<previous>..ios/<version>-<build> --no-merges --format='- %s (%h)'` and the merged PRs in that range. Skip internal refactors, tests, and docs-only maintenance unless they change what users see. Read `~/repos/yicheng47/social/AGENTS.md`, `runner/releases/README.md`, and `linux-do/learnings/post-structure.md` first. Check for an existing draft at `~/repos/yicheng47/social/runner/releases/ios-<version>-<build>/wechat-testflight.md` and preserve any maintainer edits.

### WeChat / linux.do (Chinese)

Follow the shared rules in `~/repos/yicheng47/social/runner/releases/README.md#wechat-user-group-release-note-rules`. Use plain text inside a `text` fence with no `#` headings, no `**bold**`, and no Markdown links:

- **State what updated, not how it behaves.** Keep each bullet to one short phrase (roughly 10–30 Chinese characters, scannable at a glance on a phone). Do not write `标题：一大段行为说明……`, UI walkthroughs, button positions, defaults, edge cases, fallback compatibility behavior, or internal mechanics; leave behavior and verification details in the English TestFlight What to Test section below.
- **Merge minor items and omit QA matrices.** Group related fixes into one concise line, omit empty sections, and do not append simulator/device test-scope paragraphs to the WeChat message. Only add a brief note in the opening if a feature depends on a specific desktop Runner version.
- **Keep product terms as the app shows them**, and place the bare TestFlight join link on its own line (`https://testflight.apple.com/join/CRdfZzmS`).

Before / after:

- Too long: `1. 支持向远程终端和任务动态发送照片：终端默认以「实时」模式打开，左侧 + 按钮可打开单次「草稿」输入，或在支持的桌面端上从相机、相册或剪贴板选取照片；确认后按顺序粘贴带引号的路径（不会自动发送回车，仅草稿发送会附带回车）……老版本桌面端保留文字发送与数量提示兼容`
- Target: `1. 远程终端与任务动态支持发送照片`

Example:

```text
【Runner iOS 0.1.0 (15) 发布】
TestFlight 公测版已上传，在 TestFlight 中更新即可，已配对的电脑和设置都会保留。

✨ 新功能
1. 远程终端与任务动态支持发送照片
2. 「获取控制权」改为顶部紧凑状态栏

🛠 改进与修复
1. 优化远程终端滑动滚动与惯性停止手感
2. 修复大字号下照片确认栏按钮挤压换行的问题

TestFlight 公测链接：
https://testflight.apple.com/join/CRdfZzmS

有问题欢迎在群里反馈 🙏
```

### TestFlight What to Test (English)

Write plain-text English paragraphs grouped by feature or fix inside a `text` fence so TestFlight testers know concretely what to try and verify in the build (UI flows, edge cases, and regression checks belong here rather than in the WeChat user group note). Keep product labels identical to the English app strings and omit internal implementation details.

### Save and hand off

- Save both sections together in `~/repos/yicheng47/social/runner/releases/ios-<version>-<build>/wechat-testflight.md` with YAML front matter (`date`, `status: draft`, `venues: [Runner 微信用户群, Runner linux.do thread, TestFlight What to Test]`, `language: [zh-CN, en-US]`, `authorship: agent draft`, `source`, and `send_note` noting that WeChat takes the Chinese plain text directly while linux.do thread replies render any AI-organized changelog as a screenshot per `linux-do/learnings/post-structure.md`), and add a top row under `## iOS releases` in `~/repos/yicheng47/social/runner/releases/README.md`.
- Inspect `git -C ~/repos/yicheng47/social status -sb` before staging. Preserve any pre-existing unrelated edits in `social`; commit and push only the new `ios-<version>-<build>` draft and its row in `runner/releases/README.md` directly on `main` under the social repo's standing git authorization.
- Present the copyable Chinese WeChat/linux.do and English TestFlight blocks with clickable links to the saved draft. Never post to any external platform automatically.
