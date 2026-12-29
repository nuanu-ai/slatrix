# Matrix Rust SDK

The official `matrix-rust-components-swift` releases ship iOS slices only, so
`scripts/build-sdk.sh` builds [matrix-rust-sdk](https://github.com/matrix-org/matrix-rust-sdk)
for macOS at the revision pinned by `SDK_REV` in that script, with these patches
applied in order:

- `0001-canonical-edited-search-hits`: search hits for edited messages point at the original event (ID, sender, time) with the edited body, so jumping to a hit finds it in the timeline.
- `0002-clt-framework-export`: adds xtask `--skip-xcodebuild` and `--stable-toolchain` so `build-framework` works with Command Line Tools only and a pinned Rust toolchain.
- `0003-bounded-cached-search-replay`: replays a bounded slice of already-cached room events into a newly configured search index, so history cached before indexing becomes searchable.
- `0004-focused-cache-freshness`: forwards later edits, reactions and redactions into event-focused (jump-to-message) timelines, which otherwise show stale content.
- `0005-focused-initialization-retry`: lets a failed or cancelled event-focused timeline initialization be retried instead of failing with `CacheStateAlreadyExists`.
- `0006-custom-account-data`: lets the bindings observe and fetch account data of a custom type, which Later syncs through.
- `0007-unread-counts-catch-up-with-stored-receipts`: while a room counts anything as unread, the event cache also checks the store for the user's newer receipts, so a room read on another device clears.
- `0010-abort-refused-changes`: lets the bindings abort every deletion, edit or reaction the server refused, straight from the send queues, so it stops holding up what was sent after it; and gives a send's handle its transaction ID.
- `0012-bundled-link-previews`: turns on Ruma's support for the link previews a sender puts in a message (MSC4095) and passes them through the bindings, both ways. One it can't read is dropped where events enter the SDK, since Ruma would otherwise refuse the whole message.
- `0013-drop-a-connection-that-went-silent`: pings the server over HTTP/2 every ten seconds and drops a connection that doesn't answer in ten more. A connection a VPN left behind otherwise takes every request, sync included, until the system gives up on it minutes later.

Send each patch upstream and drop it once an SDK release includes it.

When the pin or the patches change on `main`, `.github/workflows/sdk.yml` builds the package once and
publishes it as an `sdk-<key>` prerelease; `scripts/build-sdk.sh` downloads it instead of compiling.
