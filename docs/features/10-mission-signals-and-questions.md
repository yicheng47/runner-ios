# 10 — Mission feed goal, answer notes, and question lifecycle

Tracking: [runner-ios#10](https://github.com/yicheng47/runner-ios/issues/10). Jason approved Option A and the full three-board design on 2026-12-23. Ready for development, written 2026-12-23.

## Why

Runner desktop shipped two additive Companion protocol v1 updates on `main`: signal tightening with goal and answer-note delivery ([runner#1789](https://github.com/yicheng47/runner/issues/1789), PR [#1791](https://github.com/yicheng47/runner/pull/1791)) and mission question dismissal, reopening, withdrawal, and replacement ([runner#1273](https://github.com/yicheng47/runner/issues/1273), PR [#1790](https://github.com/yicheng47/runner/pull/1790)). Against an updated `runnerd`, current Runner iOS drops mission goals because `mission_goal` signals are no longer emitted, drops `--note` text on answers, renders every `questionUpdate` feed entry as `"This entry needs a newer Runner."`, leaves dismissed, withdrawn, and replaced asks as dimmed amber cards with no outcome or follow-up action, and only surfaces one buried ask through a single-item bottom floating pill.

## Design and behavior

Use the approved frames and notes in `yeelinks_design/runner/ios/specs/10-mission-signals-and-questions.pen` at commit `5a3335c` (page `Mission feed · #10`). Read them through Pencil.

| Surface | Frame | Behavior |
| --- | --- | --- |
| A · Header Dismiss (Approved) | `aJWAC` (on `NRI9i`) | Keep the amber pending card and choices. Put a subtle `× Dismiss` pill at the top-right of the ask header alongside avatar, handle, `Needs your input` badge, and timestamp, keeping Dismiss separated from choice buttons and reachable above scrolling 5+ choice lists and free-text asks. |
| After dismiss · Dark | `U8QWVR` (on `JoFRU`) | Replace the amber card in place with a compact `Dismissed by you` history row showing asker, time, prompt, `"No reply sent to @<asker>."`, and a secondary `Reopen` pill. Clear the nav bar hand glyph once no pending asks remain. |
| Withdrawn & Replaced · Dark | `QM3lC` (on `JoFRU`) | Collapse asker-closed questions in place to `Withdrawn` (with reason) or `Replaced` (with reason and a `View new question` secondary pill jumping to the replacement ask, even after it resolves). |
| Runner Light · Free-text ask | `SbIdc` (on `JoFRU`) | Match iPhone Runner Light (`#E2E4E9` ground) contrast across Goal, compact history pills, `Reopen`, and amber free-text asks where `× Dismiss` sits in the header while the composer enters amber `Answer @<asker>` mode. |
| XL text & partial page · Dark | `wFfqz` (on `JoFRU`) | Keep standalone `you → @<asker>` answers (with note) on partial pages before the original `Ask` loads; render host-rejected `ask` / `respond` / question-lifecycle signals as muted non-actionable signal rows; wrap `@reviewer` XL headers cleanly onto a second line beneath handle + `× Dismiss`. |
| Multiple asks in feed · Dark | `QjgtK` (on `oXimc`) | Show an amber `[hand N]` count pill in the nav bar when 2+ questions are pending; each ask card dismisses or answers independently while the composer targets the oldest open free-text ask. |
| 2 buried questions · Sticky bar | `tsUXw` / `y0jEwK` (on `oXimc`) | Replace the bottom `MissionAskJumpPill` with a top sticky bar below the nav bar. For 2+ pending questions, use a 2-line bar (`[hand] [N pending]` + `< 1/N >` stepper + `↑/↓ Jump` on line 1; `@asker` + full-width prompt preview on line 2), cycling oldest first with zero feed overlap. |
| Off-page remote ask · Inline review | `jz7lr` (on `oXimc`) | When a pending ask from `Overview.asks` is older than the loaded feed page, show an `Earlier page` tag and `Review ▾` / `Hide ▴` toggle on the sticky bar expanding an inline review sheet (`↑ Load older`, `× Dismiss`, full prompt, choices) directly above `Load earlier messages`. |
| Single buried bar & Terminal view | `e8xOby` (on `oXimc`) | For 1 buried pending question, collapse the sticky bar to one line (`[hand] @asker preview… [↑/↓ Jump]`, arrow flipping by scroll direction and hiding once visible). While viewing a member’s terminal, show the amber `[hand N]` badge in the nav bar and on the `Feed` row of `Mission views` to jump back to Feed. |

### Companion protocol v1 (`Runner/Models/Companion/`)

- Add optional `goal: String?` to `Companion.FeedPage` (omitted when absent). Store trimmed non-blank `goal` on initial `before == nil` `loadFeed` / refresh without clobbering it during `olderFeed`.
- Add optional `note: String?` to `Companion.FeedContent.Answer` (omitted when absent).
- Add optional `replaces: String?`, `reason: String?`, and `outcome: QuestionOutcome?` to `Companion.FeedContent.Ask` (all omitted when absent/pending). Model `QuestionOutcome` with `answered(choice: String, note: String?)`, `dismissed`, `withdrawn(reason: String)`, `replaced(replacement: String, reason: String)`, plus an `.unknown(JSONValue)` forward-compatibility fallback.
- Add `Companion.FeedContent.questionUpdate(question: String, status: WireValue<QuestionUpdateStatus>, reason: String?, asker: String?, prompt: String?)` for wire `kind: "questionUpdate"` with `QuestionUpdateStatus` cases `dismissed`, `reopened`, `withdrawn` (and fallback safety so unrecognized future statuses never crash decode).
- Add `dismissQuestion` and `reopenQuestion` client request cases to `Companion.ClientMessage` (`{ type, id, mission, question }`), mapped through `requestName` and gated on `Welcome.features`.

### Feed projection, folding, and concurrency (`HostStore`, `MissionScreen`)

- **Mission Goal:** When `FeedPage.goal` is non-blank, project a dedicated Mission Goal row directly after `mission_start` (human pixel avatar, semibold `Goal` label in `Palette.secondary`, `mission_start` timestamp, and `MissionMarkdownView` body). Never emit an empty goal row when blank. Preserve legacy `mission_goal` signal rendering only when `FeedPage.goal == nil` so hosts running `<= v0.22.2` keep showing their goal; retire legacy `human_said` and `ask_lead` special cases in `Hosts.feedSignal` so historical entries fall back cleanly to generic signal rows.
- **Answer validation and note formatting:** Accept `FeedContent.Answer` as a valid answer only when `entry.from == "human"`; otherwise project it as a generic non-actionable signal row. Format combined answer display text as `"{choice} — {note}"` when trimmed `note` is non-blank, else `choice`, while matching any choice-selection state strictly against raw `choice`.
- **Rejected signals:** Keep host-rejected `FeedContent.Signal` entries (`ask`, `respond`, `dismiss_question`, `reopen_question`, `withdraw_question`) as plain muted non-actionable `SIGNAL` rows.
- **Chronological question-lifecycle folding:** Disable the `MissionFeedProjection` tail-append fast path whenever an incoming batch contains `ask`, `answer`, or `questionUpdate` entries. Walk loaded entries chronologically so each loaded `Ask` starts from its wire `outcome` (if any) and applies subsequent `Answer` (`from == "human"`), `QuestionUpdate` (`dismissed` / `reopened` / `withdrawn`), and replacing `Ask` (`replaces == question`) entries in order:
  - When an `Ask` is loaded and has an `Answered` outcome, fold the answer (and optional note) into that compact `Answered` history row and suppress the duplicate `you → @asker` `Answer` row. When the original `Ask` is not yet loaded on a partial page, continue rendering the standalone `you → @asker` answer row (formatted with `choice — note`).
  - When `QuestionUpdate` (`dismissed` or `withdrawn`) appears on a partial page before its original `Ask` is loaded, render a compact `Dismissed by you` (with `Reopen`) or `Withdrawn` row using the entry’s `asker` and `prompt` without duplicating once older pages load. Fold `reopened` `QuestionUpdate` entries silently.
  - Ensure `reopen` restores the original `Ask` card in place back to pending state, and ensure `MissionComposer.freeQuestion` targets only genuinely pending free-text asks.
- **Pending question queue & off-page asks:** Build the ordered pending-question list (oldest first) by combining loaded pending `Ask` entries with any off-page pending asks present in `overview.missions[].asks` that are not yet in the loaded feed slice. Do not block initial feed rendering with unbounded auto-paging for off-page asks when the sticky bar can present them immediately via the inline review sheet (`↑ Load older` pages explicitly on demand).
- **Per-question action serialization:** Track in-flight question mutations (`answering`, `dismissing`, `reopening`) per question ID so conflicting buttons (`Dismiss`, choices, `Reopen`) disable while a request is in flight. On conflict/race errors (for example answering a question that was dismissed on desktop), display the host error in `missionErrors[mission]` and refresh feed/overview state cleanly.

### Mission Feed UI (`MissionView`)

- **Pending Ask card (`aJWAC`):** Keep the amber tinted card, Markdown prompt, and choice buttons. Show the header `× Dismiss` pill only when connected, the mission is running (not stopped or archiving), and `Welcome.features` includes `"dismissQuestion"`. One tap dismisses immediately without a confirmation dialog. Use `FeedHeaderLayout` so long handles and XL Dynamic Type wrap the `Needs your input` badge + time beneath handle + `× Dismiss` without overlap.
- **Resolved History rows (`U8QWVR`, `QM3lC`, `SbIdc`, `wFfqz`):** Replace resolved amber cards in place with the message-row skeleton (28 pt pixel avatar, handle, status pill, timestamp, Markdown prompt, outcome block):
  - **Answered:** `Answered` pill (`message-square-reply` / SF Symbol equivalent) + green checkmark + `choice` (or `choice — note`).
  - **Dismissed:** `Dismissed by you` pill + `"No reply sent to @<asker>."` + secondary `Reopen` pill gated on `"reopenQuestion"` and a connected, running, non-archiving mission.
  - **Withdrawn:** `Withdrawn` pill + `"@<asker> · <reason>"`.
  - **Replaced:** `Replaced` pill + `"@<asker> · <reason>"` + secondary `View new question` pill that scrolls directly to the replacement ask row in the feed (or triggers an error-free jump even after the replacement is resolved).
- **Top sticky pending bar (`tsUXw`, `jz7lr`, `y0jEwK`, `e8xOby`):** Mount directly beneath the mission nav bar (above `MissionFeedTableView`, outside the scrolling table so zero feed content is obscured), replacing `MissionAskJumpPillOverlay`. Hide the bar when the mission is stopped/archiving or when every pending question is currently visible on screen (or when only 1 question is pending and visible). Support `< 1/N >` cycling oldest-first, direction-aware `↑ Jump` / `↓ Jump` for loaded off-screen asks, and `Earlier page` + `Review ▾` / `Hide ▴` inline review sheet (with `↑ Load older`, `× Dismiss`, prompt, and choices/free-text action) for off-page asks.
- **Nav bar & View switcher (`QjgtK`, `e8xOby`):** Show an amber `[hand N]` count pill when 2+ pending questions exist (single hand glyph for 1) in both the Feed header and terminal header, and surface the pending count pill on the `Feed` row of `Mission views` while viewing a member’s terminal.
- **Older-host compatibility (`<= v0.22.2`):** Hide `Dismiss` and `Reopen` when `Welcome.features` omits `"dismissQuestion"` / `"reopenQuestion"`; keep existing `answer` controls, `from: "router"` asker fallback via `overview.missions[].asks`, and legacy `mission_goal` signal rendering when `FeedPage.goal == nil`.

## Checks

- **Unit & Companion contract tests (`make test`):** Round-trip and decode tests for `FeedPage.goal`, `FeedContent.Answer.note`, `FeedContent.Ask.{replaces,reason,outcome}`, `QuestionOutcome` (including `.unknown`), `FeedContent.QuestionUpdate` (`dismissed`/`reopened`/`withdrawn`), `dismissQuestion`/`reopenQuestion` requests, and omitted-field compatibility with existing v1 goldens. Store and projection tests covering `FeedPage.goal` under `mission_start` (plus `<= v0.22.2` legacy fallback and `olderFeed` preservation), non-`"human"` `Answer` rejection, `choice — note` formatting vs. raw-choice matching, rejected signal isolation, chronological folding across initial load / live `feedAppended` / `olderFeed` (no duplicate answer bubble when Ask is loaded; standalone answer and partial-page Dismissed/Withdrawn rows before Ask loads; silent `reopened`), `Reopen` restoration, `Replaced` jump target lookup, multi-question sticky-bar cycling and visibility hiding, off-page `Overview.asks` review state, and capability gating on older hosts.
- **Live Simulator QA (`make sim` against dev `runnerd` over the real relay):**
  - Start a mission with a non-blank goal and confirm the Goal block renders directly under `Mission started` without a `mission_goal` signal.
  - Answer an ask via desktop/CLI with `--note` and verify in-place folding into a single compact `Answered` row with `choice — note` and no duplicate answer bubble.
  - Dismiss a pending ask from iOS via the header `× Dismiss` pill, verify immediate collapse to `Dismissed by you` + cleared nav hand glyph, then tap `Reopen` and answer it.
  - Trigger `runner ask --withdraw` and `runner ask --replaces` on the host and verify `Withdrawn`, `Replaced`, and `View new question` scrolling to the replacement ask.
  - Create 2+ pending asks (including a choice ask + free-text ask), scroll away to bury them, verify the 2-line top sticky jump bar (`< 1/2 >`, `↑/↓ Jump`), check the single-line bar with 1 buried ask, verify the nav bar `[hand 2]` badge and `Mission views` `Feed` row while viewing an agent terminal, and verify an off-page pending ask opens cleanly in the inline review sheet (`Earlier page` / `Review` / `↑ Load older` / `Dismiss`).
  - Check both Dark and Runner Light themes plus XL UI text size for wrapping and contrast.

## Out of scope

- Any `runnerd` or desktop changes (the Companion v1 contract is already finalized on `yicheng47/runner` `main`).
- Android UI work (tracked separately in `yicheng47/runner-android#27`).
- Active sidebar Roles grouping (tracked separately in [runner-ios#6](https://github.com/yicheng47/runner-ios/issues/6)).
- Consolidating `10-mission-signals-and-questions.pen` into `runner_ios.pen` (happens after the feature ships).
