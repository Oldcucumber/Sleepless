// Keep the user preference independent of the temporary system power state.
import AppKit
import CoreAudio
import ServiceManagement
import UserNotifications
import IOKit.ps
import IOKit.pwr_mgt

private func L(_ key: String) -> String { NSLocalizedString(key, comment: "") }
private let requestedKey = "keepAwakeRequested"
private let floorKey = "batteryFloorPercent"
private let floorMin = 5, floorMax = 50
private final class FlippedView: NSView { override var isFlipped: Bool { true } }

struct Battery {
    let draining: Bool
    let percent: Int
    func below(_ limit: Int) -> Bool { draining && percent < limit }

    static func snapshot() -> Battery {
        let fallback = Battery(draining: false, percent: 100)
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [Any] else { return fallback }
        for item in sources {
            guard let info = IOPSGetPowerSourceDescription(blob, item as CFTypeRef)?.takeUnretainedValue() as? [String: Any],
                  info[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
            let draining = info[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue
                && info[kIOPSIsChargingKey] as? Bool != true
            guard let current = info[kIOPSCurrentCapacityKey] as? Int,
                  let max = info[kIOPSMaxCapacityKey] as? Int, max > 0, (0...max).contains(current)
            else { return Battery(draining: draining, percent: 100) }
            return Battery(draining: draining, percent: current * 100 / max)
        }
        return fallback
    }
}

struct AwakePolicy {
    let requested: Bool
    let paused: Bool
    var target: Bool { requested && !paused }

    init(requested: Bool, battery: Battery, limit: Int) {
        self.requested = requested
        paused = requested && battery.below(limit)
    }
}

private enum Command {
    static func run(_ path: String, _ args: [String]) async -> (Int32, String) {
        await Task.detached(priority: .userInitiated) {
            let p = Process(), pipe = Pipe()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = args
            p.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory(), "LC_ALL": "C"]
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = pipe
            p.standardError = pipe
            do { try p.run() } catch { return (-1, error.localizedDescription) }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return (p.terminationStatus, String(decoding: data, as: UTF8.self))
        }.value
    }
    static func set(_ on: Bool) async -> (Int32, String) {
        await run("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", on ? "1" : "0"])
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let lidGuard = LidGuard()
    private var powerSource: CFRunLoopSource?
    private var busy = false, quitting = false
    private var statusItem: NSStatusItem!
    private let onGlyph = AppDelegate.glyph("cup.and.heat.waves.fill")
    private let offGlyph = AppDelegate.glyph("cup.and.saucer")
    private static func glyph(_ name: String) -> NSImage {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "Sleepless")?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .regular)) ?? NSImage()
        image.isTemplate = true
        return image
    }
    private let popover = NSPopover()
    private var outsideClick: Any?
    private var escapeKey: Any?
    private var toggleSwitch: NSSwitch!
    private var headerMark: NSImageView!
    private var captionLabel: NSTextField!
    private var floorValueLabel: NSTextField!
    private var floorSlider: NSSlider!
    private var loginSwitch: NSSwitch!
    private var batteryFloorPercent = 15
    private var requested = false
    private var retryAfter: Date?
    private var watchdog: Timer?
    private let popoverWidth: CGFloat = 296, popoverHeight: CGFloat = 250

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        batteryFloorPercent = min(max(UserDefaults.standard.object(forKey: floorKey) as? Int ?? 15, floorMin), floorMax)
        let defaults = UserDefaults.standard
        requested = defaults.object(forKey: requestedKey) as? Bool ?? (lidGuard.sleepDisabled == true)
        defaults.set(requested, forKey: requestedKey)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = offGlyph
        statusItem.button?.action = #selector(statusClicked)
        statusItem.button?.target = self
        // Own dismissal so a second status-button click cannot dismiss and reopen.
        popover.behavior = .applicationDefined
        popover.delegate = self
        popover.contentSize = NSSize(width: popoverWidth, height: popoverHeight)
        popover.contentViewController = makeContentController()
        lidGuard.syncAudio()
        lidGuard.changed = { [weak self] in self?.refresh() }
        powerSource = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            MainActor.assumeIsolated { Unmanaged<AppDelegate>.fromOpaque(ctx).takeUnretainedValue().refresh() }
        }, Unmanaged.passUnretained(self).toOpaque())?.takeRetainedValue()
        if let powerSource {
            CFRunLoopAddSource(CFRunLoopGetMain(), powerSource, .commonModes)
        }
        updateWatchdog()
        let workspace = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            workspace.addObserver(self, selector: #selector(resync), name: event, object: nil)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(resync),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        refresh()
    }

    @objc private func resync(_ notification: Notification) { refresh(); lidGuard.recheck() }
    @objc private func statusClicked() {
        if popover.isShown { popover.performClose(nil); return }
        refresh()
        loginSwitch.state = loginItemEnabled() ? .on : .off
        guard let button = statusItem.button else { return }
        NSApp.activate()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        guard popover.isShown else { return }
        popover.contentViewController?.view.window?.makeKey()
        removeDismissMonitors()
        // A menu-bar app may never become active, so resign-active alone is insufficient.
        outsideClick = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            self?.popover.performClose(nil)
        }
        escapeKey = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53, let self, self.popover.isShown else { return event }
            self.popover.performClose(nil)
            return nil
        }
    }

    func applicationDidResignActive(_ notification: Notification) {
        if popover.isShown { popover.performClose(nil) }
    }

    func popoverDidClose(_ notification: Notification) {
        removeDismissMonitors()
    }

    private func removeDismissMonitors() {
        if let outsideClick { NSEvent.removeMonitor(outsideClick); self.outsideClick = nil }
        if let escapeKey { NSEvent.removeMonitor(escapeKey); self.escapeKey = nil }
    }

    // IOKit can miss a reset caused by another process. Only sample while
    // requested, or while a failed off command still needs attention.
    private func updateWatchdog() {
        let needed = requested || retryAfter != nil
        if !needed { watchdog?.invalidate(); watchdog = nil; return }
        guard watchdog == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        timer.tolerance = 5
        watchdog = timer
    }

    @objc private func switchToggled(_ sender: NSSwitch) {
        requested = sender.state == .on
        UserDefaults.standard.set(requested, forKey: requestedKey)
        retryAfter = nil
        updateWatchdog()
        reconcile(interactive: true)
    }
    @objc private func floorSliderChanged(_ sender: NSSlider) {
        batteryFloorPercent = Int(sender.doubleValue.rounded())
        UserDefaults.standard.set(batteryFloorPercent, forKey: floorKey)
        floorValueLabel.stringValue = "\(batteryFloorPercent)%"
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(refresh), object: nil)
        perform(#selector(refresh), with: nil, afterDelay: 0.25)
    }

    @objc private func refresh() { reconcile(interactive: false) }

    private func reconcile(interactive: Bool) {
        guard !quitting else { return }
        guard !busy else { return }
        toggleSwitch.state = requested ? .on : .off
        guard let actual = lidGuard.sleepDisabled else {
            captionLabel.stringValue = L("State unavailable")
            return
        }
        let policy = AwakePolicy(requested: requested, battery: Battery.snapshot(), limit: batteryFloorPercent)
        // With the switch off, leave new assertions from other apps alone.
        // Explicit cancellation and quitting still clear the global setting.
        let manage = requested || interactive || retryAfter != nil
        lidGuard.observe(actual)
        if manage && actual != policy.target {
            if let retryAfter, Date() < retryAfter { return }
            change(policy.target, interactive: interactive)
            return
        }
        retryAfter = nil
        updateWatchdog()
        render(policy)
    }

    private func render(_ policy: AwakePolicy) {
        let on = policy.target
        lidGuard.enable(on)
        let caption = policy.paused ? L("Paused · Low battery") :
            (on ? L("Lid closed: brightness 0") : L("Normal sleep"))
        statusItem.button?.image = on ? onGlyph : offGlyph
        statusItem.button?.toolTip = "Sleepless · " + caption
        toggleSwitch.state = policy.requested ? .on : .off
        headerMark.image = on ? onGlyph : offGlyph
        headerMark.contentTintColor = on ? .white : .secondaryLabelColor
        headerMark.layer?.backgroundColor = (on ? NSColor.controlAccentColor : NSColor.quaternaryLabelColor).cgColor
        floorValueLabel.stringValue = "\(batteryFloorPercent)%"
        captionLabel.stringValue = on && !lidGuard.displayHeld ? L("Display hold unavailable") : caption
    }

    private func change(_ on: Bool, interactive: Bool = false) {
        guard !busy else { return }
        busy = true
        toggleSwitch.isEnabled = false
        Task {
            var result = await Command.set(on)
            if interactive && result.0 != 0 && !quitting &&
               ["password is required", "not allowed", "may not run"].contains(where: result.1.contains) {
                if await installGrantViaAuth() { result = await Command.set(on) }
            }
            for _ in 0..<5 {
                guard result.0 == 0 && lidGuard.sleepDisabled != on else { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            let success = result.0 == 0 && lidGuard.sleepDisabled == on
            busy = false
            toggleSwitch.isEnabled = true
            if quitting {
                if on { change(false); return }
                if !success { quitting = false; notify(L("Could not verify sleep setting.")) }
                NSApp.reply(toApplicationShouldTerminate: success)
                return
            }
            if !success {
                retryAfter = Date().addingTimeInterval(10)
                updateWatchdog()
                if !on { lidGuard.enable(false) }
                notify(L("Could not verify sleep setting."))
                return
            }
            retryAfter = nil
            // Power or threshold may have changed during the async command.
            refresh()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if !busy && lidGuard.sleepDisabled == false { return .terminateNow }
        quitting = true
        if !busy { change(false) }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let powerSource { CFRunLoopSourceInvalidate(powerSource) }
        lidGuard.stop()
    }

    private func notify(_ message: String) {
        statusItem.button?.toolTip = message
        NSLog("Sleepless: %@", message)
        captionLabel.stringValue = message
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            guard [.authorized, .provisional].contains(settings.authorizationStatus) else { return }
            let content = UNMutableNotificationContent()
            content.title = "Sleepless"
            content.body = message
            try? await center.add(UNNotificationRequest(identifier: "sleepless-state", content: content, trigger: nil))
        }
    }
    private func installGrantViaAuth() async -> Bool {
        let intro = NSAlert()
        intro.alertStyle = .informational
        intro.messageText = L("Enable keeping your Mac awake")
        intro.informativeText = L("Authenticate once to let Sleepless switch lid sleep on and off.")
        intro.addButton(withTitle: L("Enable"))
        intro.addButton(withTitle: L("Not now"))
        NSApp.activate()
        guard intro.runModal() == .alertFirstButtonReturn else { return false }

        guard let res = Bundle.main.resourcePath else { return false }
        let grant = res + "/grant.sh"
        // Pass the REAL user: under the native auth sheet grant.sh runs as root with
        // SUDO_USER unset, so without this the grant would be written for "root" (useless).
        let shellCmd = "SLEEPLESS_USER='\(NSUserName())' /bin/bash '\(grant)' --yes"
        // escape for an AppleScript string literal, then run with one native auth sheet
        let escaped = shellCmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let osa = "do shell script \"\(escaped)\" with administrator privileges"
        return await Command.run("/usr/bin/osascript", ["-e", osa]).0 == 0
    }

    @objc private func muteToggled(_ sender: NSSwitch) {
        lidGuard.audio.enabled = sender.state == .on
        lidGuard.syncAudio()
    }

    @objc private func loginToggled(_ sender: NSSwitch) {
        do {
            if sender.state == .on { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("Sleepless: login item update failed: %@", error.localizedDescription)
            notify(L("Couldn't update Launch at login."))
        }
        sender.state = loginItemEnabled() ? .on : .off
    }

    private func loginItemEnabled() -> Bool { SMAppService.mainApp.status == .enabled }

    private func makeContentController() -> NSViewController {
        let w = popoverWidth, inset: CGFloat = 16
        let root = FlippedView(frame: NSRect(x: 0, y: 0, width: w, height: popoverHeight))
        func label(_ text: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat,
                   _ font: NSFont = .systemFont(ofSize: 13), _ color: NSColor = .labelColor) -> NSTextField {
            let field = NSTextField(labelWithString: text)
            field.font = font
            field.textColor = color
            field.frame = NSRect(x: x, y: y, width: width, height: 19)
            root.addSubview(field)
            return field
        }
        func divider(_ y: CGFloat) {
            let line = NSBox(frame: NSRect(x: inset, y: y, width: w - 2*inset, height: 1))
            line.boxType = .separator
            root.addSubview(line)
        }
        func toggle(_ y: CGFloat, _ title: String, _ action: Selector) -> NSSwitch {
            let control = NSSwitch()
            control.target = self
            control.action = action
            control.setAccessibilityLabel(title)
            control.sizeToFit()
            control.setFrameOrigin(NSPoint(x: w-inset-control.frame.width, y: y-control.frame.height/2))
            root.addSubview(control)
            return control
        }
        headerMark = NSImageView(frame: NSRect(x: inset, y: 15, width: 34, height: 34))
        headerMark.wantsLayer = true
        headerMark.layer?.cornerRadius = 17
        headerMark.image = onGlyph
        headerMark.imageScaling = .scaleNone
        root.addSubview(headerMark)
        _ = label(L("Keep Awake"), 60, 12, 166, .systemFont(ofSize: 14, weight: .semibold))
        captionLabel = label("", 60, 32, 176, .systemFont(ofSize: 11), .secondaryLabelColor)
        toggleSwitch = toggle(32, L("Keep Awake"), #selector(switchToggled(_:)))
        divider(62)
        _ = label(L("Battery cutoff"), inset, 74, 206)
        floorValueLabel = label("", w-inset-48, 74, 48, .monospacedDigitSystemFont(ofSize: 13, weight: .regular), .secondaryLabelColor)
        floorValueLabel.alignment = .right
        floorSlider = NSSlider(value: Double(batteryFloorPercent), minValue: Double(floorMin),
            maxValue: Double(floorMax), target: self, action: #selector(floorSliderChanged(_:)))
        floorSlider.isContinuous = true
        floorSlider.setAccessibilityLabel(L("Battery cutoff"))
        floorSlider.frame = NSRect(x: inset-2, y: 96, width: w-2*inset+4, height: 22)
        root.addSubview(floorSlider)
        divider(128)
        let title = L("Mute built-in speakers on close")
        _ = label(title, inset, 142, 211)
        let mute = toggle(150, title, #selector(muteToggled(_:)))
        mute.state = lidGuard.audio.enabled ? .on : .off
        mute.toolTip = L("Playback and headphones are unaffected.")
        _ = label(L("Launch at login"), inset, 182, 200)
        loginSwitch = toggle(190, L("Launch at login"), #selector(loginToggled(_:)))
        loginSwitch.state = loginItemEnabled() ? .on : .off
        divider(211)
        let quit = NSButton(title: L("Quit Sleepless"), target: self, action: #selector(quit))
        quit.isBordered = false
        quit.alignment = .left
        quit.font = .systemFont(ofSize: 13)
        quit.keyEquivalent = "q"
        quit.keyEquivalentModifierMask = .command
        quit.frame = NSRect(x: inset, y: 218, width: w-2*inset, height: 24)
        root.addSubview(quit)
        let shortcut = label("⌘Q", w-inset-34, 222, 34, .systemFont(ofSize: 12), .secondaryLabelColor)
        shortcut.alignment = .right
        let vc = NSViewController()
        vc.view = root
        return vc
    }

    @objc private func quit() { NSApp.terminate(nil) }
}

@main
enum SleeplessApp {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        objc_setAssociatedObject(app, &delegateKey, delegate, .OBJC_ASSOCIATION_RETAIN)
        app.run()
    }
}

nonisolated(unsafe) private var delegateKey = 0

// Keep the physical panel's brightness separate from display idle sleep.
struct LidBrightness {
    var saved: Float?
    mutating func update(closed: Bool, current: Float, write: (Float) -> Bool) {
        guard (0...1).contains(current) else { return }
        if closed {
            if saved == nil { saved = current }
            if current > 0 { _ = write(0) }
        } else if let original = saved {
            if write(original) { saved = nil }
        }
    }
}

@MainActor
final class LidGuard {
    let audio = LidAudio()
    private typealias Read = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
    private typealias Write = @convention(c) (UInt32, Float) -> Int32
    private var read: Read?
    private var write: Write?
    private let domain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    private let port = IONotificationPortCreate(kIOMainPortDefault)
    private var token: io_object_t = 0
    private var assertion: IOPMAssertionID = 0
    private var active = false
    private var panel: LidBrightness
    private let key = "LocalLidSavedBrightness"
    private var lastClosed: Bool?
    private var retries = [DispatchWorkItem]()
    var changed: (() -> Void)?
    private var knownSleep: Bool?
    private func flag(_ key: String) -> Bool? {
        guard domain != 0 else { return nil }
        return IORegistryEntryCreateCFProperty(domain, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool
    }
    var sleepDisabled: Bool? { domain == 0 ? nil : (flag("SleepDisabled") ?? false) }
    private func event() {
        if sleepDisabled != knownSleep { changed?() }
        sync()
    }
    func recheck() { sync(force: true) }
    func syncAudio() {
        if let lid = flag("AppleClamshellState") { audio.sync(lid: lid, force: true) }
    }

    init() {
        panel = LidBrightness(saved: (UserDefaults.standard.object(forKey: key) as? NSNumber)?.floatValue)
        if let lib = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW),
           let getter = dlsym(lib, "DisplayServicesGetBrightness"),
           let setter = dlsym(lib, "DisplayServicesSetBrightness") {
            read = unsafeBitCast(getter, to: Read.self)
            write = unsafeBitCast(setter, to: Write.self)
        }
        guard let port, domain != 0 else { return }
        IONotificationPortSetDispatchQueue(port, .main)
        let callback: IOServiceInterestCallback = { context, _, _, _ in
            guard let context else { return }
            MainActor.assumeIsolated {
                Unmanaged<LidGuard>.fromOpaque(context).takeUnretainedValue().event()
            }
        }
        let result = IOServiceAddInterestNotification(port, domain, kIOGeneralInterest, callback,
            Unmanaged.passUnretained(self).toOpaque(), &token)
        if result != kIOReturnSuccess { NSLog("Lid registration failed: %d", result) }
    }

    func observe(_ actual: Bool) { knownSleep = actual }
    var displayHeld: Bool { assertion != 0 }

    func enable(_ on: Bool) {
        if on && assertion != 0 {
            let info = IOPMAssertionCopyProperties(assertion)?.takeRetainedValue() as? [String: Any]
            if info == nil || info?["AssertLevel"] as? Int == 0 {
                IOPMAssertionRelease(assertion)
                assertion = 0
            }
        }
        guard active != on || lastClosed == nil || (on && assertion == 0) else { sync(); return }
        active = on
        if on && assertion == 0 {
            let result = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn), "Sleepless keeps displays awake" as CFString, &assertion)
            if result != kIOReturnSuccess { assertion = 0; NSLog("Display assertion failed: %d", result) }
        } else if !on && assertion != 0 {
            IOPMAssertionRelease(assertion)
            assertion = 0
        }
        sync(force: true)
    }

    private func sync(force: Bool = false) {
        let physical = flag("AppleClamshellState")
        if let physical { audio.sync(lid: physical, force: force) }
        var closed = false
        if active {
            guard let state = physical else { return }
            closed = state
        }
        if !force && lastClosed == closed { return }
        lastClosed = closed
        cancelRetries()
        guard closed || panel.saved != nil else { return }
        let done = adjust(closed)
        guard closed || !done else { return }
        for delay in [0.5, 2.0, 5.0] {
            let job = DispatchWorkItem { [weak self] in
                guard let self, self.lastClosed == closed else { return }
                if self.active && self.flag("AppleClamshellState") != closed { self.sync(); return }
                if self.adjust(closed) && !closed { self.cancelRetries() }
            }
            retries.append(job)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: job)
        }
    }

    private func cancelRetries() {
        retries.forEach { $0.cancel() }
        retries.removeAll()
    }

    private func adjust(_ closed: Bool) -> Bool {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var n: UInt32 = 0
        guard let read, let write, CGGetOnlineDisplayList(32, &ids, &n) == .success,
              let id = ids.prefix(Int(n)).first(where: { CGDisplayIsBuiltin($0) != 0 }) else { return false }
        var current: Float = 0
        guard read(id, &current) == 0, (0...1).contains(current) else { return false }
        if closed && panel.saved == nil {
            UserDefaults.standard.set(current, forKey: key)
        }
        panel.update(closed: closed, current: current) { write(id, $0) == 0 }
        if panel.saved == nil { UserDefaults.standard.removeObject(forKey: key) }
        return closed || panel.saved == nil
    }

    func stop() {
        enable(false)
        audio.stop()
        cancelRetries()
        if token != 0 { IOObjectRelease(token) }
        if let port { IONotificationPortDestroy(port) }
        if domain != 0 { IOObjectRelease(domain) }
    }
}


struct Speaker {
    let id: AudioDeviceID
    static let output = kAudioObjectPropertyScopeOutput
    static let global = kAudioObjectPropertyScopeGlobal
    static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    func number(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> UInt32? {
        var a = Self.address(selector, scope), size: UInt32 = 4, value: UInt32 = 0
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }
    var uid: String? {
        var a = Self.address(kAudioDevicePropertyDeviceUID, Self.global)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
    static func devices() -> [Speaker] {
        var a = address(kAudioHardwarePropertyDevices, global), size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size)/4)
        let status = ids.withUnsafeMutableBytes { AudioObjectGetPropertyData(system, &a, 0, nil, &size, $0.baseAddress!) }
        return status == noErr ? ids.prefix(Int(size)/4).map { Speaker(id: $0) } : []
    }
}

extension Speaker {
    // Fail closed on shared headphone routes and unknown hardware. Never use
    // the default output as a substitute for the physical speaker.
    var internalSpeaker: Bool {
        number(kAudioDevicePropertyTransportType, Self.global) == kAudioDeviceTransportTypeBuiltIn
            && uid == "BuiltInSpeakerDevice"
            && number(kAudioDevicePropertyDataSource, Self.output) == 0x6973706b // 'ispk'
    }
    var muted: Bool? { number(kAudioDevicePropertyMute, Self.output).map { $0 != 0 } }
    func setMuted(_ mute: Bool) -> Bool {
        var a = Self.address(kAudioDevicePropertyMute, Self.output)
        var writable = DarwinBoolean(false), value: UInt32 = mute ? 1 : 0
        guard internalSpeaker, AudioObjectIsPropertySettable(id, &a, &writable) == noErr,
              writable.boolValue else { return false }
        return AudioObjectSetPropertyData(id, &a, 0, nil, 4, &value) == noErr
    }
}

struct MuteSession {
    var previous: Bool?
    mutating func apply(closed: Bool, current: Bool, write: (Bool) -> Bool) -> Bool {
        if closed {
            if previous == nil { previous = current }
            return current || write(true)
        }
        guard let previous else { return true }
        guard current == previous || write(previous) else { return false }
        self.previous = nil
        return true
    }
}

@MainActor
final class LidAudio {
    private let savedKey = "speakerMutedBeforeLidClose"
    private let enabledKey = "muteSpeakersWithLid"
    private var session = MuteSession()
    private var closed: Bool?
    private var retries = [DispatchWorkItem]()
    private var listener: AudioObjectPropertyListenerBlock?
    private let selectors = [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice]
    private let system = AudioObjectID(kAudioObjectSystemObject)
    var enabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    init() {
        session.previous = UserDefaults.standard.object(forKey: savedKey) as? Bool
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in self?.sync(force: true) }
        }
        listener = block
        for selector in selectors {
            var a = Speaker.address(selector, Speaker.global)
            AudioObjectAddPropertyListenerBlock(system, &a, .main, block)
        }
    }

    func sync(lid: Bool? = nil, force: Bool = false) {
        guard force || lid != closed else { return }
        if let lid { closed = lid }
        retries.forEach { $0.cancel() }
        retries.removeAll()
        guard let closed else { return }
        let mute = enabled && closed
        guard !apply(mute) else { return }
        for delay in [0.5, 2.0, 5.0] {
            let job = DispatchWorkItem { [weak self] in
                guard let self, self.apply(mute) else { return }
                self.retries.forEach { $0.cancel() }
                self.retries.removeAll()
            }
            retries.append(job)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: job)
        }
    }

    private func apply(_ mute: Bool) -> Bool {
        guard mute || session.previous != nil else { return true }
        guard let device = Speaker.devices().first(where: { $0.internalSpeaker }),
              let current = device.muted else { return false }
        if mute && session.previous == nil { UserDefaults.standard.set(current, forKey: savedKey) }
        let ok = session.apply(closed: mute, current: current, write: device.setMuted)
        if session.previous == nil { UserDefaults.standard.removeObject(forKey: savedKey) }
        return ok
    }

    func stop() {
        if let listener {
            for selector in selectors {
                var a = Speaker.address(selector, Speaker.global)
                AudioObjectRemovePropertyListenerBlock(system, &a, .main, listener)
            }
        }
        retries.forEach { $0.cancel() }
        closed = false
        _ = apply(false)
    }
}
