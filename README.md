# fastdesk

Fixed-resolution, low-latency remote desktop between two Macs on the same network.
One binary. `host` runs on the Mac you control, `connect` on the Mac you sit at.

Screen is captured at a fixed size (default 3440x1440, 60 fps), encoded as HEVC on the
hardware encoder, sent over an encrypted TCP link, decoded on hardware and shown in one window.
Mouse and keyboard go the other way.

## Build

    swift build -c release
    cp .build/release/fastdesk bin/fastdesk

## Setup (once)

1. Copy `bin/fastdesk` to the Mac you want to control.
2. There, in Terminal (not over ssh): `./fastdesk host`
   - Allow Terminal under System Settings > Privacy & Security > Screen & System Audio Recording
     and > Accessibility. Start it again.
   - It prints a key.
3. On the Mac you sit at: `bin/fastdesk connect <ip> --key <key>`
   - The key is remembered in `~/.fastdesk/key`; later just `bin/fastdesk connect <ip>`.
   - To send Cmd+Tab, Cmd+Space and other system shortcuts to the remote Mac, allow your
     terminal app under Accessibility here too. Without it they stay local.

## Use

    fastdesk host [--size 3440x1440] [--fps 60] [--mbps 150] [--display N] [--port 7878] [--open] [--video-cursor] [--stats]
    fastdesk connect <ip> [--key KEY] [--fullscreen] [--no-grab] [--port 7878] [--stats]

The pointer you see is the local one, so it moves with no delay; the host only sends its shape.
`--video-cursor` on the host draws the pointer into the video instead.

Text you copy on one Mac can be pasted on the other (plain text, up to 1 MB).

Ctrl+Left / Ctrl+Right stay on the Mac you sit at, to switch Spaces there.

`--mbps` is the bit budget for bursts (default 150). A normal desktop uses 1-5 Mbit/s; the budget only
matters when the whole screen changes. Too low and the encoder skips frames after such a change, which
shows as a freeze. Lower it on WiFi.

`--stats` on the host also writes its lines to `~/.fastdesk/host.log`.

`--open` on the host drops the key. Anyone who can reach the port can then view and control that Mac.

`fastdesk-host.command` starts the host in Terminal; add it to Login Items to start it at login.

Client hotkeys, Ctrl+Option+Cmd plus:

- `F` fullscreen (1:1 pixels on a 3440x1440 screen)
- `G` system shortcuts go local or remote
- `Q` quit

Keys go to the remote Mac only while the fastdesk window has focus. Click another window to type locally.

## Limits

- The host runs in the logged-in session. It cannot show the login screen or a locked screen.
- No audio or file transfer. Clipboard is text only.
- One client at a time; a new one replaces the old.
- `--test-pattern` on the host sends a moving bar instead of the screen and ignores input, to test the link.
