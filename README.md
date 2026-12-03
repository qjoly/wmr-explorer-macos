<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/logo-dark.svg">
    <img src="assets/logo-light.svg" alt="WMR Desk" width="380">
  </picture>
</p>

<p align="center">
  <b>Your Mac desktop on large virtual screens, inside a Lenovo Explorer headset.</b><br>
  Head-tracked at 90 frames per second, driven from the keyboard.
</p>

<p align="center">
  <img alt="macOS 27 or later" src="https://img.shields.io/badge/macOS-27%2B-111827?logo=apple&logoColor=white">
  <img alt="Apple Silicon" src="https://img.shields.io/badge/Apple%20Silicon-arm64-4F6BFF">
  <img alt="Headset: Lenovo Explorer" src="https://img.shields.io/badge/headset-Lenovo%20Explorer-35D6FF">
</p>

<p align="center">
  <a href="#quick-start">Quick start</a> ·
  <a href="#everyday-use">Everyday use</a> ·
  <a href="#shortcuts">Shortcuts</a> ·
  <a href="#install-on-another-mac">Another Mac</a> ·
  <a href="#troubleshooting">Troubleshooting</a>
</p>

---

The Lenovo Explorer lost its last support when Windows 11 24H2 dropped Windows Mixed Reality, and
it never had any on macOS. This repository gives it a second life as a workspace: a small userspace
runtime reads the headset, and `wmr_desk` shows the macOS desktop on virtual screens around you.

- 🖥️ **Screens around you.** One to three virtual displays, curved or flat, sized from the keyboard.
- 🧭 **They stay where you put them.** Head rotation is tracked, and the headset cameras cancel the drift.
- ⌨️ **A menu under two keys.** Tap <kbd>Ctrl</kbd>+<kbd>Alt</kbd> to switch windows, launch apps or run any action.
- 🪟 **Floating windows.** Hang a window anywhere in space, carry it with your head, or let it follow you.
- 🎯 **A pointer that goes where you look.**
- 👀 **Your keyboard in sight.** Look down to see the desk through the headset cameras.
- 🎬 **Recording.** A flat 1080p movie of what you see, with the sound of the Mac.
- 💤 **Standby.** The headset switches off when you put it down, and a monitor takes the desktop back.

Tested on a Mac mini M4 with macOS 27.2.

## Requirements

- A Lenovo Explorer plugged in through HDMI and USB 3. macOS lists it as an `MR` display, 2880×1440 at 90 Hz.
- An Apple Silicon Mac with macOS 27 or later.
- To build: the Xcode command line tools, and Homebrew with `hidapi` and `libusb`.
- Two macOS permissions, **Screen Recording** and **Accessibility**, for the app that launches `wmr_desk`.

## Quick start

> [!IMPORTANT]
> The first start asks for two macOS permissions, **Screen Recording** and **Accessibility**, for the
> terminal you use. Grant both in **System Settings > Privacy & Security**, then run `make start` again.

1. Install what the build needs.

   ```bash
   xcode-select --install
   brew install hidapi libusb
   ```

2. Build, then run the offline tests. The run ends with `all good`.

   ```bash
   make all test
   ```

3. Start the VR desktop.

   ```bash
   make start
   ```

   Two virtual screens appear. The one named **WMR Desk** becomes the main display: the Dock, the menu
   bar and your windows move to it, and the headset shows them. `make status` reports an `fps` close
   to 90. With a monitor plugged in and the headset lying still, the desktop stays on the monitor
   until you pick the headset up.

4. Put the headset on. The screens recenter in front of you. Tap <kbd>Ctrl</kbd>+<kbd>Alt</kbd> for the menu.

5. Stop it. The desktop goes back to the monitor, or to the headset panel when there is none.

   ```bash
   make stop
   ```

The log is in `/tmp/wmr_desk.log`. Settings (size, number of screens, layouts, brightness) are kept
from one run to the next.

## Everyday use

### The menu

Tap <kbd>Ctrl</kbd>+<kbd>Alt</kbd>. The menu opens where you look and lists your windows (the previous
one is preselected, as with Cmd+Tab), the apps without a visible window, then every action. Start
typing and it also offers the installed apps that are not running.

| Key | Effect |
|---|---|
| Any text | Filters the list |
| <kbd>↑</kbd> <kbd>↓</kbd> or the mouse | Chooses a row |
| <kbd>Enter</kbd> | Goes to the window, or runs the action |
| <kbd>Shift</kbd>+<kbd>Enter</kbd> | Brings the window in front of you |
| <kbd>Esc</kbd> or <kbd>Ctrl</kbd>+<kbd>Alt</kbd> | Closes the menu |

The menu stays open for what you repeat: size, distance, brightness, layout, backdrop. It shows in
front of floating windows, and the mouse joins it as soon as it moves.

### Floating windows

A floating window leaves the screens and hangs where you choose: above them, on the side. Four at most.

| To | Do this |
|---|---|
| Hang the active window | Look where you want it, press <kbd>Ctrl</kbd>+<kbd>Alt</kbd>+<kbd>Cmd</kbd>+<kbd>F</kbd> |
| Move it | Look at it, hold <kbd>Ctrl</kbd>+<kbd>Alt</kbd>, turn your head. The mouse refines. Release to drop it |
| Resize it | Look at it, press <kbd>Ctrl</kbd>+<kbd>Alt</kbd>+<kbd>Cmd</kbd>+<kbd>Shift</kbd>+<kbd>↑</kbd> or <kbd>↓</kbd> |
| Put it back on a screen | Look at it, choose **Put the floating window back on a screen** in the menu. <kbd>F</kbd> again does the same when it is the active window |
| Make it follow you | Look at it, choose **The floating window I look at follows me** in the menu |

An app remembers where its window hung: it floats there again at each launch, until you put it back
on a screen.

### The pointer

Move the mouse and the pointer arrives on the screen, or the floating window, you are looking at.
Once there, it leaves by hand without being called back. Scrolling and dragging never move it.
**Pointer follows the gaze** in the menu turns this off.

A floating window in front of a screen needs no look: the pointer moves onto it when it enters its
surface, and returns to the screen when it leaves through an edge. A floating window with no screen
behind it is reached by looking at it, or with <kbd>Ctrl</kbd>+<kbd>Alt</kbd>+<kbd>Cmd</kbd>+<kbd>M</kbd>.

### The screens

- **They stay in place.** The two headset cameras watch the room and remove the gyroscope drift.
  This needs light: in the dark the heading drifts, then locks again when the light returns.
  **Drift correction by the cameras** in the menu turns it off.
- **They can follow you.** With **Screens follow me** on, a second and a half without any screen in
  view brings them back in front of you. Useful on a sofa or a swivel chair.
- **Backdrop.** A dark room by default. `make scenes` downloads three free 360° photos from
  polyhaven.com, and **Next backdrop** cycles through them. Any equirectangular photo dropped in the
  folder that **Open the backdrops folder** shows joins the list.

Number, size, distance, curve and brightness are in the [shortcuts](#shortcuts).

### Recording

<kbd>Ctrl</kbd>+<kbd>Alt</kbd>+<kbd>Cmd</kbd>+<kbd>V</kbd> starts a movie, and stops it. The movie is a
flat view of what you look at, without the lens distortion: 1920×1080, 30 frames per second, H.264,
level horizon, smoothed head movements, with the sound the Mac plays. A red dot at the top right of
the view reminds you that it is recording; the dot is not in the movie. Movies go to
`~/Movies/WMR Desk`. Quitting or standby ends the movie cleanly.

> [!NOTE]
> The default macOS input is mixed in as well (**Microphone in the recordings** in the menu turns it
> off). This part has not been verified on the headset yet.

### Standby, and a monitor on the desk

Left lying still for 2 minutes, the headset switches off so that it stops heating: no video signal,
no cameras. Picking it up switches it back on in a few seconds, and so does
<kbd>Ctrl</kbd>+<kbd>Alt</kbd>+<kbd>Cmd</kbd>+<kbd>R</kbd>. **Switch the headset off until it is picked
up** in the menu does it at once. Off, it stays lukewarm, since USB still powers it: only unplugging
it cools it down completely.

With a monitor plugged in, the desktop is where you look:

- Pick the headset up: it switches on in about 5 seconds and the windows move into it.
- Put it down: the monitor takes the desktop back after 30 seconds, or 2 minutes when the presence
  sensor has not reported anything.
- Each side finds its windows where it left them.

### Stream Deck

`make buttons` writes one small app per command, with its key image, to `~/Applications/WMRDesk Buttons`:
menu, recenter, float, next screen, backdrop, layout, standby, wake. In the Stream Deck app, add a
**System > Open** action to a key, choose the app, then its image.

## Shortcuts

All with <kbd>Ctrl</kbd>+<kbd>Alt</kbd>+<kbd>Cmd</kbd>. On a PC keyboard, Cmd is the Windows key and Alt
is the key macOS calls Option.

| Key | Action |
|---|---|
| <kbd>R</kbd> | Recenter the screens in front of you |
| <kbd>M</kbd> | Bring the pointer where you look |
| <kbd>←</kbd> <kbd>→</kbd> | Active window on the left or right half; a second press sends it to the neighbouring screen |
| <kbd>↑</kbd> <kbd>↓</kbd> | Active window full screen, or centred |
| <kbd>G</kbd> | Bring the active window to the screen you look at |
| <kbd>S</kbd> | Send the active window to the next screen |
| <kbd>F</kbd> | Float the active window where you look; again while looking at it, put it back |
| <kbd>T</kbd> | Next tiling layout: free, master and stack, grid, one at a time |
| <kbd>1</kbd> <kbd>2</kbd> <kbd>3</kbd> | Number of screens: centre, then right, then left |
| <kbd>Z</kbd> <kbd>X</kbd> | Bigger or smaller text (desktop size) |
| <kbd>Shift</kbd>+<kbd>↑</kbd> <kbd>↓</kbd> | Bigger or smaller screens |
| <kbd>Shift</kbd>+<kbd>←</kbd> <kbd>→</kbd> | Screens closer or farther |
| <kbd>B</kbd> <kbd>N</kbd> | Brighter or dimmer |
| <kbd>C</kbd> | Curved or flat screens |
| <kbd>P</kbd> | Cameras: under the screens (keyboard), everywhere, off |
| <kbd>V</kbd> | Start or stop a recording |
| <kbd>H</kbd> | Show the shortcuts |
| <kbd>Q</kbd> | Quit |

Every action is also in the menu, in the `VR` menu of the menu bar, and on the command line:

```bash
./build/wmr_desk ctl recenter
./build/wmr_desk --help
```

## Start at login

```bash
make install-agent
```

This copies the app to `~/Applications/WMRDesk.app` and starts it at each login, as soon as the
headset is plugged in. The app has its own identity: macOS asks for **Screen Recording** and
**Accessibility** again, for **WMRDesk** this time.

| Command | Effect |
|---|---|
| `make check-agent` | Tells whether the two permissions are granted |
| `make restart-agent` | Hands a desktop started by hand over to the agent |
| `make uninstall-agent` | Removes the agent |

The agent's log is in `~/Library/Logs/wmr_desk.log`. After <kbd>Ctrl</kbd>+<kbd>Alt</kbd>+<kbd>Cmd</kbd>+<kbd>Q</kbd>
the agent starts nothing by itself: run `open ~/Applications/WMRDesk.app`.

Signed ad hoc, the app loses its two permissions at every rebuild. To keep them, sign it with a
developer identity: write `SIGN_ID := Apple Development: …` in a `.signing.mk` file.

## Install on another Mac

The other Mac needs neither Homebrew nor a compiler: the app carries `hidapi` and `libusb`.
It must be an Apple Silicon Mac with macOS 27 or later.

1. On this Mac, build the archive.

   ```bash
   make dist
   ```

   This writes `build/WMRDesk.zip`.

2. Copy the archive to the other Mac, unzip it, and run the installer from the folder that holds
   the archive.

   ```bash
   unzip WMRDesk.zip && sh WMRDesk/install.sh
   ```

   It ends with `WMR Desk is installed.` Everything goes into your home folder, without `sudo`.

3. Grant **Screen Recording** and **Accessibility** to **WMRDesk** when macOS asks. This step may
   require an administrator password.

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `headset display not found: check the HDMI cable` | macOS does not see the headset panel | Plug the video cable in again, then `make start` |
| `Screen Recording permission is missing` | The permission is not granted to the app that launches `wmr_desk` | Grant it in **System Settings > Privacy & Security**, then start again |
| `wmr_desk is already running` | Another instance holds the headset | `make stop`, then start again |
| The screens lag or bounce when the head moves | The motion prediction is off | `./build/wmr_desk ctl predict+` or `predict-` |
| The screens are no longer in front of you | Heading drift, in the dark for instance | <kbd>Ctrl</kbd>+<kbd>Alt</kbd>+<kbd>Cmd</kbd>+<kbd>R</kbd> |
| The headset stays dark after `wmr_desk` was killed | It was in standby when the process died | Start `wmr_desk` again |
| The pointer misbehaves | The renderer draws the pointer itself | `./build/wmr_desk ctl cursor:captured` falls back to the pointer of the screen capture |

## How it works

| Folder | Content |
|---|---|
| `runtime/` | Userspace driver: IMU and presence sensor over HID, tracking cameras over USB, factory calibration, orientation fusion, visual compass |
| `apps/desk/` | `wmr_desk`: virtual displays, screen capture, lens-correct Metal renderer, menu, window management, recorder |
| `apps/` | Pose tools and offline tests |
| `legacy/` | Earlier experiments, not maintained |

Limits to know:

- Tracking is rotation only (3DOF): leaning does not move the view.
- macOS imposes 34 to 45 ms between rendering and the panel. Prediction compensates for it.
- Drift correction assumes a still and fairly distant room. Its errors with the headset worn were
  not measured.
- The lock screen and the login window are not rendered in VR. How readable they are in the headset
  was not checked.

`make test` runs the offline tests. `make test-render` checks the renderer against an independent
projection, with the headset plugged in and `wmr_desk` stopped.
