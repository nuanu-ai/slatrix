# The Android app

The root `AGENTS.md` applies here in full: the product bar, the shared tokens and rule cases, testing and workflow. This file adds what is particular to Android and grows with the app.

- Kotlin and Jetpack Compose, in one Gradle project in this folder.
- The reference is Slack's Android app, not a smaller Slatrix for Mac: its tabs, navigation, gestures and wording. When unsure, do what Slack's Android app does.
- Matrix work goes through the SDK from `scripts/build-sdk.sh --android`, never Element's published `matrix-rust-components-kotlin`, which lacks our patches. Gradle takes its `kotlin` folder as a source set and its `jniLibs` as native libraries; minSdk is 35 (Android 15), so every phone gets backdrop blur, Material You, predictive back and edge-to-edge, with no branches for older versions. The bindings need:
  - JNA as `net.java.dev.jna:jna:5.18.1@aar`, plus `kotlinx-coroutines-core` and `androidx.annotation`;
  - `org.matrix.rustsdk.Android.init(applicationContext)` before `initPlatform`, or TLS verification fails;
  - rustls's `rustls-platform-verifier` at the version the package's `Cargo.lock` pins, with its ProGuard keep rule;
  - a 4–6 GB Gradle heap, since the generated Kotlin is large.
- Colors and radii come from `design/tokens.json`, spelled out once in Kotlin, with a unit test that checks them against the file. Screens use roles, never raw colors or literal sizes, and a lint rule rejects them as `scripts/lint.sh` does on the Mac.
- Product rules pass every case in `spec/`, with a unit test per file that reads it.
- Notifications arrive through Firebase Cloud Messaging. The Matrix push gateway is a small Cloud Function in the app's own Firebase project, so there is no server to run and no Firebase key to keep anywhere else.
- Element X Android is AGPL: read it to see how the SDK is used, never copy from it. Slatrix is Apache 2.0.
- CI runs the Android jobs when a pull request touches `android/`, `design/`, `spec/` or the SDK, and the required `build` check waits for them, so auto-merge does too.

## Tests

- **Matrix services against SDK fakes**: use subclasses of the generated SDK types. Catches authentication, stale completions and refresh persistence; misses real server behavior. Speed budgets time the real worker against these fakes at a busy account's scale; they miss FFI cost, so they guard the shape of the work rather than device timing.
- **Shared product policies**: run every case in each ported `spec/` file through the public Kotlin policy. Catches drift between apps; misses SDK mapping and rendering.

- **Compose screens**: drive real screens with fictional data through Compose semantics and render them with Roborazzi. Catches navigation, draft and appearance regressions; captures support visual review but miss physical input, real server behavior and device timing.

- **Message row, measured**: lay out the real row over pairs of contents, widths, font sizes, directions, send states and reactions, and read where each part is. Catches a time out of its corner, overlaps, clipped text and anything a reaction or a send state moves; misses drawing and scrolling.
- **Opening attachments**: download through an SDK fake into the real cache, then read the intent and content link Android would hand another app. Catches files saved outside the shared folder, a provider path that doesn't match and a missing read grant; misses the app that opens the file.
- **Shared design tokens**: compare the Android colors in light and dark, the shared file and avatar colors, and the radii with `design/tokens.json`. Catches cross-platform drift; misses rendering.
- **Session storage**: reopen encrypted sessions through the real Android Keystore and app files. Catches lost session fields, plaintext credentials, tampering and missing keys; misses hardware-specific key behavior and abrupt power loss.
- **Appearance and notification storage**: reopen Android preferences after changing color mode, theme, chat wallpaper, high contrast, workspace theme overrides, message text size, previews or what notifies. Catches lost choices and one account's choice reaching another; misses rendered application and abrupt process death.
- **Recent searches storage**: reopen an account's recent searches through Android preferences, and plant stored lists that break the rules. Catches lost or mixed-up searches and unchecked stored values; misses abrupt process death.
- **Saved messages storage**: reopen an account's Later, removals included, through Android preferences, kept as its account data content, and open a list kept earlier in the Mac's vault format or planted to break its rules. Catches lost or mixed-up items, a lost removal, an earlier list that no longer opens and unchecked stored values; misses abrupt process death.
- **Window configuration**: inspect the real Activity's keyboard adjustment mode and launch background, and the system bar icons the app sets. Catches a missing resize request, a launch that flashes the wrong color, or icons that ignore the chosen color mode; actual IME geometry and icon contrast still need emulator inspection.
- **Native composer input**: inject keyboard events into the real Compose screen with an SDK draft fake. Catches lost input across draft state updates; misses real server behavior and keyboard-specific autocorrection.
- **Push delivery**: resolve the real messaging service, inspect its durable WorkManager work and render SDK notification statuses through Android's notification manager. Catches wiring, filtering, preview privacy, tap identity and duplicate alerts; misses the deployed gateway and device delivery.
- **Network connectivity**: drive Android's default-network callbacks through Robolectric. Catches missed network loss, network-switch races and leaked callbacks; misses device radios and server reachability.
- **Build configuration**: run Gradle with external Firebase configuration and gateway properties, and open the release APK it builds. Catches rejected deployment URLs, unsafe configuration, and an emulator ABI or SDK symbol table in release; misses Firebase APIs and delivery.
- **Launch**: render the app on a device with a session in the real Keystore and an SDK fake that holds the restore. Catches screens that flash while restoring and a Back that drops a saved session; misses real server timing.
- **Device startup**: launch the real application and call the native SDK through its generated bindings. Catches missing entry points, startup failures and JNI packaging; misses authenticated server behavior.
- **Reading, on a real server**: `uv run android/tests/reading.py --serial <emulator>` taps through the installed debug app against a private Synapse, through scrolling, the background, a restart, a thread and a rebuilt Activity, and asks the server what is unread. Catches an app that stops sending read receipts, or sends them for what nobody saw, while every test with a fake passes; misses encrypted rooms and push. It replaces the debug app on that emulator.
- **Android lint**: run the real detector on Kotlin fixtures. Catches off-system Compose colors and sizes; misses rendered layout and contrast.

A device test whose screen collects state set on a background thread, as `MatrixAccount`'s is, gives its Compose rule a `StandardTestDispatcher`. The default dispatcher resumes effects on the thread that set the state, so the screen recomposes on that thread instead of the main one, which corrupts Compose's slot table.

Run `./gradlew :lint-rules:test :app:testDebugUnitTest :app:lintDebug` from this folder after preparing the SDK package.
