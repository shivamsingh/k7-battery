// K7 Battery: menu bar app showing the Keychron K7's battery level.
//
// The K7 doesn't report its battery the way macOS expects, but its HID report
// descriptor declares a Battery Strength input (usage page 0x06, usage 0x20,
// 0-100). We read that through IOHIDManager, which needs Input Monitoring.
// Health can't be read from the keyboard, so it is estimated from how fast
// the level drains over time. Signal strength comes from IOBluetooth, and
// disconnects are counted to track how reliable the connection is.

import AppKit
import IOBluetooth
import IOKit.hid
import ServiceManagement
import SwiftUI
import UserNotifications

let productName = "Keychron K7"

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

/// "45 min", "6 h", "3 days"
func formatHours(_ hours: Double) -> String {
    if hours < 1 { return "\(max(1, Int((hours * 60).rounded()))) min" }
    if hours < 48 { return "\(Int(hours.rounded())) h" }
    return "\(Int((hours / 24).rounded())) days"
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

// MARK: - Connection events

final class EventLog {
    enum Kind: String { case connect, disconnect, sleep = "disconnect-sleep" }

    private(set) var events: [(date: Date, kind: Kind)] = []
    let url = supportDir.appendingPathComponent("events.csv")
    private let formatter = ISO8601DateFormatter()

    init() {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: ",")
            if parts.count == 2, let date = formatter.date(from: String(parts[0])), let kind = Kind(rawValue: String(parts[1])) {
                events.append((date, kind))
            }
        }
    }

    func add(_ kind: Kind, at date: Date = Date()) {
        events.append((date, kind))
        append("\(formatter.string(from: date)),\(kind.rawValue)", to: url)
    }

    /// Unexpected drops only; disconnects caused by the Mac sleeping are excluded.
    func disconnects(since date: Date) -> Int {
        events.filter { $0.kind == .disconnect && $0.date >= date }.count
    }
}

// MARK: - Battery monitor

final class BatteryMonitor {
    static let alertLevels = [20, 10]

    var onChange: (() -> Void)?
    var onLowBattery: ((Int) -> Void)?
    let history = History()
    let events = EventLog()
    private(set) var percent: Int?
    private(set) var lastUpdate: Date?
    private(set) var connectedSince: Date?
    private(set) var rssi: Int?
    private(set) var permitted = false
    var connected: Bool { device != nil }

    /// Hours until empty at the measured drain rate.
    var hoursLeft: Double? {
        guard let percent, let rate = history.drainPerHour, rate > 0 else { return nil }
        return Double(percent) / rate
    }

    private let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    private var device: IOHIDDevice?
    private var batteryElement: IOHIDElement?
    private var lastReportResult: IOReturn?
    private var openAttempted = false
    private var alerted = Set<Int>()
    private var sleeping = false
    private static let batteryMatch = [kIOHIDElementUsagePageKey: 0x06, kIOHIDElementUsageKey: 0x20] as CFDictionary

    func start() {
        IOHIDManagerSetDeviceMatching(manager, [kIOHIDProductKey: productName, kIOHIDTransportKey: "Bluetooth"] as CFDictionary)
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

        // The keyboard drops off whenever the Mac sleeps; don't count those as disconnects.
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.sleeping = true
        }
        workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { self?.sleeping = false }
        }

        if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted {
            IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        }
        open()

        // Retry until Input Monitoring is granted and the keyboard is found;
        // refresh signal every minute, battery every 5.
        Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            guard let self, !self.permitted || !self.connected else { return }
            self.open()
        }
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.updateSignal() }
        Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in self?.poll() }
    }

    private func open() {
        // IOHIDManagerOpen reports success if *any* matched device opens, so check
        // the permission itself. Rebuilding the app (new ad-hoc signature) resets it.
        let nowPermitted = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
        if !openAttempted || nowPermitted != permitted {
            openAttempted = true
            permitted = nowPermitted
            log("Input Monitoring \(permitted ? "granted" : "not granted")")
            onChange?()
        }
        guard permitted else { return }
        IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        // A device seen before permission was granted needs re-scanning to be attached.
        (IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>)?.forEach(attach)
    }

    private func attach(_ candidate: IOHIDDevice) {
        // The manager's product match also lets other Bluetooth HID devices through, so
        // filter by name. A device seen before Input Monitoring was granted stays
        // unopened, and hides its elements, until it is opened explicitly.
        guard device == nil,
              IOHIDDeviceGetProperty(candidate, kIOHIDProductKey as CFString) as? String == productName,
              IOHIDDeviceOpen(candidate, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess,
              let element = (IOHIDDeviceCopyMatchingElements(candidate, Self.batteryMatch, IOOptionBits(kIOHIDOptionsTypeNone)) as? [IOHIDElement])?.first
        else { return }
        device = candidate
        batteryElement = element
        connectedSince = Date()
        events.add(.connect)
        log("attached \(productName), battery report ID \(IOHIDElementGetReportID(element))")
        poll()
        updateSignal()
        onChange?()
    }

    private func detach(_ removed: IOHIDDevice) {
        guard let current = device, CFEqual(current, removed) else { return }
        device = nil
        batteryElement = nil
        connectedSince = nil
        rssi = nil
        events.add(sleeping ? .sleep : .disconnect)
        log("\(productName) disconnected\(sleeping ? " (Mac sleeping)" : "")")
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

    func updateSignal() {
        let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []
        if connected, let bt = paired.first(where: { $0.name == productName && $0.isConnected() }) {
            let value = Int(bt.rawRSSI())
            rssi = value == 127 ? nil : value  // 127 means "not available"
        } else {
            rssi = nil
        }
        onChange?()
    }

    private func record(_ value: Int, source: String) {
        guard (0...100).contains(value) else { return }
        if percent != value { log("battery \(value)% (\(source))") }
        percent = value
        lastUpdate = Date()
        history.add(value)

        // Alert once per discharge at each level; re-arm after charging.
        if value > Self.alertLevels.max()! + 5 { alerted.removeAll() }
        let crossed = Self.alertLevels.filter { value <= $0 && !alerted.contains($0) }
        if !crossed.isEmpty {
            alerted.formUnion(crossed)
            onLowBattery?(value)
        }
        onChange?()
    }
}

// MARK: - Details panel

/// Everything the panel shows, captured when the menu opens.
struct Snapshot {
    var permitted: Bool
    var connectedFor: String?
    var percent: Int?
    var timeLeft: String?
    var updated: String?
    var rssi: Int?
    var disconnectsToday: Int
    var disconnectsWeek: Int
    var drainPerHour: Double?

    init(_ monitor: BatteryMonitor) {
        permitted = monitor.permitted
        connectedFor = monitor.connectedSince.map { formatHours(Date().timeIntervalSince($0) / 3600) }
        percent = monitor.percent
        timeLeft = monitor.hoursLeft.map(formatHours)
        updated = monitor.lastUpdate.map { RelativeDateTimeFormatter().localizedString(for: $0, relativeTo: Date()) }
        rssi = monitor.rssi
        disconnectsToday = monitor.events.disconnects(since: Calendar.current.startOfDay(for: Date()))
        disconnectsWeek = monitor.events.disconnects(since: Date().addingTimeInterval(-7 * 86400))
        drainPerHour = monitor.history.drainPerHour
    }
}

struct DetailsView: View {
    static let width: CGFloat = 290
    let s: Snapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if !s.permitted {
                permissionNote
            } else if s.connectedFor != nil {
                battery
            }
            Divider()
            VStack(spacing: 9) { rows }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(width: Self.width)
    }

    private var header: some View {
        HStack(spacing: 11) {
            Image(systemName: "keyboard")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(LinearGradient(colors: [.blue, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing))
                )
            VStack(alignment: .leading, spacing: 3) {
                Text(productName).font(.system(size: 14, weight: .semibold))
                HStack(spacing: 5) {
                    Circle()
                        .fill(s.connectedFor != nil ? Color.green : Color.secondary.opacity(0.6))
                        .frame(width: 7, height: 7)
                    Text(s.connectedFor.map { "Connected · \($0)" } ?? "Not connected")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
    }

    private var permissionNote: some View {
        Label("Allow Input Monitoring to read the battery level.", systemImage: "lock.fill")
            .font(.system(size: 12))
            .foregroundStyle(.orange)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
    }

    private var levelColor: Color {
        guard let p = s.percent else { return .secondary }
        return p > 50 ? .green : p > 20 ? .yellow : .red
    }

    private var battery: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Text(s.percent.map { "\($0)%" } ?? "––")
                    .font(.system(size: 30, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                Spacer()
                if let left = s.timeLeft {
                    Label("~\(left) left", systemImage: "hourglass")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
            let barWidth = Self.width - 32
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1))
                Capsule()
                    .fill(LinearGradient(colors: [levelColor.opacity(0.75), levelColor], startPoint: .leading, endPoint: .trailing))
                    .frame(width: barWidth * CGFloat(s.percent ?? 0) / 100)
            }
            .frame(width: barWidth, height: 8)
            if s.percent == nil {
                Text("Waiting for the keyboard to report…")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var rows: some View {
        if let rssi = s.rssi {
            let quality = rssi >= -60 ? "Strong" : rssi >= -75 ? "OK" : "Weak"
            let tint: Color = rssi >= -60 ? .green : rssi >= -75 ? .yellow : .red
            InfoRow(icon: "cellularbars", level: min(1, max(0, Double(rssi + 90) / 35)), tint: tint,
                    title: "Signal", value: "\(quality) · \(rssi) dBm")
        }
        InfoRow(icon: "bolt.horizontal.circle.fill", tint: s.disconnectsToday > 0 ? .orange : .teal,
                title: "Disconnects", value: "\(s.disconnectsToday) today · \(s.disconnectsWeek) this week")
        InfoRow(icon: "heart.fill", tint: .pink, title: "Health",
                value: s.drainPerHour.map { "~\(formatHours(100 / $0)) per charge" } ?? "Collecting data…")
        if let drain = s.drainPerHour {
            InfoRow(icon: "arrow.down.right.circle.fill", tint: .purple, title: "Drain",
                    value: String(format: "%.1f%% per hour", drain))
        }
        if let updated = s.updated {
            InfoRow(icon: "clock.fill", tint: .gray, title: "Updated", value: updated)
        }
    }
}

struct InfoRow: View {
    let icon: String
    var level: Double? = nil
    let tint: Color
    let title: String
    let value: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon, variableValue: level)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 20)
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value).fontWeight(.medium).monospacedDigit()
        }
        .font(.system(size: 12))
    }
}

// MARK: - Menu bar

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    let monitor = BatteryMonitor()
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let menu = NSMenu()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Icon only; details live in the menu.
        statusItem.button?.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: "\(productName) battery")
        menu.delegate = self
        statusItem.menu = menu

        let notifications = UNUserNotificationCenter.current()
        notifications.delegate = self
        notifications.requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error { log("notifications: \(error)") } else if !granted { log("notifications not allowed") }
        }

        monitor.onLowBattery = { [weak self] percent in self?.notifyLowBattery(percent) }
        monitor.start()
    }

    func notifyLowBattery(_ percent: Int) {
        let content = UNMutableNotificationContent()
        content.title = "\(productName) battery low"
        content.body = "\(percent)% left" + (monitor.hoursLeft.map { ", about \(formatHours($0)) of use" } ?? "") + ". Plug in the USB-C cable to charge."
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "low-battery", content: content, trigger: nil))
        log("low battery alert at \(percent)%")
    }

    // Show the banner even though this app counts as "in the foreground".
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        monitor.updateSignal()
        menu.removeAllItems()

        let details = NSHostingView(rootView: DetailsView(s: Snapshot(monitor)))
        details.frame.size = details.fittingSize
        let detailsItem = NSMenuItem()
        detailsItem.view = details
        menu.addItem(detailsItem)
        menu.addItem(.separator())

        @discardableResult
        func action(_ title: String, _ symbol: String, _ selector: Selector, _ key: String = "") -> NSMenuItem {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            item.target = self
            menu.addItem(item)
            return item
        }

        if !monitor.permitted {
            action("Grant Input Monitoring…", "lock.open", #selector(openPrivacySettings))
        }
        action("Refresh Now", "arrow.clockwise", #selector(refresh), "r")
        action("Launch at Login", "power", #selector(toggleLaunchAtLogin)).state =
            SMAppService.mainApp.status == .enabled ? .on : .off
        action("Open History Folder", "folder", #selector(openHistory))
        menu.addItem(.separator())
        action("Quit K7 Battery", "xmark.circle", #selector(quit), "q")
    }

    @objc func refresh() {
        monitor.poll()
        monitor.updateSignal()
    }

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
