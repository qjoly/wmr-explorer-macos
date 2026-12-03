# Development

For maintainers: building from source, tests, packaging and releasing. Users only need the
[README](README.md).

## Build and run from the tree

Requirements: the Xcode command line tools, and Homebrew with `hidapi` and `libusb`.

```bash
brew install hidapi libusb
make all test       # the run ends with "all good"
make start          # VR desktop in the background, log in /tmp/wmr_desk.log
make status
make stop
```

Run from a terminal, `wmr_desk` uses the Screen Recording and Accessibility permissions of that
terminal. Only one process can hold the headset: stop the installed app first (`wmr_desk ctl quit`).

## Install the app from the tree

```bash
make install-agent      # ~/Applications/WMRDesk.app, started at every login
make check-agent        # are the two permissions granted?
make restart-agent      # hands a desktop started by hand over to the agent
make uninstall-agent
```

Signed ad hoc, the app loses its permissions at every rebuild. To keep them, sign with a developer
identity: write `SIGN_ID := Apple Development: …` in a `.signing.mk` file.

## Package and release

`make dist` writes `build/WMRDesk.zip`: the app, with `hidapi` and `libusb` inside, and `install.sh`
for a Mac without Homebrew (`unzip WMRDesk.zip && sh WMRDesk/install.sh`).

To publish a version:

1. Tag it and attach the archive to a GitHub release.

   ```bash
   git tag -s v0.1.1 -m "v0.1.1" && git push origin v0.1.1
   make dist SIGN_ID=-
   gh release create v0.1.1 build/WMRDesk.zip --title v0.1.1 --notes ""
   ```

2. The cask in `qjoly/homebrew-tap` follows by itself within a day. To update it at once, run the
   **Update formulae & README** workflow of the tap.

## Extras

- `make scenes` downloads three free 360° backdrops from polyhaven.com.
- `make buttons` writes one small app per command, with its key image, for a Stream Deck
  ("System > Open" action).
- `make test-render` checks the renderer against an independent projection, headset plugged in and
  `wmr_desk` stopped. `make check` shows a test chart for 12 seconds and prints frame statistics.

## Layout

| Folder | Content |
|---|---|
| `runtime/` | Userspace driver: IMU and presence sensor over HID, tracking cameras over USB, factory calibration, orientation fusion, visual compass |
| `apps/desk/` | `wmr_desk`: virtual displays, screen capture, lens-correct Metal renderer, menu, window management, recorder |
| `apps/` | Pose tools and offline tests |
| `legacy/` | Earlier experiments, not maintained |

## Known limits

- Tracking is rotation only (3DOF).
- macOS imposes 34 to 45 ms between rendering and the panel; prediction compensates for it.
- Drift correction assumes a still and fairly distant room. Its errors with the headset worn were
  not measured.
- The lock screen and the login window are not rendered in VR.
- The microphone in recordings has not been verified on the headset yet.
