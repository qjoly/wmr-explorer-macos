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
  <img alt="License: MIT" src="https://img.shields.io/badge/license-MIT-22C55E">
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#use-it">Use it</a> ·
  <a href="#shortcuts">Shortcuts</a> ·
  <a href="#commands">Commands</a> ·
  <a href="#troubleshooting">Troubleshooting</a>
</p>

---

## Install

You need a Lenovo Explorer plugged in through HDMI and USB 3, an Apple Silicon Mac with macOS 27 or
later, and [Homebrew](https://brew.sh).

```bash
brew install --cask qjoly/tap/wmr-desk
wmr_desk --install-agent
```

The first command installs the app. The second starts it now and at every login, as soon as the
headset is plugged in.

macOS then asks for two permissions: grant **Screen Recording** and **Accessibility** to **WMRDesk**
in **System Settings > Privacy & Security**. The desktop appears in the headset within 15 seconds.

## Use it

1. Put the headset on. The screens recenter in front of you.
2. Tap <kbd>Ctrl</kbd>+<kbd>Alt</kbd>. A menu lists your windows, your apps and every action: type to
   filter, <kbd>Enter</kbd> to choose.
3. Look down to see your keyboard through the headset cameras.

| To | Do this |
|---|---|
| Switch window or launch an app | Tap <kbd>Ctrl</kbd>+<kbd>Alt</kbd>, type its name, <kbd>Enter</kbd> |
| Bring a window in front of you | In the menu, <kbd>Shift</kbd>+<kbd>Enter</kbd> |
| Move the pointer to another screen | Look at that screen and move the mouse |
| Hang a window anywhere in space | Look there, press <kbd>Ctrl</kbd>+<kbd>Alt</kbd>+<kbd>Cmd</kbd>+<kbd>F</kbd> |
| Move a hanging window | Look at it, hold <kbd>Ctrl</kbd>+<kbd>Alt</kbd>, turn your head, release |
| Put it back on a screen | Look at it, choose **Put the floating window back on a screen** in the menu |
| Record what you see | <kbd>Ctrl</kbd>+<kbd>Alt</kbd>+<kbd>Cmd</kbd>+<kbd>V</kbd>, and again to stop. Movies go to `~/Movies/WMR Desk` |
| Switch the headset off | Put it down: it sleeps after 2 minutes and wakes when you pick it up |

With a monitor plugged in, the desktop is where you look: in the headset while you wear it, back on
the monitor 30 seconds after you put it down. Each side finds its windows where it left them.

## Shortcuts

All with <kbd>Ctrl</kbd>+<kbd>Alt</kbd>+<kbd>Cmd</kbd>. On a PC keyboard, Cmd is the Windows key and Alt
is the key macOS calls Option. Every action is also in the menu.

| Key | Action |
|---|---|
| <kbd>R</kbd> | Recenter the screens in front of you |
| <kbd>M</kbd> | Bring the pointer where you look |
| <kbd>←</kbd> <kbd>→</kbd> | Active window on the left or right half; a second press sends it to the neighbouring screen |
| <kbd>↑</kbd> <kbd>↓</kbd> | Active window full screen, or centred |
| <kbd>G</kbd> | Bring the active window to the screen you look at |
| <kbd>S</kbd> | Send the active window to the next screen |
| <kbd>F</kbd> | Hang the active window where you look |
| <kbd>T</kbd> | Next tiling layout: free, master and stack, grid, one at a time |
| <kbd>1</kbd> <kbd>2</kbd> <kbd>3</kbd> | Number of screens |
| <kbd>Z</kbd> <kbd>X</kbd> | Bigger or smaller text |
| <kbd>Shift</kbd>+<kbd>↑</kbd> <kbd>↓</kbd> | Bigger or smaller screens |
| <kbd>Shift</kbd>+<kbd>←</kbd> <kbd>→</kbd> | Screens closer or farther |
| <kbd>B</kbd> <kbd>N</kbd> | Brighter or dimmer |
| <kbd>C</kbd> | Curved or flat screens |
| <kbd>P</kbd> | Cameras: under the screens, everywhere, off |
| <kbd>V</kbd> | Start or stop a recording |
| <kbd>H</kbd> | Show the shortcuts |
| <kbd>Q</kbd> | Quit |

## Commands

| Command | Effect |
|---|---|
| `wmr_desk --install-agent` | Starts WMR Desk now and at every login |
| `wmr_desk ctl status` | Prints its state: frames per second, tracking, standby |
| `wmr_desk ctl quit` | Stops it until the next login |
| `wmr_desk ctl recenter` | Runs an action of the menu; `wmr_desk --help` lists them all |
| `brew upgrade --cask wmr-desk` | Updates it. macOS asks for the two permissions again |
| `brew uninstall --cask wmr-desk` | Removes the app and its login agent |

## Troubleshooting

The log is in `~/Library/Logs/wmr_desk.log`.

| Symptom | Fix |
|---|---|
| Nothing in the headset | Check both permissions in **System Settings > Privacy & Security**, then the video cable: the log says `headset display not found` when macOS does not see it |
| The screens are no longer in front of you | <kbd>Ctrl</kbd>+<kbd>Alt</kbd>+<kbd>Cmd</kbd>+<kbd>R</kbd>. In the dark, the cameras cannot hold the heading |
| The screens lag or bounce when the head moves | `wmr_desk ctl predict+` or `wmr_desk ctl predict-` |
| The pointer misbehaves | `wmr_desk ctl cursor:captured` |
| The permissions are asked again | Expected after each update: grant them again |

---

Building from source, tests and packaging: see [DEVELOPMENT.md](DEVELOPMENT.md).

Released under the [MIT license](LICENSE). Work by others is listed in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
