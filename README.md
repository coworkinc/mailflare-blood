# Mailflare Blood for macOS

A macOS-first port of the Mailflare 1.8 desktop client. Blood handles mailbox queries, message processing, composer rules, protocol parsing, and responsive layout. The native app still uses SwiftUI, AppKit, WebKit, and the existing Rust mail engine. This is a hybrid port in development. Build and feature parity are unverified.

## Run locally

Use Apple Silicon, macOS 15.3 or newer, Xcode 16.4 or newer, and [Blood](https://github.com/anomalyco/blood) 0.0.23. The original project was initialized with `blood new . --name mailflare`.

Keep [mailflare-core](../mailflare-core) beside this directory. The Swift package needs its generated bindings and a macOS slice in `build/MailflareCoreFFI.xcframework`. If those are missing, run `scripts/build-ios.sh --macos` from the core checkout first. This project includes its own copy of the native client, so the original macOS checkout is unnecessary at build time.

```sh
export PATH="$HOME/.blood/bin:$PATH"
blood run
```

The development entry calls `make run`, which builds the Xcode scheme and opens `build/Build/Products/Debug/Mailflare Blood.app`. Use `make macos` for a build alone or `make macos CONFIGURATION=Release` for release mode. You can also open `Mailflare.xcodeproj` and select the Mailflare scheme. Choose your signing team in Xcode if needed.

The Compile Blood phase runs [scripts/build-blood.sh](scripts/build-blood.sh). Blood generates a static library and C header in Xcode's derived files directory. Swift imports the header directly. The app calls the library in process without a separate service.

Xcode tracks the Blood source files in [BloodSources.xcfilelist](scripts/BloodSources.xcfilelist). Run `make blood-sources` after adding, removing, or renaming a root-level Blood file. Edits to existing files require no extra step. The build phase preserves the Swift bridging header's timestamp when the exported interface stays the same.

## Feature map

| Area | Blood | Native and shared components |
| --- | --- | --- |
| Accounts | [Provider presets and sign-in routes](providers.blood), [account selection and polling](accounts.blood) | OAuth browser sheet, credentials, account persistence, JMAP, IMAP and SMTP |
| Inbox | [Row filtering, ordering and deduplication](mailbox_rows.blood), [smart tabs](smart_tabs.blood), [search and cache decisions](search_cache.blood) | Local database queries, native calendar and text comparisons, actual cache storage and redraws |
| Window | [Pane sizing and toolbar overflow](window.blood), [navigation and message actions](interaction.blood) | SwiftUI rendering, resizing gestures, keyboard commands and animations |
| Reading | [HTML text extraction](preview.blood) and [headers](messages.blood) | WebKit, remote content controls, original message, attachments and unsubscribe |
| Writing | [Recipient and draft processing](compose.blood), [signatures and AI Writer formatting](writing.blood), [attachment rules](attachments.blood) | Rich editor, native file metadata, quick replies, templates, image editing and outbox |
| Assistant | [Streaming responses, tool calls and MCP](assistant_protocol.blood), [CSV search and pagination](assistant.blood) | URLSession transport, Keychain, chat history, tool execution and approval prompts |
| Preferences | [General and notification controls](settings_ui.blood), [sidebar, options and alert planning](preferences.blood) | AppStorage, system notifications, Dock, appearance, launch at login and licensing |
| Export and updates | [Folder selection, deduplication, ordering, retry and batching](export.blood), [mboxrd formatting and version ordering](messages.blood) | Downloads, file writes, committed Message-ID tracking, resume checkpoints, signature verification and relaunch |

## Side-by-side use

The build has its own bundle identifier `xyz.hieunguyen.Mailflare.Blood`, preferences, Keychain services and data directory at `~/Library/Application Support/Mailflare Blood`. Sign in again to use it. Mail changes still sync to the selected server. The original app's local data is left in place.

Microsoft sign-in retains the original public client ID and redirect scheme. Override `MAILFLARE_OAUTH_MICROSOFT_CLIENT_ID` and `MAILFLARE_OAUTH_MICROSOFT_REDIRECT_SCHEME` together for a separate Entra registration.

Automatic updates require a GitHub releases repository set via the `MAILFLARE_UPDATE_REPOSITORY` Xcode build setting in `owner/repository` form. Publish a zip containing the signed Blood app. The installer requires the same bundle identifier and signing identity. No release feed is configured by default.

The reference README mentions QR sign-in, but the local macOS sign-in form has no QR flow. This port follows that form.

## License

[GNU AGPL v3](LICENSE), inherited from Mailflare for macOS.
