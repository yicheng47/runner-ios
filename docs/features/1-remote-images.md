# 1 — Send pictures to remote terminals and Mission Feed

Tracking [runner-ios#1](https://github.com/yicheng47/runner-ios/issues/1) · Designs 1A and 2F approved · Ready for implementation · 2026-12-29

## Why

Someone testing a change on iPhone should be able to show the agent what they see without moving a screenshot to the computer first. In a terminal, they can check the pasted paths and decide when to press Return. In Mission Feed, they can send photos in one post with an optional caption and recipient, then open images the crew sends back.

## Design and behavior

The approved Pencil file is `runner/ios/specs/1-remote-images.pen` in `yeelinks_design`. Use these six boards for the layout and the interactions below for acceptance.

| Board | Frames |
| --- | --- |
| Terminal 1A · `tX2uW` | Live `mIwpi`, add menu `CSQxG`, Draft `Itlca`, after Send `HTnXi` |
| Mission Feed 2F · `Orprw` | Empty `e83ws`, typing `SPDzA`, directed post `DMG0K`, photos only at 375 pt `ZiuAC` |
| Adding photos · `x3cr1` | Terminal menu `z2hV6`, Terminal settings `BhgYS`, Feed menu `KoAI2`, member picker `NwCKg` |
| Terminal paste · `OYVKP` | Review `ZldKN`, uploading `rr5Iw`, paths pasted `vIRpi`, starting in Draft `dPHK9` |
| Mission Feed · `RD3Zl` | Directed draft `iJB83`, posting `oW87u`, delivered `qI23d`, viewer `q49NA` |
| Recovery · `MHfME` | Narrow light layout `e3jfvG`, retry `wWOym`, resize `wCflQ`, older host `HqfmW` |

### Terminal 1A — Live on entry

Every terminal opens in **Live**, including after an upgrade from a saved Draft preference. Remove **Typing** from Settings → Terminal and stop consulting the old value. **Keyboard on open** stays independent, off by default. It affects keyboard visibility on entry only. Opening the keyboard in Live sends keys directly to the session.

Replace the pencil with **+** at the leading edge of the accessory row. Keep all six configured keys in order, the additional keys and the keyboard control. Offer **Write a draft**, **Photo Library** and **Camera**. Without photo support, **+** opens Draft directly and the editor hides its photo button. Preserve the existing read-only and Take control states.

**Write a draft** opens the editor and keyboard for one message. In the editor, **+** offers photo sources. Ordinary text paste goes to the draft cursor in Draft and the terminal in Live. **Live** hides the editor and retains the session’s unsent text through pane changes and reconnects. Opening Draft again restores it. Editor **Cancel** discards the text. **Send** submits the text as one paste followed by one Return, clears the draft and closes the keyboard in Live, even with Keyboard on open enabled. Keep the text if input is blocked.

Use the existing terminal `answering` condition for every agent `needsYou` reason, including an unknown reason. Keep the answer keys available. During this state **+** opens Draft directly for editing only. Disable Draft Send, the editor’s photo button and all image paste paths until the prompt clears.

### Pasting photos into a terminal

1. Offer photos only for a running, attached chat, shell or mission member terminal that this phone controls, including the active pane of a split. Keep the terminal attached while presenting Photos or Camera. Check control, session identity and the answering state on picker return and before delivery. Never take control as a side effect of choosing a photo.
2. Library, Camera, the accessory Paste key and system image paste open **Review photos**. Save the draft text and selection before replacing the editor. Show the computer and session, count, prepared sizes and ordered thumbnails. Tap to preview, remove one with **×**, or add more with **+**. Review **Cancel** discards the selection and restores the previous input state without touching the prompt or draft.
3. **Paste photos** starts the upload. Keep the current keyboard and terminal output visible. Pause all terminal input, including hardware Return, shortcuts, pointer events and Draft Send. Neither buffer input for later nor allow the local keyboard document to advance. Show item and byte progress with **Cancel**. Cancelling restores review with the selection intact. Show photo errors in review so they cannot block ordinary terminal input after dismissal.
4. After the host accepts the batch, show a fading confirmation such as “Pasted 2 paths”. The host inserts paths in order, quoting them as needed. **Photo paste never sends Return.** In Live the user can keep typing or press Return. From Draft, restore the exact editor text and cursor. The paths are already at the remote prompt. A later **Send** pastes only the draft text and presses Return once. Never insert the paths again or submit the draft as part of photo paste.

### Mission Feed 2F — One composer

Keep a single pill with **+** on the left, “Message the crew or @someone” in the field and **Send** inside the right edge when there is content. Align both 38 pt circles on the same centerline with equal edge insets and separate 44 pt tap targets. Keep them aligned with the bottom input row as the pill grows upward. Use a horizontal row of removable photo previews above that row. At 375 pt the photos scroll and the text field retains room to type.

**+** opens **Photo Library**, **Camera** and **Address a member**, including after the person has typed a caption. When Feed upload is unsupported, **+** goes straight to the member picker. Pasting an image adds it to the same tray. Tapping a thumbnail opens a local preview. Removing a photo keeps the text and recipient. Return inserts a newline.

- The default audience is the whole crew (`to: []`). There is no permanent Crew button.
- A leading `@` opens the roster and filters handles. Evaluate the trimmed caption after every edit, paste or chip removal. With no recipient and a caption starting with `@`, block Send before any upload, even after whitespace or dismissing suggestions. The host interprets leading mentions as recipients when `to` is empty. Require selection or deletion of the leading token. An `@` later in a sentence is ordinary text.
- Selecting a member replaces the leading address token, including its optional comma or colon, with one removable chip. **Address a member** also works after writing a caption. Preserve the remaining message and photos. Send the handle without `@` as the sole entry in `to`. With a chip, further mentions are literal. Removing it returns to the crew subject to the leading-token check.
- Retain the selected slot ID and handle. Replace the current automatic recipient reset in `MissionView`. If the slot disappears or the handle changes, stop staging immediately and mark the chip unavailable. Require explicit removal or replacement before sending. Never silently widen the audience.
- Enable Send for nonblank text, at least one ready image, or both, subject to the existing connected, running mission and posting checks. A recipient alone is insufficient. Removing the last photo from an otherwise blank draft hides Send. No terminal control is required.

On **Send**, keep the keyboard in place and lock the caption, recipient and tray. Show item and byte progress and replace Send with **Cancel** during upload. Recheck the mission and recipient before posting. Send one ordered batch with the trimmed caption or an empty string. On confirmation dismiss the keyboard and clear only the submitted draft. Display the host event once by event ID even if it arrives before the response.

Question answers and answer notes remain text-only. When idle, switch to the answer field while preserving the hidden post draft, chip and photos. If a new question arrives during upload, while awaiting confirmation or during uncertain delivery, keep progress and recovery actions visible until the post resolves or the person sets it aside. Then surface the still-open question. Never submit a photo caption as an answer.

### Preparing photos on iPhone

Use the system photo picker with ordered selection limited to the remaining slots. At eight photos, allow removal before adding more. Ask for camera access on use and offer the library if unavailable or denied. Cancelling or declining permission preserves the selection. Both Feed and Draft editors must handle image-only and mixed clipboard paste, preferring the image. Read clipboard data only on an explicit paste. Support locking edits without dropping keyboard focus.

In `project.yml`, add `NSPhotoLibraryAddUsageDescription` for saving Feed images and broaden `NSCameraUsageDescription` to cover pairing QR codes and photo capture. Regenerate `Runner/Info.plist` and localize both descriptions in `Runner/Resources/InfoPlist.xcstrings` for English and Simplified Chinese.

Prepare locally **before any upload**. Preserve upright PNG and JPEG data when possible. Apply rotation and mirroring to the pixels of oriented images so host previews display correctly. Convert HEIC/HEIF to upright JPEG. Use a matching filename extension, media type and encoded size. For this first version, ask for PNG, JPEG or HEIC/HEIF when given GIF, WebP, TIFF, RAW or an unreadable image. Keep all other selections in order even if preparation finishes out of order.

Allow **8 images**, **10 MiB per image** and **32 MiB total**, inclusive, measured after conversion and before wire encoding. Enforce **16,384 pixels per side** and **33,554,432 pixels total per image**, including 48 MP photos under the byte limit. Disable delivery while preparing or over budget. Identify the limit exceeded and show enough precision to distinguish even a one-byte excess.

Offer **Use smaller copy** beside the affected photo in Terminal review or inline in the Feed tray for either byte or dimension limits. Resize locally, preserve proportions, recalculate the totals and return to that same surface. Allow reducing or removing further items if the batch still exceeds the limit. Never change the original, start uploading on resize or silently send a subset.

Keep local copies scoped to the originating draft or review. Release them on removal, discard, confirmed delivery or disposal of that draft. Do not log image data, local paths or clipboard contents. Use English and Simplified Chinese strings, both Runner appearances, Dynamic Type and VoiceOver. Label controls by action and item, for example “Remove photo 2 of 3”. Announce progress milestones, failure and completion.

### Companion v1 contract

Use the existing encrypted connection and its current `welcome.features`. Check each action independently on every connection. The host contracts are [terminal image transfer](https://github.com/yicheng47/runner/pull/1804) and [remote Feed attachments](https://github.com/yicheng47/runner/pull/1897). No protocol version change is needed.

| Action | Required features | Delivery |
| --- | --- | --- |
| Paste into a controlled terminal | `upload` and `terminalPasteUploads` | Bind each `uploadStart.terminalSession` to that session. Finish with one `terminalPasteUploads` carrying `session` and ordered `uploads`. The result contains `count`. |
| Post images to a running mission | `post`, `upload` and `postAttachments` | Omit `terminalSession`. Include ordered `uploads` alongside `mission`, `to` and `text` in one `post`. Omit `uploads` for plain text. |
| Open a Feed attachment | `postAttachments` | Use `attachmentFetch` with `mission`, `eventId`, the host’s `index`, `variant`, byte `offset` and `maxBytes` of 65,536. Reading requires neither upload nor posting rights. |

At dispatch, `HostClient` must check the advertised features for the operation. Map `uploadStart`, `uploadChunk` and `uploadCancel` to `upload`, and `attachmentFetch` to `postAttachments`. For final delivery enforce the combinations above. A plain post still requires only `post`. Allow at least 30 seconds for each upload request and the final paste or photo post. Keep unrelated timeouts unchanged.

Pin the batch to the current `HostClient` channel generation. Check it inside the client before enqueueing each start, chunk, cancellation and final request. Invalidate on disconnect or route switch, even when `HostStore` stays connected. Keep track of whether final delivery could have reached the host.

Send `uploadStart` with `name`, `size`, `mediaType` and the applicable binding. Retain each `uploadId` and reject zero `chunkSize`. Send sequential `uploadChunk` requests starting at offset zero, at most the smaller of `chunkSize` and 64 KiB of raw bytes. Encode `data` as Companion `TerminalBytes`. Advance progress and byte offset only after acknowledgement. Never finalize a partial batch.

Use `activeFeatures` for layout during reconnect. Show update guidance only for a known unsupported host. Dispatch only on a live connection with current features. Hide unsupported actions independently on each surface. For an unavailable image paste, explain why and preserve the draft. Keep supported text actions available. If a retained draft loses photo support, let the user remove the photos before sending text alone.

### Cancellation, interruptions and uncertain delivery

| Point of interruption | User-visible result and recovery |
| --- | --- |
| Before final paste or post | Cancel prevents final delivery. On **every** failure or abort before delivery, try to send `uploadCancel` for each known ID, including completed items, while the original channel remains open. This includes start or chunk failures, timeouts and loss of eligibility. Restore the selection, caption and recipient. Show errors inline. Manual Retry starts over with fresh IDs once eligible. |
| Control, destination or channel changes | Stop terminal uploads when control is lost, an answer is needed or the session closes. Stop Feed uploads if the mission stops or the recipient becomes invalid. Stop either transfer on a destination or channel change. Handle both `routeSwitching` and `routeSwitched`. Ignore stale picker and transfer callbacks. Retain recovery only at the original destination. Never redirect a batch or resume it automatically. |
| Final paste or post dispatched | Replace Cancel with a pending state. On an explicit host rejection, cancel any remaining staged IDs and restore the draft with the error. A local timeout, dropped connection or missing reply after possible dispatch means **delivery unconfirmed**. Preserve the draft and ask the person to check the prompt or Feed before choosing to retry. Never replay on reconnect or infer success from matching text. |

### Reading Feed images

Decode `attachments` and legacy `attachmentCount` on initial history, older pages and `feedAppended`. Preserve order, host indices and captions. Decode unknown attachment kinds tolerantly with `WireValue` and count them alongside files without hiding sibling images or text. Avoid double counting. Show missing items in place. Skip the body for empty captions. Reserve proportional thumbnail space from host dimensions or a stable placeholder, including in the row height estimate used for scrolling and pagination.

Fetch `thumbnail` only for visible images on any route. Tap to open the viewer and fetch `original` for the selected image. Pinch to zoom, swipe among images in that post, save to Photos or share the loaded original. Ask for add-only Photos access when saving. Permission denial leaves the viewer usable. Closing returns to the same Feed position.

Require a stable `totalBytes` from 1 byte through 10 MiB, the requested `offset`, chunks of at most 64 KiB and forward progress. Reject overruns, premature or missing `eof` and undecodable images. Allow up to three thumbnail fetches per route and prioritize the selected original. Keep failures retryable in place without blocking terminal input or Feed updates.

Bound the cache and key it by computer, mission, event, attachment index and variant. Stop obsolete requests and ignore stale results. Clear previews and originals when forgetting a host, releasing its cache or signing out. Ignore late writes after each of these actions.

When only a count is available or viewing is unsupported, show the count with the computer’s display name, such as “2 attachments on Mac Studio”, even for an empty caption. Explain how to update an incompatible host. Leave the row readable without a failing viewer action.

## Implementation order

1. **Verify the wire contract.** Extend the Companion models and fixture tests. Prove that `HostClient` checks the right features and rejects requests from a replaced channel before wiring up either send action.
2. **Build the shared photo flow.** Add permission strings, selection, local preparation and one ordered uploader. Test interruption and cleanup with a mock connection. Keep final delivery in the destination that owns the draft so a terminal can only paste and a mission can only post.
3. **Complete Terminal 1A.** Update `TerminalPreferences`, `TerminalInputState`, Settings and the accessory row together. Ignore the old typing value while preserving keyboard visibility preferences and custom keys. Connect review and paste to the controlled `TerminalSession`. Verify Live, Draft and takeover before moving on.
4. **Complete Mission Feed 2F.** Carry attachment metadata through `HostStore` into Feed rows and the viewer first so photo-only events are readable. Then connect `MissionComposer` and the single pill to posting. Check that a directed photo post appears once, opens at full size and leaves question answers independent.
5. **Verify both destinations together.** Run the automated checks below, review the resulting code and exercise the reviewed build on Simulator. Check switching panes, missions and routes during a transfer. A pass requires the right destination, no duplicate delivery and a recoverable draft on failure. Record any checks that require a physical phone.

## Checks

- **Wire compatibility.** Keep the current stage 1 fixture pin and all existing files unchanged. Extend `scripts/copy-companion-fixtures.py` to import only the 11 new fixtures from [Runner 4e4839f3](https://github.com/yicheng47/runner/tree/4e4839f3fd18790d356a1f607e1c5276ea4c06a3/crates/runner-core/src/companion/fixtures). Add `upload_start`, `upload_start_unbound`, `upload_chunk`, `upload_cancel`, `terminal_paste_uploads`, `post_uploads` and `attachment_fetch` as requests. Add `result_upload_start`, `result_terminal_paste_uploads`, `feed_appended_attachments` and `result_attachment_fetch` as responses or events. Update the round-trip inventory and verify null results for chunk and cancel. Exercise the action-to-feature mapping on terminal-only, Feed-only, read-only, fully capable and older hosts.
- **Preparation and transfer.** Test localized permission strings, denied access, PNG, rotated JPEG, HEIC, malformed data, 48 MP resize, ordered selection and all limits exactly and one over. Verify no early or partial delivery. Exercise zero chunk size, acknowledged progress, cancellation and cleanup after a middle-item error. Check that a route switch never moves IDs to another channel, Retry uses fresh IDs and a final timeout stays unconfirmed. Test double taps and late replies.
- **Terminal.** Test upgrades from saved Draft with Keyboard on open both ways, the six custom keys, retained text and selection, Cancel and one-shot Send. Exercise Live and Draft, picker and clipboard, split pane switching, takeover, every answering state and stopped sessions. Verify ordered paths, no input leaking through or after an upload, zero automatic Returns for photos and exactly one on a later Draft Send.
- **Feed.** Test text-only, photo-only and mixed posts to the crew and a member. Cover pasted and typed leading `@` with whitespace, multiple mentions, inline `@`, incomplete names, chip removal, roster loss and questions mid-upload. Verify both response/event orders, keyboard dismissal, mixed indices, unknown kinds, missing and count-only rows, pagination, invalid chunks, retry, viewer navigation, scroll position and cache eviction.
- **Live acceptance for implementation.** Run `make build`, `make test` and `make sim`. Follow the repository’s shared dev host lock and teardown procedure. Verify both destinations against a compatible host, interrupt a transfer during a route change, and check older-host fallbacks. Check the 375 pt light layout and dark layout, larger text, VoiceOver and both languages. Record simulator gaps separately, including physical camera capture for maintainer verification.

## Out of scope

General file uploads or downloads, a Files picker, multiple directed recipients, photos in question answers, automatic submission of terminal paths, persistent background transfers and changes to the desktop or relay.
