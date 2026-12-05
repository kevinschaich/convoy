[![Convoy by kevinschaich](https://kevinschaich.com/og/convoy.png)](https://kevinschaich.com/project/convoy/)

# Convoy

Native Mac-to-Mac screen sharing in 5K, 120 Hz, 10-bit HDR.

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

Know before you use it:

- **There is no password or encryption.** Any Mac that can reach a server on the network can see and
  control it. Use it only on networks you trust.
- A server with no monitor attached gets a display made for the viewer, through a macOS interface
  Apple does not document, so a future macOS may change it.

## Run locally

Needs two Apple silicon Macs on macOS 15 or later, and Xcode's Swift toolchain to build.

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
