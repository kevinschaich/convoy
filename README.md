[![Convoy by kevinschaich](https://kevinschaich.com/og/convoy.png)](https://kevinschaich.com/project/convoy/)

# Convoy

Native Mac-to-Mac screen sharing in 5K, 120 Hz, 10-bit HDR.

**[Download for Mac →](https://github.com/kevinschaich/convoy/releases/latest)**

## How it works

One small menu bar app runs on both Macs. Tick **Server Mode** on the Mac you want to reach; on the
other, click its live tile in the menu to open it in a window.

- **Made for your screen.** The picture matches the display the window is on: its resolution, its
  refresh rate and the same scaling sizes macOS offers for it. A size picked in the server's Displays
  settings shows up in the viewer too.
- **10-bit HDR, sound, keyboard shortcuts and the clipboard** all come through.
- **Hardware encoding and decoding** on both Macs, through Apple silicon's media engine.
- **Quality** is your choice, in the window's settings menu: Lossless sends every pixel untouched and
  needs a fast link; the other tiers aim for about 1000, 500, 250, 50 and 10 Mbit/s.
- **Show Stream Info** in the same menu puts the resolution, frame rate, bitrate, colour depth, HDR
  state and dropped frames over the corner of the picture.
- **Finds servers by itself** on the same network or the same Tailscale network, and uses a wired
  connection when both Macs have one.
- **Pin an app to your Dock.** **Pin to Dock** in the settings menu puts the server's front app in your
  Dock, with its own icon. It opens in a window of its own, sized to the app; resizing the window
  resizes the app.
- **Drag and drop files** both ways: drop files on a window to put them where you let go on the
  server, or drag a file out of a window onto your Mac.
- **Remember the server's password** (settings menu, off by default) and Convoy types it at the
  server's lock screen for you. It stays in your Mac's keychain.
- **SSH from the menu.** Each server's tile offers **New SSH Session** in your terminal app, or
  **Set Up SSH** if this Mac's key isn't on it yet.
- **Let AI agents use your Macs.** Convoy runs an MCP server on your Mac. Choose **Copy MCP Setup for
  AI Agents** in its menu and paste the command into a terminal to add it to Claude Code; other agents
  take the address in it. Agents can see each Mac's screen, click, type and press keys there, run
  commands over SSH (as root too, with its password remembered, or inside the session at its screen),
  and restart, unlock and log in a Mac. Only your Mac can reach it, and nothing is typed at a locked
  screen except its saved password.
- **Bring a server back after a restart.** A FileVault Mac on macOS 26 or later waits after a restart
  until its disk is unlocked. **Unlock Disk** under its tile unlocks it over SSH and, with its password
  remembered, logs it in, and Convoy starts there by itself. This needs Remote Login and Screen
  Sharing turned on for the server.

Know before you use it:

- **Everything is encrypted, but there is no password.** Convoy uses TLS 1.3, the encryption HTTPS
  uses, so nobody on the network can see or change what is sent. But any Mac that can reach a server
  on the network can connect to it and control it, so use it only on networks you trust. Each
  server makes its own certificate; a viewer remembers it the first time it connects, and refuses
  that server if it later shows a different one.
- A server gets a display made for the viewer, through a macOS interface Apple does not document, so a
  future macOS may change it. A monitor or KVM attached to the server shows the same picture while
  you're connected, and goes back to normal when you disconnect.

## Install

Convoy runs on Apple silicon Macs with macOS 15 or later. Install it on each Mac you want to use.

1. [Download the latest release](https://github.com/kevinschaich/convoy/releases/latest) (the `.dmg`).
2. Open it and drag **Convoy** onto **Applications**.
3. This release isn't signed by Apple yet, so macOS refuses to open it. Let it through once, in
   Terminal:

   ```bash
   xattr -dr com.apple.quarantine /Applications/Convoy.app
   ```

   Or open Convoy, click **Done**, then go to System Settings › Privacy & Security and click
   **Open Anyway**.
4. Open Convoy. On a Mac you want to reach, tick **Server Mode** in its menu and allow Screen
   Recording and Accessibility when macOS asks.

Until releases are signed, each update counts as a new app to macOS: it asks for Screen Recording and
Accessibility again, and your keychain asks once before Convoy can use a saved password.

## Run locally

To build it yourself instead, you need Xcode's Swift toolchain:

```bash
scripts/install.sh
```

That builds `build/Convoy.app` and copies it to `/Applications`. Name other Macs to install there over
SSH as well:

```bash
scripts/install.sh you@other-mac.local
```

On the server Mac, open Convoy, tick **Server Mode**, and allow Screen Recording and Accessibility
when macOS asks.
