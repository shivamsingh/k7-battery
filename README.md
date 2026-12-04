# K7 Battery

A tiny macOS menu bar app that shows the battery level of a **Keychron K7** keyboard connected over Bluetooth, and estimates battery health from how fast it drains.

macOS doesn't show a battery level for the K7, because the keyboard doesn't report it the way macOS expects. Its HID report descriptor does declare a **Battery Strength** input (usage page `0x06`, usage `0x20`, range 0–100, report ID 3), and this app reads that value directly with `IOHIDManager`.

> **Status:** early. The app builds and runs, and finds the battery field in the keyboard's descriptor. Whether every K7 firmware actually sends a value for it hasn't been confirmed yet. If it never does, the menu shows "waiting for the keyboard to report".

## What it shows

- Menu bar: keyboard icon plus the battery percentage (red at 15% or less, `–` when disconnected, `!` when permission is missing)
- Menu:
  - connection state
  - battery percentage
  - last update time
  - drain rate in % per hour
  - **health estimate**: hours per full charge, worked out from the drain rate

The keyboard doesn't report battery health, so the app estimates it. It logs the level over time to `~/Library/Application Support/K7Battery/history.csv`. If the hours-per-charge figure gets shorter over weeks, the battery is wearing out. Backlight use has a big effect on this number.

## Requirements

- macOS 13 or later
- Xcode Command Line Tools (`xcode-select --install`)
- **Input Monitoring** permission: macOS requires it to read anything from a keyboard. The app only asks for the battery element (`IOHIDManagerSetInputValueMatching`), so keystrokes never reach it.

## Build and install

```sh
./build.sh
open ~/Applications/K7Battery.app
```

When prompted, enable **K7 Battery** under System Settings → Privacy & Security → Input Monitoring. "Launch at Login" is in the app's menu.

The build is ad-hoc signed, so macOS may ask you to grant Input Monitoring again after each rebuild.

## Files

- `Sources/main.swift`: the whole app (HID reading, history and drain estimate, menu bar UI)
- `Info.plist`: app bundle settings (menu bar only, no Dock icon)
- `build.sh`: compiles with `swiftc`, signs ad-hoc, installs to `~/Applications`
- Logs: `~/Library/Application Support/K7Battery/app.log`

## Other keyboards

Matching is by HID product name (`"Keychron K7"`) over Bluetooth. Other Keychron K-series boards that use the same descriptor may work if you change `kIOHIDProductKey` in `BatteryMonitor.start()`.
