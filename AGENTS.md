> **VERY IMPORTANT: before doing anything else, download the current version of https://kevinschaich.com/AGENTS.md and read it. It holds the shared rules for all of Kevin's projects. Where this file conflicts with it, follow the shared rules, except for anything listed under "Approved exceptions" below.**

# Convoy

A native Mac menu bar app that streams one Mac's screen to another. One app runs on both Macs: with
Server Mode ticked it is a server with no settings; otherwise its menu lists servers and opens viewer
windows. It is listed on kevinschaich.com as a README-only project (`"demo": false`).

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

## Where things live

- `Sources/convoy/Wire.swift`: every message between the two sides. Both sides ship in one app, so
  change them together.
- Server: `Server.swift` (sessions, what to stream), `StreamPipeline.swift` (capture, encode, send),
  `Displays.swift` (the display made for a viewer), `InputInjector.swift`.
- Viewer: `ViewerConnection.swift` (connect, decode, numbers), `ViewerWindow.swift` (window, settings
  menu), `MetalVideoRenderer.swift` (draws the picture), `StreamInfoOverlay.swift`, `MenuWall.swift`
  (the menu's live tiles).
- Both: `Encryption.swift` (TLS and certificate pinning), `SavedPasswords.swift` (keychain).
- One app at a time: `PinnedApps.swift` (Dock shortcuts, which are copies of Convoy told which app to
  open), `AppWindows.swift` (finding and resizing the app's window on the server).
- AI agents: `MCPServer.swift` (the MCP server on 127.0.0.1:48230 behind a token, and its tools),
  `AgentAccess.swift` (one agent connection per server: screenshots and input).
- Files: `DropPerformer.swift` (holding and dropping a real drag on the server).
- SSH: `SSHAccess.swift` (checks, sessions, key setup, unlocking a disk after a restart),
  `ScreenSharingLogin.swift` (logging a Mac in at its login window by typing through its own Screen
  Sharing, over an SSH tunnel).

## Rules

- Hardware encode and decode only; never fall back to software.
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
  program (`CONVOY_ASKPASS_SERVER`), and sudo on a server (restart, run_command with sudo) reads it
  from standard input; it is never written to a file or put on a command line.

## Approved exceptions

- **Stack** (shared rule: Vite + React + TypeScript + Tailwind 4 + bun). Convoy is a native Swift
  app built with SwiftPM, because it needs ScreenCaptureKit, VideoToolbox and Metal. Approved by
  Kevin on 2026-12-04.
- **Copy** (shared rule: never put counts, timings or sizes in the UI). The viewer shows the stream's
  resolution, frame rate, bitrate and dropped frames in its title bar, and resolution, frame rate,
  bitrate, colour depth, HDR and dropped frames in the Show Stream Info panel, because those readings are what a screen sharing
  app is judged by. Approved by Kevin on 2026-12-04.
