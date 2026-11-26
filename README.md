# Lenovo Explorer (WMR) on macOS

The Lenovo Explorer headset is no longer supported (WMR was removed from Windows 11 24H2, and there
is nothing for macOS). This repo brings it back to life on a Mac: a small userspace runtime and
`wmr_desk`, which shows the macOS desktop on one to three large virtual screens around you, with
head tracking and keyboard window tiling.

## Requirements

- Headset plugged in via HDMI + USB 3 (macOS sees it as an `MR` display, 2880×1440 at 90 Hz).
- `brew install hidapi libusb`, Xcode command line tools.
- macOS permissions for the app that launches `wmr_desk`: Screen Recording, Accessibility.

## Usage

```bash
make all
make start      # starts the VR desktop in the background (log: /tmp/wmr_desk.log)
make status     # frames per second, tracking, presence sensor
make stop
```

On start, two virtual screens (1440×900 HiDPI) appear: "WMR Desk", in front of you, becomes the
main display (the Dock, menu bar and windows move there); the second one is to its right. The
headset shows them. On quit, everything goes back to the headset, or to the monitor if there is one.
Putting the headset on recenters the screen in front of you; looking down shows the keyboard through
the cameras.

### With a monitor plugged in

The desktop is where you look: in the headset when it is worn, on the monitor otherwise.

- Headset lying down at launch: nothing moves, the desktop stays on the monitor.
- Picking up the headset turns it on in 5 seconds and brings the windows there.
- Putting it back gives the desktop back to the monitor after 30 seconds (2 minutes if its sensor
  said nothing).
- Each side finds its windows where it left them.

Lying still for 2 minutes, the headset switches off so it does not heat up: no more video signal
(its panel follows it) nor cameras. The desktop stays usable through screen sharing. Picking it up
turns it back on in two seconds, Ctrl+Alt+Cmd+R too. "Switch the headset off until it is picked up"
in the menu turns it off right away; `./build/wmr_desk ctl wake` turns it back on by hand. Off, it
stays lukewarm (the electronics are powered by USB): only unplugging it cools it down completely.
Settings (size, number of screens, layouts, brightness) are remembered from one run to the next.

### The menu: a short press of Ctrl+Alt

It opens where you look and lists the windows (the previous one is preselected, like Cmd+Tab),
apps without a visible window, then all the actions. As soon as you type, it also offers installed
apps that are not running.

- Typing filters the list; ↑ ↓ or the mouse choose; Enter validates; Esc or Ctrl+Alt closes.
- Shift+Enter brings the chosen window in front of you instead of going to it.
- The menu stays open for repeated actions: size, distance, brightness, layout, backdrop.
- It goes in front of floating windows, and the mouse joins it as soon as it moves.
- Opened while looking away from the screens, it takes the closest edge and a message says where.

### The pointer follows the gaze

As soon as the mouse moves, the pointer arrives on the screen (or floating window) you are looking
at. Scrolling or drag-and-drop does not move it. Once there, it leaves by hand without being called
back. Turn it off in the menu: "Pointer follows the gaze".

A floating window in front of a screen can also be joined without looking: the pointer moves onto it
when entering its surface, and goes back to the screen when leaving through its edge. Only in front
of the backdrop, it is joined by looking at it (even with the setting off) or with Ctrl+Alt+Cmd+M.

### Floating windows

Ctrl+Alt+Cmd+F takes the active window out of the screens and hangs it where you look: above, on
the side… Four at most. It stays usable: looking at it and moving the mouse brings the pointer there.

- To move it: look at it, hold Ctrl+Alt and turn your head, it follows; the mouse refines; release
  the pose. From the menu ("Move the floating window I look at"), a press of Ctrl+Alt drops it.
- F again while looking at it puts it back on the screen behind it (or "Put the floating window back
  on a screen" in the menu); while looking elsewhere, F brings it there.
- Shift+↑ / Shift+↓ while looking at it changes its own size.
- "The floating window I look at follows me" in the menu makes it tag along: it stays in a corner
  of the field of view when you turn your head, and you can still look at it straight on. The same
  entry drops it where it is: it stays a floating window.
- The app remembers: its window hangs at the same place at each launch, until you put it back on a
  screen.

### Screens follow you (sofa, swivel chair)

"Screens follow me" in the menu: as soon as you stay a second and a half with no screen in view,
they come back in front of you. Recentering glides, it does not jump.

### Screens stay in place

The headset's two cameras watch the room and remove the gyroscope drift: no need to recenter over
the hours. It needs light; in the dark the heading drifts again, then relocks when light comes back.
Turn it off in the menu: "Drift correction by the cameras".

### Backdrop

By default a dark room. `make scenes` downloads three free 360° photos (polyhaven.com); "Next
backdrop" in the menu switches from one to the next. Any equirectangular photo dropped in the
backdrops folder ("Open the backdrops folder") is added to the list.

### Record what the headset shows

Ctrl+Alt+Cmd+V starts a movie, V again stops it (or "Record what the headset shows" in the menu).
The movie is a flat view of what you look at, without the lens distortion: 1920×1080, 30 frames per
second, H.264, level horizon and smoothed head movements, with the sound the Mac plays and the
microphone, mixed. The microphone is the default macOS input (System Settings > Sound); turn it off
in the menu: "Microphone in the recordings". A red dot in the top right corner reminds you of the
recording; it is not in the movie. Files go to `~/Movies/WMR Desk`. Quitting or sleeping ends the
movie cleanly.

### Direct shortcuts

All with Ctrl+Alt+Cmd. Cmd is the Windows key (or GUI, Super) on a PC keyboard; Alt is the key
macOS calls Option.

| Key | Action |
|---|---|
| R | Recenter the screens in front of you |
| M | Bring the pointer where you look |
| ← / → | Active window on the left / right half; a second time: neighbouring screen |
| ↑ / ↓ | Active window full screen / centred |
| G | Bring the active window to the screen you look at |
| F | Hang the active window where you look, off the screens |
| S | Send the active window to the next screen |
| T | Automatic layout of the screen: free, master + stack, grid, one at a time |
| 1 / 2 / 3 | Number of virtual screens (centre, then right, then left) |
| Z / X | Larger / smaller text (desktop size) |
| Shift+↑ / Shift+↓ | Larger / smaller screens |
| Shift+← / Shift+→ | Screens closer / farther |
| B / N | Brighter / dimmer image |
| C | Curved / flat |
| P | Cameras: under the screens (keyboard), everywhere, off |
| V | Start / stop the video recording |
| H | Show the shortcuts |
| Q | Quit |

The same actions are in the `VR` menu of the menu bar and on the command line:
`./build/wmr_desk ctl recenter`, or `ctl menu` for the menu. Full list: `./build/wmr_desk --help`.

### Stream Deck

`make buttons` writes to `~/Applications/WMRDesk Buttons` a small app per command (menu, recenter,
hang, next screen, backdrop, layout, standby, wake) and its key image. In the Stream Deck app:
"System > Open" action on a key, choose the app, then its image.

## Auto-start

```bash
make install-agent      # make uninstall-agent to revert
make check-agent        # are the two permissions granted?
```

The app is copied to `~/Applications/WMRDesk.app` and launched at login as soon as the headset is
plugged in (log: `~/Library/Logs/wmr_desk.log`). It has its own identity: grant it **Screen
Recording** and **Accessibility** in System Settings > Privacy & Security (macOS offers it at install
time). `make restart-agent` hands over to the agent without logging out. After Ctrl+Alt+Cmd+Q, the
agent does not relaunch anything: `open ~/Applications/WMRDesk.app`.

Signed ad hoc, the app loses these permissions at every rebuild. To keep them, sign it with a
developer identity: `make install-agent SIGN_ID="Apple Development: …"`. A line
`SIGN_ID := Apple Development: …` in a `.signing.mk` file makes this choice permanent.

## Limitations

- 3DOF tracking (rotation only). Drift correction assumes a still and fairly distant room: worn on
  the head, it has caught a real drift, but its errors were not measured. In doubt, Ctrl+Alt+Cmd+R
  recenters.
- 34 to 45 ms between rendering and the panel, imposed by macOS and compensated by prediction: if
  the screen lags or bounces when the head moves, adjust with `./build/wmr_desk ctl predict+` or
  `predict-`.
- If `wmr_desk` is killed while the headset is off, the headset stays off: relaunching it
  (`make start`, or the agent does it) turns it back on.
- The lock screen and login window escape the VR render: locked session, macOS no longer shows
  anything from `wmr_desk`. Their legibility in the headset was not verified.
- If the pointer misbehaves, `./build/wmr_desk ctl cursor:captured` falls back to the one from the
  screen capture.
