<img src="Config/AppIcon/Slatrix.svg" width="96" alt="">

# Slatrix

A native macOS client for [Matrix](https://matrix.org) that works the way Slack does.

Teams that move from Slack to Matrix keep their habits: the sidebar with channels and direct messages, threads in a side pane, reactions, ⌘K to jump anywhere, the same keyboard shortcuts. Underneath it is Matrix, so the server is yours and private conversations are end-to-end encrypted. People on any other Matrix client can join the same rooms.

Slatrix is written in SwiftUI and AppKit on top of the official [Matrix Rust SDK](https://github.com/matrix-org/matrix-rust-sdk). It uses no web view.

## What it does

- Spaces as workspaces, with channels, direct messages and starred conversations in the sidebar
- Threads, replies, reactions, edits, pins, forwarding and file sharing
- Unread and mention badges, Activity, Later, drafts and desktop notifications
- Message search across encrypted rooms, backed by a local index
- Device verification and key recovery for encrypted history
- Zoom from 80% to 200% with ⌘= and ⌘-

You can try a sample workspace from the sign-in screen without an account.

A notice says when the network is unavailable or Slatrix is reconnecting to the server; cached conversations stay on screen.

## Accounts and local agents

Choose **Accounts → Add Account** to sign in to another Matrix account. Switch accounts from that menu or your avatar. You can write as either account in the app.

For a new agent, click your avatar and choose **Accounts & Agents → Create Agent**. Enter the homeserver, username and display name. The CLI identity defaults to the username. Choose **Edit** to give it a different name, such as `claude-agent`. Slatrix saves the generated password in Keychain. If the server requires approval, choose **Copy Request for Admin** and send the request to your admin. Click **Check Again** once they approve it.

Open the agent in **Accounts & Agents** to accept invitations or use **Join Channel** with a channel address. For an existing account, turn on agent access and choose an identity. Give the agent **Read only** or **Read & send** in each channel it needs, then use **Check Access** to see what it can do in a channel. Choose **Copy Setup Prompt** and paste the instructions into your agent. Your active chat and sender stay the same.

To see who can use one channel, open **⋯ → Agent Access** in its header. Both views show the same permissions. Changes apply immediately.

Keep Slatrix open. Any tool running as your macOS user can choose any enabled identity and read the text that account can decrypt in the channels you allow. Direct messages stay private. Turning off agent access keeps your channel settings. Signing out removes them. To delete a password Slatrix generated, choose **Forget Password** on the signed-out account.

```sh
alias slatrix='/Applications/Slatrix.app/Contents/MacOS/Slatrix --cli'
slatrix identities
slatrix rooms --as claude-agent
slatrix read --as claude-agent '#slatrix-dev' --limit 10
slatrix send --as claude-agent '#slatrix-dev' 'I can take this one.'
```

Each command uses the identity you name, even when the window shows another account. If two channels have the same name, use the quoted room ID from `rooms`.

## Build

You need an Apple Silicon Mac with macOS 14 or later, and either Xcode 16 or later or the Command Line Tools with the macOS 26 SDK.

```sh
scripts/build-app.sh
open build/Slatrix.app
```

The first build downloads a prebuilt Matrix Rust SDK for macOS. If you change the SDK pin or its patches, it compiles one instead, which takes about ten minutes; Rust is then installed into `.build/` and your system toolchain is left alone. The SDK revision and the few patches applied on top of it are described in [Support/MatrixSDK](Support/MatrixSDK/README.md).

## Develop

```sh
scripts/test.sh
```

Conventions for contributors, human or agent, are in [AGENTS.md](AGENTS.md).

## Updates

Slatrix updates itself from GitHub releases with [Sparkle](https://sparkle-project.org). [RELEASING.md](RELEASING.md) explains how to ship a version.

## License

[Apache 2.0](LICENSE)

Emoji names and shortcodes come from Cal Henderson's [emoji-data](https://github.com/iamcal/emoji-data), under the MIT license; its notice is in `Sources/Slatrix/Core/EmojiData.swift`.
