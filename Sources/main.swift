// K7 Battery: menu bar app showing the Keychron K7's battery level.
//
// The K7 doesn't report its battery the way macOS expects, but its HID report
// descriptor declares a Battery Strength input (usage page 0x06, usage 0x20,
// 0-100). We read that through IOHIDManager, which needs Input Monitoring.
// Health can't be read from the keyboard, so it is estimated from how fast
// the level drains over time.

import AppKit
import IOKit.hid
import ServiceManagement

let supportDir: URL = {
    let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("K7Battery")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}()

func append(_ line: String, to url: URL) {
    let data = Data((line + "\n").utf8)
    if let handle = try? FileHandle(forWritingTo: url) {
        handle.seekToEndOfFile()
        handle.write(data)
        try? handle.close()
    } else {
        try? data.write(to: url)
    }
}

func log(_ message: String) {
    append("\(ISO8601DateFormatter().string(from: Date())) \(message)", to: supportDir.appendingPathComponent("app.log"))
}

// MARK: - History

final class History {
    private(set) var readings: [(date: Date, percent: Int)] = []
    let url = supportDir.appendingPathComponent("history.csv")
    private let formatter = ISO8601DateFormatter()

    init() {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: ",")
            if parts.count == 2, let date = formatter.date(from: String(parts[0])), let percent = Int(parts[1]) {
                readings.append((date, percent))
            }
        }
    }

    func add(_ percent: Int, at date: Date = Date()) {
        // Skip repeats unless enough time has passed to be useful for drain rate.
        if let last = readings.last, last.percent == percent, date.timeIntervalSince(last.date) < 1800 { return }
        readings.append((date, percent))
        append("\(formatter.string(from: date)),\(percent)", to: url)
    }

    /// Average discharge in %/hour, using only stretches where the level didn't rise (not charging).
    var drainPerHour: Double? {
        var drop = 0.0, hours = 0.0
        for (a, b) in zip(readings, readings.dropFirst()) where b.percent <= a.percent {
            let h = b.date.timeIntervalSince(a.date) / 3600
            guard h > 0, h <= 12 else { continue }
            drop += Double(a.percent - b.percent)
            hours += h
        }
        return drop >= 3 && hours >= 2 ? drop / hours : nil
    }
}

// MARK: - Battery monitor

final class BatteryMonitor {
    var onChange: (() -> Void)?
    let history = History()
    private(set) var percent: Int?
    private(set) var lastUpdate: Date?
    private(set) var permitted = false
    var connected: Bool { device != nil }

    private let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    private var device: IOHIDDevice?
    private var batteryElement: IOHIDElement?
    private var lastReportResult: IOReturn?
    private var openAttempted = false
    private static let batteryMatch = [kIOHIDElementUsagePageKey: 0x06, kIOHIDElementUsageKey: 0x20] as CFDictionary

    func start() {
        IOHIDManagerSetDeviceMatching(manager, [kIOHIDProductKey: "Keychron K7", kIOHIDTransportKey: "Bluetooth"] as CFDictionary)
        // Only battery values are delivered; keystrokes are never seen by this app.
        IOHIDManagerSetInputValueMatching(manager, Self.batteryMatch)

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { ctx, _, _, device in
            Unmanaged<BatteryMonitor>.fromOpaque(ctx!).takeUnretainedValue().attach(device)
        }, ctx)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { ctx, _, _, device in
            Unmanaged<BatteryMonitor>.fromOpaque(ctx!).takeUnretainedValue().detach(device)
        }, ctx)
        IOHIDManagerRegisterInputValueCallback(manager, { ctx, _, _, value in
            Unmanaged<BatteryMonitor>.fromOpaque(ctx!).takeUnretainedValue().handle(value)
        }, ctx)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)

        if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted {
            IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        }
        open()

        // Retry until Input Monitoring is granted, then poll every 5 minutes.
        Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            guard let self, !self.permitted else { return }
            self.open()
        }
        Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in self?.poll() }
    }

    private func open() {
        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        let nowPermitted = result == kIOReturnSuccess
        if openAttempted && nowPermitted == permitted { return }
        openAttempted = true
        permitted = nowPermitted
        log("IOHIDManagerOpen -> \(String(format: "0x%x", result))")
        if permitted {
            // Elements aren't visible until the manager is open, so re-scan.
            (IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>)?.forEach(attach)
        }
        onChange?()
    }

    private func attach(_ candidate: IOHIDDevice) {
        guard device == nil,
              let element = (IOHIDDeviceCopyMatchingElements(candidate, Self.batteryMatch, IOOptionBits(kIOHIDOptionsTypeNone)) as? [IOHIDElement])?.first
        else { return }
        device = candidate
        batteryElement = element
        log("attached Keychron K7, battery report ID \(IOHIDElementGetReportID(element))")
        poll()
        onChange?()
    }

    private func detach(_ removed: IOHIDDevice) {
        guard let current = device, CFEqual(current, removed) else { return }
        device = nil
        batteryElement = nil
        log("Keychron K7 disconnected")
        onChange?()
    }

    private func handle(_ value: IOHIDValue) {
        let element = IOHIDValueGetElement(value)
        guard IOHIDElementGetUsagePage(element) == 0x06, IOHIDElementGetUsage(element) == 0x20 else { return }
        record(IOHIDValueGetIntegerValue(value), source: "report")
    }

    func poll() {
        guard let device, let element = batteryElement else { return }

        // Ask the keyboard for a fresh battery report.
        let reportID = CFIndex(IOHIDElementGetReportID(element))
        var buffer = [UInt8](repeating: 0, count: 4)
        var length = CFIndex(buffer.count)
        let result = IOHIDDeviceGetReport(device, kIOHIDReportTypeInput, reportID, &buffer, &length)
        if result != lastReportResult {
            log("getReport(\(reportID)) -> \(String(format: "0x%x", result)) \(buffer.prefix(length))")
            lastReportResult = result
        }

        // Prefer the element's last value if the keyboard has ever sent one.
        let placeholder = IOHIDValueCreateWithIntegerValue(kCFAllocatorDefault, element, 0, 0)
        var value = Unmanaged.passUnretained(placeholder)
        let cached = withExtendedLifetime(placeholder) { IOHIDDeviceGetValue(device, element, &value) }
        if cached == kIOReturnSuccess, IOHIDValueGetTimeStamp(value.takeUnretainedValue()) != 0 {
            record(IOHIDValueGetIntegerValue(value.takeUnretainedValue()), source: "cached")
        } else if result == kIOReturnSuccess, length >= 2, buffer[0] == UInt8(reportID) {
            record(Int(buffer[1]), source: "getReport")
        }
    }

    private func record(_ value: Int, source: String) {
        guard (0...100).contains(value) else { return }
        if percent != value { log("battery \(value)% (\(source))") }
        percent = value
        lastUpdate = Date()
        history.add(value)
        onChange?()
    }
}

// MARK: - Menu bar UI

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let monitor = BatteryMonitor()
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem.button?.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: "Keychron K7 battery")
        statusItem.button?.imagePosition = .imageLeading
        menu.delegate = self
        statusItem.menu = menu
        monitor.onChange = { [weak self] in self?.refreshTitle() }
        monitor.start()
        refreshTitle()
    }

    func refreshTitle() {
        let text: String
        var color = NSColor.labelColor
        if !monitor.permitted {
            text = " !"
            color = .systemOrange
        } else if monitor.connected, let percent = monitor.percent {
            text = " \(percent)%"
            if percent <= 15 { color = .systemRed }
        } else {
            text = " –"
            color = .secondaryLabelColor
        }
        statusItem.button?.attributedTitle = NSAttributedString(string: text, attributes: [
            .font: NSFont.menuBarFont(ofSize: 0),
            .foregroundColor: color,
        ])
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        func info(_ title: String) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        @discardableResult
        func action(_ title: String, _ selector: Selector, _ key: String = "") -> NSMenuItem {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
            item.target = self
            menu.addItem(item)
            return item
        }

        info("Keychron K7: " + (monitor.connected ? "connected" : "not connected"))
        if let percent = monitor.percent {
            info("Battery: \(percent)%")
        } else {
            info("Battery: waiting for the keyboard to report")
        }
        if let date = monitor.lastUpdate {
            info("Updated " + RelativeDateTimeFormatter().localizedString(for: date, relativeTo: Date()))
        }
        if let rate = monitor.history.drainPerHour {
            info(String(format: "Drain: %.1f%% per hour", rate))
            info(String(format: "Health estimate: ~%.0f h per full charge", 100 / rate))
        } else {
            info("Health estimate: collecting data…")
        }

        menu.addItem(.separator())
        if !monitor.permitted {
            action("Grant Input Monitoring…", #selector(openPrivacySettings))
        }
        action("Refresh Now", #selector(refresh), "r")
        action("Launch at Login", #selector(toggleLaunchAtLogin)).state =
            SMAppService.mainApp.status == .enabled ? .on : .off
        action("Open History Folder", #selector(openHistory))
        menu.addItem(.separator())
        action("Quit K7 Battery", #selector(quit), "q")
    }

    @objc func refresh() { monitor.poll() }

    @objc func openPrivacySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!)
    }

    @objc func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            log("launch at login: \(error)")
        }
    }

    @objc func openHistory() { NSWorkspace.shared.open(supportDir) }

    @objc func quit() { NSApp.terminate(nil) }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
