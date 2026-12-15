# fastdesk

Fixed-resolution, low-latency remote desktop between two Macs on the same network.

No account, no cloud, no installer. Use it as an app (`fastdesk.app`: a menu bar item to share a Mac,
a window to connect to one) or as a command (`fastdesk host` on the Mac you want to control,
`fastdesk connect` on the Mac you sit at). Both are the same program.

It exists because macOS Screen Sharing gives a choice between Standard mode (keeps your real
resolution, slow) and High Performance mode (fast, but replaces your display with a virtual one
capped at 4K and picks the resolution for you). fastdesk shows the real screen at a size you fix,
at 60 fps.

## Features

**Picture**
- The host's real display at its own resolution, 60 fps, any size and shape (ultrawide included)
- Hardware HEVC encode and decode; a frame takes about 17 ms to encode on an M1 Max
- No buffering anywhere: a frame that cannot be sent in time is skipped, so delay never builds up
- A still screen costs nothing; a normal desktop uses 1-5 Mbit/s
- Large frames (switching between full-screen apps) are sent coarse first and sharpened right after
- Choice of display when the host has several

**Input**
- Mouse, scroll and keyboard forwarded; the pointer is drawn locally, so it moves without delay
- Pointer shape follows the host (arrow, text beam, resize...)
- System shortcuts such as Cmd+Tab and Cmd+Space go to the host while the window has focus,
  switchable with a hotkey
- Ctrl+Left / Ctrl+Right stay local, to switch Spaces on the Mac you sit at
- Keys and buttons are released on the host when the window loses focus or the link drops
- Text clipboard in both directions

**App**
- One app for both roles: share this Mac, or connect to another
- Menu bar item on the shared Mac: on/off, display, key, start at login, who is connected
- Shared Macs on the network are found automatically and listed by name
- Window or full screen; reconnects by itself after a drop
- Signed and notarized

**Command line**
- The same program as `fastdesk host` and `fastdesk connect`, for scripts and for people who prefer a terminal
- `--stats` on both sides, with a counter for every place a frame can be lost
- `linktest` to measure how a link handles sudden large messages

**Security**
- One TCP connection, encrypted and authenticated with a pre-shared key (TLS-PSK); no certificates
- Key generated on first run, stored with owner-only permissions
- Nothing leaves the local network; no account, no relay server

## Requirements

- Two Apple silicon Macs. Built for macOS 14 or later; tested on macOS 26 only.
- Both on the same network. A cable is strongly preferred; see [Network](#network).

## Install

From the [releases page](https://github.com/ruleking/fastdesk/releases), on both Macs:

- **App:** download `fastdesk-app.zip`, unzip, move `fastdesk.app` to Applications, open it.
- **Command line:**

      curl -L -o fastdesk.tar.gz https://github.com/ruleking/fastdesk/releases/latest/download/fastdesk-macos-arm64.tar.gz
      tar xzf fastdesk.tar.gz
      cd fastdesk

Release builds are signed and notarized, so macOS opens them with its normal question.

Or build it yourself: `swift build -c release` for the command, `./make-app.sh` for the app.

## The app

**On the Mac you want to control:** open fastdesk, click its menu bar icon, choose **Share This Mac**.
macOS asks for **Screen & System Audio Recording** and **Accessibility** for fastdesk; allow both,
then quit and reopen it. **Copy Key** puts the key on the clipboard. **Start at Login** keeps it shared
after a restart (the app has to be in the Applications folder for that).

**On the Mac you sit at:** open fastdesk. Shared Macs on the network are listed under **Mac**; pick
one, or type an address. Paste the key the first time; it is remembered. Click **Connect**.
macOS asks once whether fastdesk may find devices on the local network: allow it.

The app and the command share the key file and work with each other in any combination.

An app you build with plain `./make-app.sh` has an ad-hoc signature, which changes with every build,
so macOS asks for the permissions again after each update. Signing with your own certificate keeps
them, and with a Developer ID the script notarizes too; see the top of `make-app.sh`.

## Setup for the command (once)

1. On the Mac you want to control, open Terminal (not ssh) and run `./fastdesk host`.
   macOS asks for two permissions for Terminal, under System Settings > Privacy & Security:
   **Screen & System Audio Recording** and **Accessibility**. Allow both and start it again.
   It prints a key.
2. On the Mac you sit at: `./fastdesk connect <ip of the other Mac> --key <key>`.
   The key is saved in `~/.fastdesk/key`; afterwards `./fastdesk connect <ip>` is enough.
3. Optional, same Mac: allow your terminal app under Accessibility, so system shortcuts such as
   Cmd+Tab and Cmd+Space go to the remote Mac while the fastdesk window has focus.

macOS lists the permission under the app that started fastdesk (Terminal), not under "fastdesk".

To start the host at login, add `fastdesk-host.command` to System Settings > General > Login Items.

## Use

    fastdesk host [--size WxH] [--fps 60] [--mbps 150] [--burst-kb 200] [--display N] [--port 7878]
                  [--open] [--video-cursor] [--no-low-latency] [--no-advertise] [--stats] [--linktest]
    fastdesk connect <ip> [--key KEY] [--fullscreen] [--no-grab] [--port 7878] [--stats]

Keys go to the remote Mac only while the fastdesk window has focus. Click another window to type
locally.

| Keys | Does |
|---|---|
| Ctrl+Option+Cmd+F | Fullscreen (1:1 pixels when the screen matches `--size`) |
| Ctrl+Option+Cmd+G | System shortcuts go to the remote Mac or stay local |
| Ctrl+Option+Cmd+Q | Quit |
| Ctrl+Left / Ctrl+Right | Always stay local, to switch Spaces on the Mac you sit at |

Text you copy on one Mac can be pasted on the other (plain text, up to 1 MB).

### Host options

| Option | Meaning |
|---|---|
| `--size WxH` | Size of the picture that is sent. Default: the display's own pixel size. |
| `--display N` | Which display to share; the host lists them at start. Default: the main one. |
| `--mbps N` | Bit budget for bursts. See [Encoder settings](#encoder-settings). |
| `--burst-kb N` | Largest frame sent as is. See [Burst cap](#burst-cap). 0 turns it off. |
| `--no-advertise` | Do not announce this Mac on the network (the app lists announced Macs). |
| `--linktest` | Also answer `fastdesk linktest`. See [Network](#network). |
| `--open` | No key. Anyone who can reach the port can view and control this Mac. |
| `--video-cursor` | Draw the pointer into the video instead of sending its shape. |
| `--no-low-latency` | Use the encoder's default rate control. Adds about 60 ms of delay. |
| `--stats` | Print numbers every 2 s and write them to `~/.fastdesk/host.log`. |

## How it works

```
 host Mac                                              client Mac
 ┌──────────────────────────────────────────┐          ┌───────────────────────────────────┐
 │ ScreenCaptureKit ─▶ HEVC hardware encoder ├── TLS ──▶ hardware decoder ─▶ one window     │
 │ CGEvent injection ◀──────────────────────┤◀── TCP ──┤ mouse, keyboard                    │
 │ pointer shape, clipboard ────────────────▶│◀────────▶│ local pointer, clipboard           │
 └──────────────────────────────────────────┘          └───────────────────────────────────┘
```

**Picture.** The host captures one display with ScreenCaptureKit at the fixed size, as 4:2:0
video frames, and only when something on screen changes. Each frame goes straight into the
hardware HEVC encoder (VideoToolbox) with frame reordering off, so one frame in gives one frame
out. The client wraps each frame in a sample buffer marked "display immediately" and hands it to
`AVSampleBufferDisplayLayer`, which decodes on hardware and shows it. There is no buffer on either
side: a frame that cannot be sent in time is skipped, never queued, so delay cannot build up.

**A still screen** produces no frames. The host re-sends the last frame twice after the screen
goes quiet, which lets the encoder sharpen it, and sends a keyframe when a client connects.

**Pointer.** The pointer you see is the client Mac's own, so it moves with no delay at all. The
host leaves the pointer out of the video and sends only its shape (arrow, text beam, resize...)
when it changes: about 1.5 KB the first time a shape is seen, 8 bytes after that.

**Input.** The client sends mouse positions as fractions of the picture, plus buttons, scroll and
key codes. The host turns them into system events with `CGEvent`. If the host falls behind on
pointer moves it keeps only the newest. When the client loses focus or disconnects, every key and
button it was holding is released, so nothing sticks.

**System shortcuts.** Cmd+Tab and friends never reach an ordinary window. With Accessibility
permission the client installs an event tap that catches them while its window has focus and
sends them to the host instead.

**Transport.** One TCP connection with TLS, keyed by a pre-shared key (TLS-PSK): the key both
authenticates and encrypts, and there are no certificates. Messages are length-prefixed. Nagle's
algorithm and delayed acknowledgements are both off.

**Threads.** On the host, capture and encoding run on one queue, connection bookkeeping on a
second, and input injection on a third, so a busy encoder never delays a key press and a slow
input event never makes the link look full. On the client, receiving and decoding run off the UI
thread.

### Encoder settings

Measured on an M1 Max at 3440x1440 and 60 fps, with the whole screen changing every 2 seconds:

| Rate control | Budget | Frames skipped of 120 | Encode delay |
|---|---|---|---|
| Low-latency | 40 Mbit/s | 35-60 | 17 ms |
| Default | 40 Mbit/s | 0 | 60 ms, constant |
| Low-latency (default here) | 150 Mbit/s | 0 | 17 ms |

The encoder's low-latency mode skips frames after a big change when the budget is too small,
which looks like a freeze. Its default mode never skips but holds frames back. So fastdesk uses
low-latency mode with a budget large enough that it never has to skip. The budget is a ceiling
for bursts: an ordinary desktop uses 1-5 Mbit/s.

### Burst cap

Switching between two full-screen apps changes every pixel at once, and the encoder answers with one
very large frame: 300-500 KB on a real desktop, against 2-4 KB for a normal frame. That frame takes
long to cross the link and everything behind it waits. So a frame over `--burst-kb` (default 200) is
not sent. The same picture is encoded again as a coarse keyframe, about a third of the size, and the
quality limit is lifted in two steps over the next quarter second. The switch shows up sooner and
slightly soft, then sharpens. `--stats` counts these as "capped".

### Network

- Wired gigabit is what this was tuned on: about 1 ms, no spikes.
- On WiFi it works, but latency spikes show as hitches. Lower the budget, e.g. `--mbps 40`.
- Known limit: a large frame has been seen to take a few hundred ms to cross a clean gigabit link,
  far longer than its size explains. `--stats` shows it as a high "send wait". The burst cap makes
  such frames smaller; the cause is not found yet.
- To measure a link: start the host with `--linktest`, then run `fastdesk linktest <ip>` on the other
  Mac. It times a sudden 100, 500 and 1500 KB message in the middle of a stream of tiny ones, over
  TLS, plain TCP and UDP.

### Reading `--stats`

    sent 114 (0.8 Mbit/s, biggest 4 KB) | captured 114, incomplete 0, late 0, link-dropped 0,
    encoder-skipped 0 | encode avg 15.2 max 24.6 ms | send wait max 17 ms, queue max 1 |
    input max 0.3 ms, backlog 1

| Field | Meaning |
|---|---|
| sent / captured | Frames sent to the client, of frames the screen produced, per 2 s |
| late | Skipped because capture delivered them more than 40 ms old |
| link-dropped | Skipped because earlier frames were still waiting to be sent |
| encoder-skipped | Skipped by the encoder itself (budget too small) |
| send wait | Longest time the network took to accept one message |
| input max, backlog | Slowest single input event, and how many were waiting |

## Limits

- The host runs in the logged-in session. It cannot show the login screen or a locked screen.
- It shares a real display. It does not create a virtual one, so the picture has the shape of
  the host's screen.
- No audio or file transfer. Clipboard is text only.
- One client at a time; a new one replaces the old.
- The key in `~/.fastdesk/key` is all that protects the host. Keep it private, and do not expose
  the port to the internet.

## Development

Source is in `Sources/fastdesk`: `main.swift` (arguments), `Proto.swift` (messages, framing, TLS,
key file), `Host.swift`, `Client.swift`, `AppUI.swift` (menu bar item and connect window),
`LinkTest.swift`. `tools/icon.swift` draws the icon.

`fastdesk host --test-pattern` sends a moving bar instead of the screen and ignores input, which
tests the whole pipeline without any permissions. `FASTDESK_NOISE` in the
environment changes the picture: `burst` adds full-screen noise every 2 seconds (worst case for the
encoder), `ui` jumps between two desktop-like images every 2 seconds (what switching apps looks like).
