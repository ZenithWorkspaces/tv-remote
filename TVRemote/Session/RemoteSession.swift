import Foundation
import Observation

struct LibrarySnapshot: Codable, Equatable {
    var devices: [TVDevice]
    var lastDeviceID: String?

    static let empty = LibrarySnapshot(devices: [], lastDeviceID: nil)
}

struct PairingRequest: Identifiable {
    let id = UUID()
    var kind: PairingKind
}

final class DeviceStore {
    private let defaults: UserDefaults
    private let key = "tvremote.library.v1"
    private let namesKey = "tvremote.names.v1"
    private let shortcutsKey = "tvremote.shortcuts.v2"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> LibrarySnapshot {
        guard let data = defaults.data(forKey: key),
              let snapshot = try? JSONDecoder().decode(LibrarySnapshot.self, from: data) else {
            return .empty
        }
        return snapshot
    }

    func save(_ snapshot: LibrarySnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        defaults.set(data, forKey: key)
    }

    func loadNames() -> [String: String] {
        guard let data = defaults.data(forKey: namesKey),
              let names = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return names
    }

    func saveNames(_ names: [String: String]) {
        guard let data = try? JSONEncoder().encode(names) else { return }
        defaults.set(data, forKey: namesKey)
    }

    func loadShortcuts() -> ShortcutLayout {
        guard let data = defaults.data(forKey: shortcutsKey),
              let layout = try? JSONDecoder().decode(ShortcutLayout.self, from: data) else {
            return .standard
        }
        return layout
    }

    func saveShortcuts(_ layout: ShortcutLayout) {
        guard let data = try? JSONEncoder().encode(layout) else { return }
        defaults.set(data, forKey: shortcutsKey)
    }
}

@MainActor
@Observable
final class RemoteSession {
    private(set) var devices: [TVDevice] = []
    private(set) var activeID: String?
    private(set) var linkState: LinkState = .idle
    private(set) var statusText = "No TV selected"
    private(set) var inputs: [TVInput] = []
    private(set) var isScanning = false
    private(set) var discovered: [TVDevice] = []
    private(set) var connectedBanner: String?
    private(set) var diagnosticLog: [String] = []

    var diagnosticText: String {
        diagnosticLog.joined(separator: "\n")
    }

    var powerDiagnosticHeader: String {
        let device = activeDevice
        var lines = ["MAC: \(device?.macAddress ?? "none")"]
        if let entered = device?.enteredMAC, entered != device?.macAddress {
            lines.append("Entered MAC: \(entered)")
        }
        lines.append("IP: \(device?.host ?? "none")")
        lines.append("Power: \(lastPowerSummary)")
        lines.append("Wake: \(lastWakeSummary)")
        if let lastWakeAt {
            lines.append("Last wake: \(DiagnosticClock.stamp(lastWakeAt))")
        } else {
            lines.append("Last wake: none")
        }
        return lines.joined(separator: "\n")
    }

    var pairing: PairingRequest?
    var pairingDraft = ""
    var pairingError: String?
    var showManualAdd = false
    var showAddTV = false
    var showAdvanced = false
    var addSetupError: String?
    var showKeyboard = false
    var showInputs = false
    var confirmForget = false
    var showRename = false
    var renameDraft = ""

    var needsReconnect: Bool {
        switch linkState {
        case .notFound, .lost, .idle, .unavailable:
            return activeDevice != nil
        default:
            return false
        }
    }

    enum LinkState: Equatable {
        case idle
        case connecting
        case connected
        case pairing
        case reconnecting
        case notFound
        case lost
        case unavailable
    }

    private let store = DeviceStore()
    private let secrets = KeychainStore()
    private let discovery = DiscoveryService()
    private var friendlyNames: [String: String] = [:]
    private var resolvedNames: [String: String] = [:]
    private var shortcutLayout = ShortcutLayout.standard
    private var renameID: String?
    private var renameBaseline = ""
    private var controller: (any TVControlling)?
    private var didStart = false
    private var connectFromAdd = false
    private var bannerTask: Task<Void, Never>?
    private var connectGeneration = 0
    private var reconnectAttempt = 0
    private var reconnectTask: Task<Void, Never>?
    private var suppressReconnect = false
    private var launchTask: Task<Void, Never>?
    private var wakeTask: Task<Void, Never>?
    private var armScreenWake = false
    private var wakeInProgress = false
    private var wakeConnectOnce: OnceResume<Bool>?
    private var wakeConnectToken = 0
    private var wakePoll = 0
    private var quietLaunch = false
    private var launchRetries = 0
    var showPowerInfo = false
    var lastPowerSummary = "none yet"
    var lastWakeSummary = "none yet"
    var lastWakeAt: Date?

    var activeDevice: TVDevice? {
        devices.first { $0.id == activeID }
    }

    var showsFailure: Bool {
        switch linkState {
        case .notFound, .lost, .unavailable, .reconnecting:
            return true
        default:
            return false
        }
    }

    func start() {
        guard !didStart else { return }
        didStart = true
        let snapshot = store.load()
        devices = snapshot.devices.filter(\.brand.isOffered)
        friendlyNames = store.loadNames()
        shortcutLayout = store.loadShortcuts()
        refreshResolvedNames()
        if devices.count != snapshot.devices.count {
            persist()
        }
        activeID = snapshot.lastDeviceID ?? devices.first?.id
        if let activeID, !devices.contains(where: { $0.id == activeID }) {
            self.activeID = devices.first?.id
        }
        guard !Runtime.isRunningTests else { return }
        discovery.onFound = { [weak self] device in
            Task { @MainActor in
                self?.noteDiscovered(device)
            }
        }
        discovery.onScanning = { [weak self] scanning in
            Task { @MainActor in
                self?.isScanning = scanning
            }
        }
        discovery.onLog = { [weak self] line in
            Task { @MainActor in
                self?.logDiagnostic(line)
            }
        }
        discovery.start()
        guard let device = activeDevice else {
            statusText = "No TV selected"
            return
        }
        quietLaunch = true
        launchRetries = 0
        linkState = .connecting
        statusText = "Connecting to \(displayName(for: device))…"
        launchTask?.cancel()
        launchTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, !Task.isCancelled else { return }
            self.connect(device, resetAttempts: true)
        }
    }

    func beginAddTV() {
        addSetupError = nil
        showAddTV = true
        prepareAddScan()
    }

    /// Keeps TVs already found. Clearing here used to wipe a Samsung the background scan had just seen.
    func prepareAddScan() {
        rescan()
    }

    func restartAddScan() {
        discovered.removeAll()
        rescan()
    }

    func logDiagnostic(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        diagnosticLog.append("\(DiagnosticClock.stamp()) \(trimmed)")
        if diagnosticLog.count > 400 {
            diagnosticLog.removeFirst(diagnosticLog.count - 400)
        }
    }

    func connectFound(_ found: TVDevice, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let display = trimmed.isEmpty ? TVDisplayName.suggestion(brand: found.brand, discovered: found.name) : trimmed
        var device = found
        device.name = display
        friendlyNames[device.id] = display
        store.saveNames(friendlyNames)
        addSetupError = nil
        connectFromAdd = true
        upsert(device, selectIfIdle: false)
        select(fresh(device))
    }

    func select(_ device: TVDevice) {
        if device.id == activeID && (linkState == .connected || linkState == .connecting || linkState == .pairing) {
            return
        }
        quietLaunch = false
        launchTask?.cancel()
        connect(device, resetAttempts: true)
    }

    func retry() {
        quietLaunch = false
        launchTask?.cancel()
        guard let device = activeDevice else {
            rescan()
            return
        }
        connect(device, resetAttempts: true)
    }

    func rescan() {
        guard !Runtime.isRunningTests else { return }
        isScanning = true
        statusText = devices.isEmpty ? "Looking for TVs on Wi-Fi…" : statusText
        discovery.rescan()
    }

    func press(_ key: RemoteKey) {
        guard let device = activeDevice else { return }
        if device.brand.support == .planned {
            linkState = .unavailable
            statusText = plannedCopy(device.brand)
            return
        }
        if key == .ok {
            Haptics.firmTap()
        } else {
            Haptics.tap()
        }
        controller?.press(key)
    }

    func launch(_ shortcut: AppShortcut) {
        guard let device = activeDevice, device.brand.support != .planned else { return }
        Haptics.tap()
        controller?.launch(shortcut)
    }

    func openInputs() {
        guard let device = activeDevice else { return }
        Haptics.tap()
        if device.brand.support == .planned {
            linkState = .unavailable
            statusText = plannedCopy(device.brand)
            return
        }
        if !device.brand.usesInputSheet {
            controller?.press(.input)
            return
        }
        controller?.refreshInputs()
        showInputs = true
    }

    func select(input: TVInput) {
        Haptics.tap()
        controller?.select(input: input)
        showInputs = false
    }

    func openKeyboard() {
        guard let device = activeDevice else { return }
        guard device.brand.supportsKeyboard else {
            statusText = "Keyboard entry isn't available on \(device.brand.displayName)."
            return
        }
        Haptics.tap()
        showKeyboard = true
    }

    func sendKeyboardText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Haptics.tap()
        controller?.sendText(trimmed)
    }

    func deleteBackward() {
        Haptics.tap()
        controller?.deleteBackward()
    }

    func submitPairing() {
        pairingError = nil
        let value = pairingDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        controller?.submitPairing(value)
    }

    func cancelPairing() {
        pairing = nil
        pairingError = nil
        connectGeneration += 1
        controller?.disconnect()
        controller = nil
        linkState = .idle
        statusText = "Pairing cancelled"
    }

    func power() {
        guard let device = activeDevice else { return }
        if device.brand.support == .planned {
            linkState = .unavailable
            statusText = plannedCopy(device.brand)
            return
        }
        Haptics.firmTap()
        if device.brand == .lg {
            powerLG(device)
            return
        }
        if linkState == .connected {
            suppressReconnect = true
            controller?.press(.powerOff)
            linkState = .idle
            lastPowerSummary = "turning off"
            statusText = "Turning off \(displayName(for: device))"
            return
        }
        suppressReconnect = false
        let macs = device.wakeAddresses
        if !macs.isEmpty {
            var reports: [String] = []
            for mac in macs {
                let delivery = WakeSender.send(mac: mac, host: device.host)
                reports.append("\(mac) \(delivery.line)")
            }
            lastWakeSummary = reports.joined(separator: " | ")
            lastWakeAt = Date()
            logDiagnostic("Wake \(lastWakeSummary)")
        }
        controller?.press(.powerOn)
        lastPowerSummary = "power on sent"
        statusText = "Power on sent to \(displayName(for: device))"
        let generation = connectGeneration
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, self.connectGeneration == generation else { return }
            self.connect(device, resetAttempts: true)
        }
    }

    private func powerLG(_ device: TVDevice) {
        guard !device.wakeAddresses.isEmpty else {
            linkState = .notFound
            lastPowerSummary = "no MAC"
            statusText = "Turn the LG on once and connect so Wake-on-LAN can remember its MAC address."
            return
        }
        if linkState != .connected {
            beginWake(device, reconnect: true)
            return
        }
        statusText = "Checking the LG…"
        controller?.handlePower { [weak self] action in
            Task { @MainActor in
                guard let self else { return }
                switch action {
                case .turnOff:
                    self.suppressReconnect = true
                    self.linkState = .idle
                    self.lastPowerSummary = "turning off"
                    self.statusText = "Turning off \(self.displayName(for: device))"
                case .screenOn:
                    self.showScreenAndWake(device)
                case .wake:
                    self.beginWake(device, reconnect: true)
                }
            }
        }
    }

    /// Quick Start can keep a socket while the picture is off. Wake anyway, and turn the screen on without dropping that socket.
    private func showScreenAndWake(_ device: TVDevice) {
        controller?.showScreen()
        beginWake(device, reconnect: false)
    }

    private func beginWake(_ device: TVDevice, reconnect: Bool) {
        wakeTask?.cancel()
        finishWakeConnect(false)
        launchTask?.cancel()
        quietLaunch = false
        let macs = device.wakeAddresses
        guard !macs.isEmpty else { return }
        lastWakeAt = Date()
        lastPowerSummary = "waking"
        statusText = LGWakeCopy.waking
        if reconnect {
            suppressReconnect = false
            linkState = .reconnecting
            armScreenWake = true
            wakeInProgress = true
            connectGeneration += 1
            controller?.disconnect()
            controller = nil
        }
        logDiagnostic("Waking \(macs.joined(separator: ", ")) at \(device.host)")
        wakePoll = 0
        let timing = LGWakeTiming.live
        wakeTask = Task { [weak self] in
            guard let self else { return }
            let runner = LGWakeRunner(
                timing: timing,
                now: { Date() },
                sleep: { nanoseconds in
                    try? await Task.sleep(nanoseconds: nanoseconds)
                },
                isCancelled: { Task.isCancelled },
                isConnected: { self.linkState == .connected || self.linkState == .pairing },
                sendBurst: { burst in
                    var reports: [String] = []
                    for mac in macs {
                        let delivery = WakeSender.send(mac: mac, host: device.host, repeats: 1)
                        reports.append("\(mac) \(delivery.line)")
                    }
                    self.lastWakeSummary = reports.joined(separator: " | ")
                    self.logDiagnostic("Wake burst \(burst + 1): \(self.lastWakeSummary)")
                },
                portOpen: {
                    self.wakePoll += 1
                    let secure = await TCPProbe.isOpen(
                        host: device.host,
                        port: UInt16(LGSSAP.securePort),
                        timeout: timing.probeTimeout
                    )
                    let plain = secure ? false : await TCPProbe.isOpen(
                        host: device.host,
                        port: UInt16(LGSSAP.plainPort),
                        timeout: timing.probeTimeout
                    )
                    self.logDiagnostic("Wake poll \(self.wakePoll): \(secure || plain ? "socket open" : "still closed")")
                    return secure || plain
                },
                connectAndWait: {
                    self.armScreenWake = true
                    self.connect(device, resetAttempts: true, keepWake: true)
                    return await self.waitForWakeConnect(timeout: timing.connectWaitNanoseconds)
                }
            )
            let result = await runner.run(reconnect: reconnect)
            guard !Task.isCancelled else { return }
            self.finishWake(result, device: device)
        }
    }

    private func finishWake(_ result: LGWakeResult, device: TVDevice) {
        finishWakeConnect(linkState == .connected || linkState == .pairing)
        wakeInProgress = false
        switch result {
        case .connected:
            lastPowerSummary = "awake"
        case .burstsOnly, .cancelled:
            break
        case .gaveUp:
            connectGeneration += 1
            controller?.disconnect()
            controller = nil
            linkState = .notFound
            lastPowerSummary = "wake failed"
            statusText = LGWakeCopy.failed
            logDiagnostic("LG wake window ended before \(displayName(for: device)) answered.")
        }
    }

    private func waitForWakeConnect(timeout: UInt64) async -> Bool {
        if linkState == .connected || linkState == .pairing { return true }
        wakeConnectToken += 1
        let token = wakeConnectToken
        return await withCheckedContinuation { continuation in
            let once = OnceResume(continuation)
            wakeConnectOnce = once
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: timeout)
                guard let self, self.wakeConnectToken == token else { return }
                self.finishWakeConnect(false)
            }
        }
    }

    private func finishWakeConnect(_ success: Bool) {
        guard let once = wakeConnectOnce else { return }
        wakeConnectOnce = nil
        wakeConnectToken += 1
        once.resume(success)
    }

    func saveEnteredMAC(_ raw: String) -> String? {
        guard activeDevice != nil else { return "Add the TV first." }
        guard let mac = MACAddress.normalize(raw) else {
            return "Enter a MAC like AA:BB:CC:DD:EE:FF."
        }
        updateActive { device in
            if device.macAddress == nil || device.macAddress == mac {
                device.macAddress = mac
                if device.enteredMAC == mac {
                    device.enteredMAC = nil
                }
            } else {
                device.enteredMAC = mac
            }
        }
        let both = activeDevice?.wakeAddresses.joined(separator: " and ") ?? mac
        logDiagnostic("MAC entered on this phone: \(mac). Waking \(both).")
        statusText = "Saved MAC \(mac)"
        return nil
    }

    func forgetActive() {
        guard let device = activeDevice else { return }
        wakeTask?.cancel()
        wakeTask = nil
        wakeInProgress = false
        finishWakeConnect(false)
        reconnectTask?.cancel()
        connectGeneration += 1
        controller?.disconnect()
        controller = nil
        secrets.set(nil, for: SecretAccount.lgClientKey(device.id))
        secrets.set(nil, for: SecretAccount.samsungToken(device.id))
        secrets.set(nil, for: SecretAccount.samsungEncrypted(device.id))
        secrets.set(nil, for: SecretAccount.sonyPSK(device.id))
        secrets.set(nil, for: SecretAccount.vizioAuth(device.id))
        secrets.set(nil, for: SecretAccount.androidCert(device.id))
        secrets.set(nil, for: SecretAccount.androidPaired(device.id))
        PersistentRSAKey.delete(tag: "android.key.\(device.id)")
        PersistentRSAKey.delete(tag: "adb.key.\(device.id)")
        devices.removeAll { $0.id == device.id }
        friendlyNames[device.id] = nil
        refreshResolvedNames()
        activeID = devices.first?.id
        pairing = nil
        inputs = []
        persist()
        if let next = activeDevice {
            connect(next, resetAttempts: true)
        } else {
            linkState = .idle
            statusText = "No TV selected"
        }
    }

    func addManual(host: String, name: String, brand: TVBrand?) async -> String? {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard LocalIPv4.isValidIPv4(trimmed) else {
            return "Enter an IPv4 address, for example 192.168.1.20."
        }
        let chosen = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let brand {
            guard brand.isOffered else {
                return "This app doesn't control that TV."
            }
            let device = TVDevice.make(
                name: chosen.isEmpty ? TVDisplayName.suggestion(brand: brand, discovered: nil) : chosen,
                host: trimmed,
                brand: brand
            )
            if !chosen.isEmpty {
                friendlyNames[device.id] = chosen
                store.saveNames(friendlyNames)
            }
            upsert(device, selectIfIdle: false)
            showManualAdd = false
            showAdvanced = false
            connectFromAdd = true
            select(fresh(device))
            return nil
        }
        linkState = .connecting
        statusText = "Looking for a TV at \(trimmed)…"
        if let found = await PortProbe.identify(host: trimmed, timeout: 0.85, suggestedName: chosen.isEmpty ? nil : chosen) {
            guard found.brand.isOffered else {
                linkState = .idle
                return "This app doesn't control that TV."
            }
            var device = found
            if !chosen.isEmpty {
                device.name = chosen
                friendlyNames[device.id] = chosen
                store.saveNames(friendlyNames)
            }
            upsert(device, selectIfIdle: false)
            showManualAdd = false
            showAdvanced = false
            connectFromAdd = true
            select(fresh(device))
            return nil
        }
        linkState = .notFound
        statusText = "No TV found at \(trimmed)."
        return "No TV answered at \(trimmed). Check the address, or pick the brand yourself."
    }

    private func fresh(_ device: TVDevice) -> TVDevice {
        devices.first { $0.id == device.id } ?? device
    }

    private func connect(_ device: TVDevice, resetAttempts: Bool, keepWake: Bool = false) {
        if !keepWake {
            wakeTask?.cancel()
            wakeTask = nil
            wakeInProgress = false
            finishWakeConnect(false)
        }
        if resetAttempts {
            reconnectAttempt = 0
            reconnectTask?.cancel()
            reconnectTask = nil
        }
        suppressReconnect = false
        connectGeneration += 1
        let generation = connectGeneration
        controller?.disconnect()
        inputs = []
        activeID = device.id
        pairing = nil
        persist()

        if device.brand.support == .planned {
            controller = nil
            linkState = .unavailable
            statusText = plannedCopy(device.brand)
            return
        }

        linkState = .connecting
        statusText = keepWake ? LGWakeCopy.waking : "Connecting to \(displayName(for: device))…"
        let created = ControllerFactory.make(brand: device.brand)
        controller = created
        created.onEvent = { [weak self] event in
            Task { @MainActor in
                guard let self, self.connectGeneration == generation else { return }
                self.handle(event)
            }
        }
        created.connect(device: device, secrets: secrets)
    }

    private func handle(_ event: ControllerEvent) {
        switch event {
        case .connected:
            reconnectAttempt = 0
            suppressReconnect = false
            pairing = nil
            pairingError = nil
            linkState = .connected
            statusText = "Connected"
            quietLaunch = false
            launchRetries = 0
            finishWakeConnect(true)
            if connectFromAdd {
                connectFromAdd = false
                addSetupError = nil
                showAddTV = false
                if let device = activeDevice {
                    showBanner(displayName(for: device))
                }
            }
            considerRenamePrompt()
            if armScreenWake, activeDevice?.brand == .lg {
                armScreenWake = false
                statusText = "Waking TV…"
                controller?.showScreen()
            }
        case let .notFound(message):
            if LGWakeBanner.shouldSuppressConnectFailure(wakeInProgress: wakeInProgress) {
                finishWakeConnect(false)
                linkState = .reconnecting
                statusText = LGWakeCopy.waking
                logDiagnostic("LG handshake missed while waking. \(message)")
                return
            }
            if quietLaunch, !connectFromAdd, let device = activeDevice {
                continueQuietLaunch(device, message: message)
                return
            }
            showNotFound(message)
        case let .connectionLost(message):
            if connectFromAdd {
                connectFromAdd = false
                addSetupError = message
                linkState = .notFound
                statusText = message
                return
            }
            if LGWakeBanner.shouldSuppressConnectFailure(wakeInProgress: wakeInProgress) {
                finishWakeConnect(false)
                linkState = .reconnecting
                statusText = LGWakeCopy.waking
                logDiagnostic("LG socket dropped while waking. \(message)")
                return
            }
            if suppressReconnect {
                linkState = .idle
                statusText = "Turned off"
                return
            }
            scheduleReconnect(fallback: message)
        case let .pairingRequired(kind):
            finishWakeConnect(true)
            linkState = .pairing
            pairingError = nil
            statusText = pairingStatus(kind)
            if pairing?.kind != kind {
                pairingDraft = ""
                pairing = PairingRequest(kind: kind)
            }
        case let .pairingRejected(text):
            linkState = .pairing
            pairingError = text
            pairingDraft = ""
            statusText = text
        case let .inputs(found):
            var seen = Set<String>()
            inputs = found.filter { seen.insert($0.id).inserted }
        case let .learnedMAC(mac):
            guard let normalized = MACAddress.normalize(mac) else { return }
            var previous: String?
            updateActive { device in
                previous = device.macAddress
                device.rememberReportedMAC(normalized)
            }
            let entered = activeDevice?.enteredMAC
            if previous != normalized {
                if let entered, entered != normalized {
                    logDiagnostic("TV reported MAC \(normalized). Saved it for wake. Also waking \(entered).")
                } else {
                    logDiagnostic("TV reported MAC \(normalized). Saved it for wake.")
                }
            }
        case let .learnedName(name):
            guard !name.isEmpty, let id = activeID, friendlyNames[id] == nil else { return }
            updateActive { device in
                device.name = name
            }
            refreshResolvedNames()
            if showRename, renameID == id, renameDraft == renameBaseline {
                let updated = displayName(forID: id)
                renameDraft = updated
                renameBaseline = updated
            }
        case .apps:
            break
        case let .message(text):
            statusText = text
        case let .diagnostic(line):
            logDiagnostic(line)
        }
    }

    private func showNotFound(_ message: String) {
        quietLaunch = false
        pairing = nil
        linkState = .notFound
        statusText = message
        if connectFromAdd {
            connectFromAdd = false
            addSetupError = message
        }
    }

    /// The first open often fails before Wi-Fi permission or the path is ready. Retry quietly, then look the TV up again, before showing an error.
    private func continueQuietLaunch(_ device: TVDevice, message: String) {
        launchRetries += 1
        logDiagnostic("Open attempt \(launchRetries) did not connect. \(message)")
        if launchRetries <= 3 {
            linkState = .connecting
            statusText = "Connecting to \(displayName(for: device))…"
            let delay = UInt64(launchRetries) * 2_000_000_000
            launchTask?.cancel()
            launchTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: delay)
                guard let self, !Task.isCancelled, self.quietLaunch, self.linkState != .connected else { return }
                self.connect(device, resetAttempts: true)
            }
            return
        }
        if launchRetries == 4 {
            linkState = .connecting
            statusText = "Looking for the TV again…"
            logDiagnostic("Saved address \(device.host) did not answer. Scanning again.")
            discovery.rescan()
            launchTask?.cancel()
            launchTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self, !Task.isCancelled, self.quietLaunch, self.linkState != .connected else { return }
                if let found = self.discovered.first(where: { $0.brand == device.brand }) {
                    let next = self.retarget(device, to: found)
                    self.connect(next, resetAttempts: true)
                    return
                }
                self.showNotFound(message)
            }
            return
        }
        showNotFound(message)
    }

    private func retarget(_ saved: TVDevice, to found: TVDevice) -> TVDevice {
        guard found.host != saved.host else { return saved }
        logDiagnostic("TV address changed from \(saved.host) to \(found.host)")
        updateActive { device in
            device.host = found.host
            if device.macAddress == nil {
                device.macAddress = found.macAddress
            }
        }
        return activeDevice ?? saved
    }

    private func scheduleReconnect(fallback: String) {
        guard let device = activeDevice else { return }
        reconnectAttempt += 1
        if reconnectAttempt > 4 {
            linkState = .lost
            statusText = "Couldn't reconnect to \(displayName(for: device)). Check that the TV is on and this phone is on the same Wi-Fi."
            return
        }
        linkState = .reconnecting
        statusText = "Connection lost. Reconnecting…"
        _ = fallback
        let delay = UInt64(reconnectAttempt) * 1_000_000_000
        let generation = connectGeneration
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.connectGeneration == generation else { return }
                self.connect(device, resetAttempts: false)
            }
        }
    }

    func displayName(for device: TVDevice) -> String {
        let raw = resolvedNames[device.id] ?? TVDisplayName.suggestion(brand: device.brand, discovered: device.name)
        if device.brand == .samsung, let stripped = TVDisplayName.withoutTVTag(raw), !stripped.isEmpty {
            return stripped
        }
        return raw
    }

    var visibleShortcuts: [AppShortcut] {
        shortcutLayout.visibleShortcuts()
    }

    var hiddenShortcuts: [AppShortcut] {
        shortcutLayout.hiddenShortcuts()
    }

    func beginRename(for device: TVDevice? = nil) {
        guard let device = device ?? activeDevice else { return }
        renameID = device.id
        let current = displayName(for: device)
        renameDraft = current
        renameBaseline = current
        showRename = true
    }

    func saveRename() {
        guard let id = renameID ?? activeID else { return }
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        friendlyNames[id] = trimmed
        store.saveNames(friendlyNames)
        refreshResolvedNames()
        showRename = false
    }

    func dismissRename() {
        if let id = renameID, friendlyNames[id] == nil, let device = devices.first(where: { $0.id == id }) {
            friendlyNames[id] = displayName(for: device)
            store.saveNames(friendlyNames)
            refreshResolvedNames()
        }
        showRename = false
    }

    func moveShortcut(_ slug: String, before target: String) {
        shortcutLayout = shortcutLayout.moving(slug, before: target)
        store.saveShortcuts(shortcutLayout)
    }

    func setShortcut(_ slug: String, hidden: Bool) {
        shortcutLayout = shortcutLayout.setting(slug, hidden: hidden)
        store.saveShortcuts(shortcutLayout)
    }

    private func considerRenamePrompt() {
        guard let device = activeDevice, friendlyNames[device.id] == nil, !showRename else { return }
        beginRename(for: device)
    }

    private func displayName(forID id: String) -> String {
        guard let device = devices.first(where: { $0.id == id }) else { return "" }
        return displayName(for: device)
    }

    private func refreshResolvedNames() {
        var taken = Set<String>()
        var result: [String: String] = [:]
        for device in devices {
            if let saved = friendlyNames[device.id], !saved.isEmpty {
                result[device.id] = saved
                taken.insert(saved)
            }
        }
        for device in devices where result[device.id] == nil {
            let unique = TVDisplayName.unique(
                TVDisplayName.suggestion(brand: device.brand, discovered: device.name),
                taken: taken
            )
            result[device.id] = unique
            taken.insert(unique)
        }
        resolvedNames = result
    }

    private func noteDiscovered(_ found: TVDevice) {
        guard found.brand.isOffered else { return }
        if let index = discovered.firstIndex(where: { $0.id == found.id }) {
            discovered[index] = found
        } else {
            discovered.append(found)
        }
        guard let saved = devices.firstIndex(where: { $0.id == found.id }) else { return }
        if devices[saved].macAddress == nil {
            devices[saved].macAddress = found.macAddress
        }
        if devices[saved].modelName == nil {
            devices[saved].modelName = found.modelName
        }
        persist()
    }

    private func showBanner(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        connectedBanner = trimmed
        Haptics.success()
        bannerTask?.cancel()
        bannerTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            self?.connectedBanner = nil
        }
    }

    private func upsert(_ found: TVDevice, selectIfIdle: Bool = true) {
        guard found.brand.isOffered else { return }
        if let index = devices.firstIndex(where: { $0.id == found.id }) {
            var current = devices[index]
            if current.name.isEmpty || current.name == current.brand.displayName {
                current.name = found.name
            }
            if current.macAddress == nil {
                current.macAddress = found.macAddress
            }
            if let model = found.modelName {
                current.modelName = model
            }
            current.lastSeen = Date()
            devices[index] = current
        } else {
            var created = found
            created.lastSeen = Date()
            devices.append(created)
        }
        refreshResolvedNames()
        persist()
        if selectIfIdle, activeID == nil, let device = devices.first(where: { $0.id == found.id }) {
            select(device)
        }
    }

    private func updateActive(_ change: (inout TVDevice) -> Void) {
        guard let id = activeID, let index = devices.firstIndex(where: { $0.id == id }) else { return }
        change(&devices[index])
        refreshResolvedNames()
        persist()
    }

    private func persist() {
        store.save(LibrarySnapshot(devices: devices, lastDeviceID: activeID))
    }

    private func pairingStatus(_ kind: PairingKind) -> String {
        switch kind {
        case let .acceptOnTV(text): return text
        case let .pin(text): return text
        case let .code(text): return text
        case let .psk(text): return text
        }
    }

    private func plannedCopy(_ brand: TVBrand) -> String {
        "Controls for \(brand.displayName) aren't available in this version."
    }
}

enum DiagnosticClock {
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    static func stamp() -> String {
        stamp(Date())
    }

    static func stamp(_ date: Date) -> String {
        formatter.string(from: date)
    }
}
