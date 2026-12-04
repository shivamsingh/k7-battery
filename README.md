# K7 Battery

A small macOS menu bar app that shows the battery level, connection health and estimated battery health of a **Keychron K7** keyboard connected over Bluetooth.

macOS doesn't show a battery level for the K7, because the keyboard doesn't report it the way macOS expects. Its HID report descriptor does declare a **Battery Strength** input (usage page `0x06`, usage `0x20`, range 0–100, report ID 3), and this app reads that value directly with `IOHIDManager`. Tested on a K7 (ANSI, firmware 1.0.6) on macOS 26.

## What it shows

The menu bar shows only a keyboard icon. Click it to open the details panel:

- **Connection:** connected or not, and for how long
- **Battery:** percentage, a coloured level bar (green above 50%, yellow above 20%, red below), and estimated time left
- **Signal:** Bluetooth signal strength in dBm, rated strong, OK or weak
- **Disconnects:** unexpected drops today and in the last 7 days (drops while the Mac sleeps aren't counted)
- **Health:** estimated hours per full charge, worked out from the measured drain rate
- **Drain:** % per hour
- **Low-battery alert:** a macOS notification at 20% and again at 10%

The keyboard doesn't report battery health. The app logs the level over time and estimates how long a full charge lasts. If that number gets shorter over weeks, the battery is wearing out. Backlight use has a big effect on it.

## Install

### From a release

1. Download `K7Battery-<version>.zip` from [Releases](../../releases), unzip it, and move `K7Battery.app` to `~/Applications` or `/Applications`.
2. The app isn't notarized, so the first time, right-click it and choose **Open**, or run:
   ```sh
   xattr -dr com.apple.quarantine ~/Applications/K7Battery.app
   ```

### From source

Requires macOS 13 or later and the Xcode Command Line Tools (`xcode-select --install`).

```sh
./build.sh                 # build and install to ~/Applications
open ~/Applications/K7Battery.app
./build.sh --no-install    # build only, into build/
```

## Permissions

- **Input Monitoring:** required. macOS asks for it before any app can read from a keyboard. The app only asks for the battery element (`IOHIDManagerSetInputValueMatching`), so keystrokes never reach it. Enable it under System Settings → Privacy & Security → Input Monitoring.
- **Notifications:** optional, for the low-battery alert.
- **Bluetooth:** used to read signal strength.

The build is ad-hoc signed, so each rebuild resets the Input Monitoring permission. To clear the old entry and get prompted again, run:

```sh
tccutil reset ListenEvent com.sh1v2m.k7battery
```

## Files

- `Sources/main.swift`: the whole app (HID battery reading, history and drain estimate, connection events, SwiftUI details panel)
- `Info.plist`: app bundle settings (menu bar only, no Dock icon)
- `build.sh`: compiles with `swiftc`, signs ad-hoc, installs to `~/Applications`
- Data in `~/Library/Application Support/K7Battery/`:
  - `history.csv`: battery readings
  - `events.csv`: connects and disconnects
  - `app.log`: diagnostic log

## Other keyboards

Matching is by HID product name (`productName` at the top of `main.swift`). Other Keychron K-series boards that use the same descriptor may work if you change that name.
