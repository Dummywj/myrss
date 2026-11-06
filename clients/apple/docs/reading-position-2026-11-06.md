# macOS reading-position investigation — 2026-11-06

Scope: actual macOS App through Computer Use, authenticated existing service, two real long articles, isolated reading-position JSON under `/tmp/myrss-position-debug/`. User position JSON was backed up privately (0700 directory, 0600 backup) before testing and remained byte-for-byte unchanged. Credentials were neither displayed nor migrated; no Keychain reads. Raw private files and traces are not committed.

## Reproduced cause

Baseline checkout and installed App started at `5ac67b1426a759c05d7e6fe41be0852e0023ae6a`. The first test build included the provisional-body preservation fix described below but **did not** include the viewport fix; it still reproduced the actual reported A→B→A failure.

A: “The Iron(wood) Throne: Google's TPU Stakes Its Claim on Inference”, id `97e0683ae8064999b5a29a253f1d3f62`, Chinese body length 9031, 120 blocks. B: “Elon Is Doing It Again: SpaceX Will Be The World’s Biggest AI Cloud”, id `69df0edc9d15424ab3ec25cf05c1c615`, Chinese body length 4789, 53 blocks.

| A snapshot | scrollY | document height | viewport height | body length | saved fraction |
| --- | ---: | ---: | ---: | ---: | ---: |
| Visible, before switch | 3404 | 12571 | 851 | 9031 | 0.29044 |
| During switch, second flush | 3404 | 225553 | 0 | 9031 | 0.01509 |
| Reopened A, actual UI | 0 | — | 851 | 9031 | top |

SwiftUI detaches/reparents the shared WKWebView between readers. A later flush still sees the outgoing text and offset but measures a zero-size viewport; the narrow layout inflates document height. That invalid snapshot overwrites the valid visible save. Its fraction falls below the 2% restoration threshold, so reopening starts at the top. Capturing the Swift article ID alone did not prevent this: both snapshots really belonged to A, but only the first had valid layout. The former synthetic tests kept the WKWebView in one fixed window and missed this lifecycle.

## Change

- Reject saved snapshots unless both DOM viewport dimensions are positive. Cover zero-height and zero-width layouts in an actual WKWebView regression.
- Stamp each applied DOM with a fresh owner token and require returned snapshot ownership to match the token captured when the save was requested. A legitimate outgoing snapshot can finish after the host changes article; a snapshot of a replacement document cannot be attributed to the outgoing article. Restore also checks generation and DOM owner.
- Do not delete durable positions after timed retries against a short provisional body. A real captured long-article regression previously restored to 0 after a provisional summary; it now preserves the record and restores to 10073 for a 10072.8 target. A scrollable revised/translated body uses fraction when text length has drifted substantially.
- Normal macOS termination waits for the last snapshot and actor-backed file write, covering a scroll followed immediately by Cmd-Q. This does not promise recovery from force-kill or power loss before a write.
- Debug-only, opt-in `MYRSS_READING_POSITIONS_FILE` and `MYRSS_POSITION_TRACE` support isolated real-App acceptance. They are inactive by default and compiled out for Release. Traces contain IDs/layout metrics, not article HTML, credentials or request headers.

## Actual App acceptance

Computer Use initially could not see the App window. After the desktop was available, explicitly opening the selected App in Finder exposed the main window; no permissions were changed.

- With viewport fix: A scroll fraction 0.29044 → B scroll fraction 0.31913 → A 0.29013; repeated B→A recovered A at 0.29131. Images changed total document heights, so pixel/fraction comparisons alone are insufficient: the reader restores the saved block/offset where blocks match.
- B recovered a nonzero saved block on repeat visits (fraction varied with image geometry, e.g. 0.24245 and 0.36385); it no longer starts at the top.
- Switched A to original (9031 Chinese characters versus 32799 original characters); toggling language kept reading away from the top. The language override is per-view and does not claim to persist across process launch.
- Quit and cold-launch with the same isolated position file: A returned to its saved section (0.29044). Background detail revalidation and image updates did not reset it to the top; repeated A→B→A remained restored.
- Scroll two more pages and immediately Cmd-Q: termination trace saved y=4791, viewport=851, width=875. Cold launch restored that section (subsequent image geometry yielded y=4926 rather than the old y≈3404).

- Final image-instrumented cold run: A had 25 image elements, pending visible images 1→0, y=4924, height=13085; B had 16 image elements, pending visible images 3→0, y=3077, height=9316. A→B→A after these completions remained away from the top (A fraction 0.40261 after the additional reading). Offscreen lazy images deliberately remain unrequested; `complete` includes success and failure, so this verifies settled visible image layout rather than claiming every remote image downloaded successfully.

## Checks and limits

`swift test --package-path clients/apple`: 217 tests / 41 suites passed. The first full run exposed test-fixture leakage: an earlier shared-host image fixture left an invalidated API session attached; the new real-article regression now explicitly clears the host client, and the full suite passes. The reader suite includes actual zero-size WKWebView, foreign DOM-owner rejection, awaited durable termination save, cache→network refresh, article switching and provisional-body regressions.

macOS arm64 Debug and generic iOS Simulator builds pass. No physical iPhone retest was performed; iOS native scrolling/inset handling was left intact. Existing positions already overwritten by older builds cannot be reconstructed automatically; this change preserves remaining records and future valid saves.

Build identity is embedded by the normal build script; delivery reports the final commit and installed binary identity separately, avoiding a self-referential commit hash in this file.
