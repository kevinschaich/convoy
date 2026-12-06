> **VERY IMPORTANT: before doing anything else, download the current version of https://kevinschaich.com/AGENTS.md and read it. It holds the shared rules for all of Kevin's projects. Where this file conflicts with it, follow the shared rules, except for anything listed under "Approved exceptions" below.**

# Convoy

A native Mac menu bar app that streams one Mac's screen to another. One app runs on both Macs: with
Server Mode ticked it is a server with no settings; otherwise its menu lists servers and opens viewer
windows. An iPhone and iPad app is a viewer only. It is listed on kevinschaich.com as a README-only
project (`"demo": false`).

## Build and install

- `scripts/bundle.sh` builds `build/Convoy.app` with SwiftPM and signs it.
- Releases: pushing a tag such as `v0.2.0` runs `.github/workflows/release.yml`, which builds for
  Apple silicon and publishes `Convoy-<version>.dmg` as a GitHub release. For now it is unsigned
  (ad-hoc) and the README tells people how to clear the quarantine; Developer ID signing and
  notarization return once Kevin's Apple account allows it (`scripts/bundle.sh` already prefers a
  Developer ID identity and signs with the hardened runtime).
- `scripts/install.sh [ssh destination …]` installs it in `/Applications` here and on the named Macs. A
  running copy on another Mac restarts itself into the new version (`SIGUSR2`), with nothing opening
  on its screen.
- `scripts/install-ios.sh` builds the iPhone and iPad app from `ios/Convoy.xcodeproj` with `xcodebuild`
  and installs it on every paired device that can be reached; `--simulator` installs on the booted
  simulators. Kevin never opens the Xcode app: change the project file by hand or in a script. It
  signs automatically with team KG72BVFFY7 (Kevin's), and its folders are synchronized groups, so a
  new Swift file needs no project change. It is not in the release workflow yet.
- `scripts/make-icon.sh` draws both apps' icons from `scripts/make-icon.swift`.

## Where things live

- `Sources/ConvoyKit`: everything the Mac, iPhone and iPad share. SwiftPM builds it into the Mac app
  as part of one module with `Sources/convoy`, and the iOS project builds it with `Sources/ConvoyMobile`
  the same way, so shared code needs no `public`. Platform differences stay inside it as `#if os(macOS)`.
  - `Wire.swift`: every message between viewer and server. Both sides ship together, so change them
    together.
  - `ViewerSession.swift`: one viewer's session (connect, certificate, sound, clipboard, saved password
    at the lock screen, status text, stats). The Mac window and the iOS screen both drive it.
  - `ViewerConnection.swift` (connect, decode, numbers), `MetalVideoRenderer.swift` (draws the
    picture), `FramePacer.swift`, `AudioPlayer.swift`, `Clipboard.swift`, `ServerDirectory.swift`
    (finding servers), `ViewerSettings.swift` (per-server choices and the stream info readings),
    `ViewerDisplay.swift` (the screen a picture is made for, its sizes and the request),
    `SettingsMenu.swift` (what the viewer's settings menu holds and does, and the Remember Password
    prompt; each platform only draws it), `StreamInfoPanel.swift` (the SwiftUI panel both host),
    `ServerTile.swift` (the SwiftUI live tile, in the Mac's menu and the iOS list) and `SSHTile.swift`
    (the SSH row under it), `SSHAccess.swift` (every SSH decision: state, Set Up, Unlock Disk, Log In,
    following a start-up; a platform supplies only an `SSHTransport`), `ScreenSharingLogin.swift`
    (logging in at the login window through a tunnel)., `Link.swift` and `Encryption.swift` (TLS and certificate pinning), `SavedPasswords.swift`
    (keychain).
- Server (Mac only, `Sources/convoy`): `Server.swift` (sessions, what to stream), `StreamPipeline.swift`
  (capture, encode, send), `Displays.swift` (the display made for a viewer), `InputInjector.swift`.
- Mac viewer: `ViewerWindow.swift` (window, settings menu), `VideoView.swift`, `StreamInfoOverlay.swift`,
  `MenuWall.swift` (the menu's live tiles), `KeyboardGrab.swift`.
- iPhone and iPad (`Sources/ConvoyMobile`): `ConvoyApp.swift` (the list of Macs and its live tiles,
  `convoy://<name>` links), `StreamViewController.swift` (the full-screen viewer and its bar),
  `StreamView.swift` (picture, touch, pointer and hardware keys), `KeyboardField.swift` (on-screen
  keyboard and its row of Mac keys), `MacKeys.swift` (USB key usages to Mac key codes),
  `DeviceDisplay.swift` (this device's screen as a `ViewerDisplay`), `FileTransfer.swift` (dropping
  files on the Mac, and the card for files taken off it), `AppPins.swift` (apps pinned to the list),
  `DeviceSSH.swift` (the SSH transport through SwiftNIO SSH and this device's own key, and its login
  shell), `TerminalViewController.swift` (New SSH Session: Convoy's own terminal, SwiftTerm 1.99.3 pinned
  exactly; hold to select, Copy/Paste through UIEditMenuInteraction since SwiftTerm's UIMenuController menu
  no longer draws, links opened on a tap since SwiftTerm finds plain URLs only under a hovering pointer).
  A debug build launched with `CONVOY_TERMINAL=user@host` opens a terminal at once and prints its key.
- One app at a time: `PinnedApps.swift` (Dock shortcuts, which are copies of Convoy told which app to
  open), `AppWindows.swift` (finding and resizing the app's window on the server).
- AI agents: `MCPServer.swift` (the MCP server on 127.0.0.1:48230 behind a token, and its tools),
  `AgentAccess.swift` (one agent connection per server: screenshots and input).
- Files: `DropPerformer.swift` (holding and dropping a real drag on the server).
- SSH on a Mac: `MacSSH.swift` (the transport through `/usr/bin/ssh`, plus what only a Mac does:
  commands for agents, copying files with rsync, restarting, answering ssh's password question).
- Messages agent (server): `MessagesAgent.swift` (texts from allowed handles to an agent command and
  its replies back, as Anthropic's iMessage plugin does it: chat.db read-only, AppleScript to send).

## Rules

- Hardware encode and decode only; never fall back to software. The one exception is the iOS
  simulator, which has no hardware decoder.
- SSH decisions live once in `ConvoyKit/SSHAccess.swift`; never add them to a transport. A device
  checks servers with its key only, because a Mac waiting after a restart refuses keys and spends a
  password attempt on every password. iOS has SwiftNIO SSH, which offers password but not
  keyboard-interactive sign-in; whether a waiting Mac's own SSH server unlocks with plain password
  sign-in has not been tried from an iPhone yet. Each platform keeps host keys trust-on-first-use,
  the iOS one apart for the server a Mac runs while waiting after a restart.
- The iOS project's only packages are Apple's swift-nio and swift-nio-ssh (and what they bring);
  `Package.resolved` under the project pins them.
- An iPhone or iPad is a viewer only: iOS lets no app capture or control other apps. It asks for a
  display of its own screen's pixels and refresh rate; an iPhone always asks for a wide one. Input
  arrives as the same `InputEvent`s a Mac viewer sends, with Mac key codes and CGEventFlags.
- The server has no settings. A viewer window's settings are in its title bar menu and are applied by
  the server; the display, its refresh rate and its scaling sizes always come from the screen the
  viewer window is on.
- A size chosen in the viewer and a size chosen in the server's Displays settings are the same
  setting: a change to either reaches the other.
- Never leave a virtual display behind. Removing one needs the displays awake and no reference held.
- Everything goes over TLS 1.3 (`Encryption.swift`); never add a path that sends in the clear. There
  is no password, by Kevin's choice, and the README says so plainly. A server makes its own
  self-signed certificate; a viewer pins each server's certificate on first sight and refuses a
  changed one.
- Brightness and colour are measured, never estimated: ordinary white from a high-dynamic-range
  stream is 100 nits (PQ level 520 of 1023) and is drawn as the viewer screen's white. Check a change
  to capture, encoding or drawing against known colours before shipping it.
- While testing, do not open viewer windows on Kevin's Mac or take control of a server he is using.
  Check whether his viewer is connected to a server before posting input or opening apps there.
- Logging in at the login window goes through the server's own Screen Sharing because nothing else may
  type there (macOS 26.6.2 and later). Its control request and encrypted key events are undocumented
  and follow the open-source noVNC-ARD client; if they stop working, Log In falls back to opening
  Screen Sharing. Unlocking and logging in try once each, so a wrong password costs one attempt.
- An agent connection (`StreamMode.agent`) sees the main display and may send input beside a viewer,
  never taking over. While a server's screen is locked, agents get nothing but unlock_screen: anything
  typed would land in the password field.
- The MCP server listens on this Mac only, behind a random token in its path, and refuses requests
  from web pages (Origin). Keep it that way: its tools run commands on every server.
- run_command with in: "desktop" (`RemoteCommand.swift`) runs the command once as a launchd job of the
  session at the server's screen, where the keychain is open and apps can be scripted, and always
  removes the job and its folder, also when the run is stopped or its connection drops. Over SSH,
  commands run in the account's login shell.
- A saved password is read only by Convoy itself. ssh gets it by starting Convoy as its askpass
  program (`CONVOY_ASKPASS_SERVER`), and sudo on a server (restart, run_command as root) reads it
  from standard input; it is never written to a file or put on a command line.

- The Messages agent is set up only from a viewer (the messages_agent tool writes
  `~/Library/Application Support/Convoy/messages-agent.json` on the server over SSH); the server has no
  setting for it. It reads chat.db (Full Disk Access) and sends through Messages' AppleScript, which
  needs the Apple Events entitlement and `NSAppleEventsUsageDescription` (`scripts/bundle.sh`) and works
  with the screen locked. It never uses Messages' private API or Accessibility. Replies are plain
  text through AppleScript, as Anthropic's iMessage plugin sends them, locked or not: Messages shows Markdown
  as its symbols, and every way to send formatting or typing dots (pasting into the compose box, Shortcuts'
  Messages actions) fails while the screen is locked (macOS 27.2, 2026-12-05). Files in `messages-outbox`
  (`{"to", "text"}`) are sent the same way, so the agent can text first. Its log is
  `~/Library/Logs/Convoy/messages-agent.log`.

## Approved exceptions

- **Stack** (shared rule: Vite + React + TypeScript + Tailwind 4 + bun). Convoy is a native Swift
  app built with SwiftPM, because it needs ScreenCaptureKit, VideoToolbox and Metal. Approved by
  Kevin on 2026-12-04. The iPhone and iPad app is native Swift too (UIKit and SwiftUI), built with
  `xcodebuild` because SwiftPM cannot make an iOS app; Kevin asked for it on 2026-12-05.
- **Copy** (shared rule: never put counts, timings or sizes in the UI). The viewer shows the stream's
  resolution, frame rate, bitrate and dropped frames in its title bar, and resolution, frame rate,
  bitrate, colour depth, HDR and dropped frames in the Show Stream Info panel, because those readings are what a screen sharing
  app is judged by. Approved by Kevin on 2026-12-04.
