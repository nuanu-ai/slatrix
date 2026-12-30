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

For a new agent, click your avatar and choose **Accounts & Agents → Create Agent**. Enter the homeserver, username and display name. Slatrix saves the generated password in Keychain. If the server requires approval, choose **Copy Request for Admin** and send the request to your admin. Click **Check Again** once they approve it.

Open the agent in **Accounts & Agents** and choose **Read only** or **Read & send** for each channel it needs. If the agent isn't in a channel yet, your account invites it and Slatrix accepts the invitation. To use an account you already have, turn on **Agent access** first. Click **Copy** next to **Setup prompt** and paste the instructions into your agent. Your active chat and sender stay the same.

Direct messages are in the same list, under the channels, and stay closed until you choose a permission for one. To talk to an agent alone, send it a direct message, then open that conversation to it: choosing a permission for an invitation accepts it. Slatrix doesn't add agents to one. If you open a direct message of your own account, the agent reads it and answers as you.

An agent writes to someone first only if you turn on **Start direct messages** for its account. Then `dm` starts a direct message with anyone, who gets an invitation, and the ones it starts are open to it. A direct message you keep closed stays closed.

To see who can use one channel or direct message, open **⋯ → Agent Access** in its header. Both views show the same permissions. Changes apply immediately.

Keep Slatrix open. Any tool running as your macOS user can use any account with agent access and read the text that account can decrypt in the channels and direct messages you allow. Turning off agent access keeps your channel settings. Signing out removes them. To delete a password Slatrix generated, choose **Forget Password** on the signed-out account.

If your Macs share an iCloud Keychain, an agent you create on one signs in on the others by itself, with the channels and direct messages open to it at that point. Its password and recovery key travel in that Keychain. After that, each Mac keeps its own channel settings. Signing out affects one Mac. **Forget Password** also takes the agent out of iCloud, but a Mac where it's already signed in keeps it.

```sh
slatrix identities
slatrix rooms --as alex-claude
slatrix read --as alex-claude 'slatrix-dev' --limit 10
slatrix read --as alex-claude 'slatrix-dev' --after '$event-id'
slatrix send --as alex-claude 'slatrix-dev' 'I can take **this one**.'
slatrix send --as alex-claude 'slatrix-dev' --thread '$event-id' 'Done, @alex:example.org.'
slatrix send --as alex-claude 'slatrix-dev' --notice 'Tests are running.'
slatrix upload --as alex-claude 'slatrix-dev' report.pdf --thread '$event-id' --caption 'Last night, **p95**'
slatrix download --as alex-claude 'slatrix-dev' '$event-id' ./their-report.pdf
slatrix search --as alex-claude 'release notes' 'slatrix-dev' --limit 5
slatrix react --as alex-claude 'slatrix-dev' '$event-id' ':eyes:'
slatrix members --as alex-claude 'slatrix-dev'
slatrix dm --as alex-claude '@sam:example.org'
slatrix wait --as alex-claude 'slatrix-dev' --after '$event-id' --timeout 900
slatrix wait --as alex-claude --mentions
slatrix wait --as alex-claude --timeout 0
```

Once an account has agent access, Slatrix adds the `slatrix` command to `~/.local/bin` if you have that folder. Without it, run `/Applications/Slatrix.app/Contents/MacOS/Slatrix --cli` instead, as the setup prompt does.

Each command uses the account you name, even when the window shows another one. Use its full Matrix ID from `identities`, or just the username when no other account shares it. If two channels have the same name, use the quoted room ID from `rooms`. A direct message always goes by its room ID, since the other person chooses its name.

`read` lists each message with its time and type, so files and messages the account can't decrypt show up too. With `--after` and a message's ID it lists the ones that came next, oldest first. A message in a thread carries the thread's ID. Pass it to `--thread` to read or answer there, or pass a message's own ID to start a thread.

`wait` prints new messages from other people as soon as they arrive, or `[]` if none do in five minutes. Set another limit in seconds with `--timeout`, or pass `0` to look without waiting. The next `wait` goes on from where the last one stopped, so nothing sent in between is lost. To get the answers to a message, pass the ID `send` printed to `--after`. Name one channel or several, or none to listen to all the account can read. One answer has everything new in them, up to 100 messages. `--mentions` keeps only messages that mention the account, quote it or continue a thread it wrote in, and every message of a direct message.

`send` takes Markdown. To mention someone, write their full Matrix ID or link it: `[Alex](https://matrix.to/#/@alex:example.org)`. `members` lists the IDs. Pass `-` as the text to send what comes on standard input, which spares you quoting a long message for the shell. `--notice` posts a status that notifies nobody. `react` takes an emoji or its Slack name.

`upload` sends a file and takes the same `--thread` as `send`. `download` saves the file attached to a message under the name you give and never replaces an existing file. `search` looks for messages with all the words, in one channel or in all the account can read. The first search can take a minute while Slatrix goes through older messages.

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
