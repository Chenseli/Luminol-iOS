import Foundation
import CoreBluetooth
import CoreLocation
import Combine
import UIKit

/// Central BLE + GPS orchestrator for Luminol DC-S5 `geotag.s5p`.
///
/// Key iOS background reliability guarantees:
/// 1. `CBCentralManagerOptionRestoreIdentifierKey` enables CoreBluetooth State Preservation
///    and Restoration so `bluetoothd` wakes or relaunches this app when the camera boots.
/// 2. Pending `central.connect(peripheral, options: nil)` without active scanning lets iOS
///    hardware wait indefinitely at near-zero power for the DC-S5's fixed Public BD_ADDR.
///    If CoreBluetooth's peripheral cache is ever cleared (e.g. after iPhone reboot), falls
///    back to a filtered Service UUID scan to recover automatically.
/// 3. GPS is strictly gated on an active BLE connection: 0% GPS battery drain while camera is OFF.
/// 4. Stationary keepalive + camera `NEED_FIX` notifications (with 5 s indoor fallback) prevent
///    the 180 s EXIF expiry without spamming the radio while standing still.
final class BLEGeotagManager: NSObject, ObservableObject {
    static let shared = BLEGeotagManager()

    private static let restoreIdentifier = "com.lumimod.luminol.geotag.central"
    private static let kSavedCameraID    = "luminol.geo.cameraUUID"
    private static let kSavedCameraName  = "luminol.geo.cameraName"
    private static let kPowerMode        = "luminol.geo.powerMode"
    private static let kAutoClockSync    = "luminol.geo.autoClockSync"
    private static let kAutoReconnect    = "luminol.geo.autoReconnect"
    private static let kDebugMode        = "luminol.geo.debugMode"
    private static let kAppLanguage      = "luminol.geo.language"

    // MARK: - Published UI State

    @Published private(set) var phase: ConnectionPhase = .unpaired
    @Published private(set) var bluetoothState: CBManagerState = .unknown
    @Published private(set) var locationAuth: CLAuthorizationStatus = .notDetermined
    @Published private(set) var needsLocationSettings: Bool = false
    @Published private(set) var discoveredCameras: [DiscoveredCamera] = []

    @Published private(set) var savedCameraID: UUID?
    @Published private(set) var savedCameraName: String?

    @Published var powerMode: SyncPowerMode {
        didSet {
            UserDefaults.standard.set(powerMode.rawValue, forKey: Self.kPowerMode)
            locationService.applyMode(powerMode)
            let m = powerMode
            bleQueue.async { [weak self] in self?.blePowerMode = m }
            appendLog("Power mode -> \(powerMode.title) (\(powerMode.subtitle))")
        }
    }

    @Published var autoClockSync: Bool {
        didSet {
            UserDefaults.standard.set(autoClockSync, forKey: Self.kAutoClockSync)
            let v = autoClockSync
            bleQueue.async { [weak self] in self?.bleAutoClockSync = v }
            appendLog("Auto clock sync -> \(v ? "ON" : "OFF")")
        }
    }

    @Published var autoReconnect: Bool {
        didSet {
            UserDefaults.standard.set(autoReconnect, forKey: Self.kAutoReconnect)
            let v = autoReconnect
            bleQueue.async { [weak self] in
                guard let self else { return }
                self.bleAutoReconnect = v
                if v {
                    self.armPendingReconnect()
                } else {
                    self.stopFallbackScanIfNeeded()
                    if let p = self.activePeripheral, p.state != .connected {
                        self.centralManager.cancelPeripheralConnection(p)
                        self.publishPeripheralState(p)
                        DispatchQueue.main.async { self.phase = .unpaired }
                    }
                }
            }
            appendLog("Auto reconnect -> \(v ? "ON" : "OFF")")
        }
    }

    @Published var debugMode: Bool {
        didSet {
            UserDefaults.standard.set(debugMode, forKey: Self.kDebugMode)
        }
    }

    @Published var appLanguage: AppLanguage {
        didSet {
            UserDefaults.standard.set(appLanguage.rawValue, forKey: Self.kAppLanguage)
        }
    }

    // Live Sync & Telemetry State
    @Published private(set) var cameraStatus: GeotagProtocol.CameraStatus?
    @Published private(set) var lastLocation: CLLocation?
    @Published private(set) var lastFixSentAt: Date?
    @Published private(set) var lastFixReason: String = "-"
    @Published private(set) var lastClockSentAt: Date?
    @Published private(set) var lastStatusRxAt: Date?
    @Published private(set) var lastStatusCmd: String = "-"
    @Published private(set) var totalFixesSent: Int = 0
    @Published private(set) var totalClocksSent: Int = 0
    @Published private(set) var logs: [SyncLogEntry] = []

    // Rich Diagnostics State (for field testing)
    @Published private(set) var connectedAt: Date?
    @Published private(set) var disconnectedAt: Date?
    @Published private(set) var lastDisconnectReason: String = "-"
    @Published private(set) var peripheralStateLabel: String = "None"
    @Published private(set) var lastRSSI: Int?
    @Published private(set) var isFallbackScanActive: Bool = false
    @Published private(set) var isNotifySubscribed: Bool = false
    @Published private(set) var maxWriteNoRespLen: Int = 0
    @Published private(set) var gattCharsReady: String = "---"
    @Published private(set) var reconnectCount: Int = 0
    @Published private(set) var restoreCount: Int = 0
    @Published private(set) var gpsRunning: Bool = false
    @Published private(set) var lastRawAccuracy: Double?
    @Published private(set) var lastRawAt: Date?
    @Published private(set) var gpsFilteredCount: Int = 0
    @Published private(set) var lastFilterReason: String = "-"

    // MARK: - Private BLE / Location State

    private let bleQueue = DispatchQueue(label: "com.lumimod.luminol.ble", qos: .utility)
    private var centralManager: CBCentralManager!
    private let locationService = LocationSyncService()

    private var activePeripheral: CBPeripheral?
    private var discoveredPeripherals: [UUID: CBPeripheral] = [:]
    private var gpsFixChar: CBCharacteristic?
    private var timeSyncChar: CBCharacteristic?
    private var camStatusChar: CBCharacteristic?

    private var latestLocation: CLLocation?
    private var blePowerMode: SyncPowerMode = .eco
    private var bleAutoClockSync: Bool = true
    private var bleAutoReconnect: Bool = true
    private var bleSavedCameraID: UUID?
    private var bleSavedCameraName: String?
    private var isFallbackScanning: Bool = false
    private var isManualScanning: Bool = false

    private var lastSentLocation: CLLocation?
    private var lastSentDate: Date?
    private var lastClockSyncDate: Date?
    private var keepaliveTimer: DispatchSourceTimer?
    private var needFixFallbackWork: DispatchWorkItem?
    private var tzObserver: NSObjectProtocol?

    private override init() {
        let ud = UserDefaults.standard
        if let rawMode = ud.string(forKey: Self.kPowerMode),
           let parsed = SyncPowerMode(rawValue: rawMode) {
            self.powerMode = parsed
            self.blePowerMode = parsed
        } else {
            self.powerMode = .eco
            self.blePowerMode = .eco
        }
        let clk = ud.object(forKey: Self.kAutoClockSync) as? Bool ?? true
        let reconn = ud.object(forKey: Self.kAutoReconnect) as? Bool ?? true
        let dbg = ud.object(forKey: Self.kDebugMode) as? Bool ?? false
        let lang = ud.string(forKey: Self.kAppLanguage).flatMap(AppLanguage.init(rawValue:)) ?? .system
        self.autoClockSync = clk
        self.autoReconnect = reconn
        self.debugMode = dbg
        self.appLanguage = lang
        self.bleAutoClockSync = clk
        self.bleAutoReconnect = reconn

        if let idStr = ud.string(forKey: Self.kSavedCameraID), let uuid = UUID(uuidString: idStr) {
            let nm = ud.string(forKey: Self.kSavedCameraName) ?? "Luminol-S5"
            self.savedCameraID = uuid
            self.savedCameraName = nm
            self.bleSavedCameraID = uuid
            self.bleSavedCameraName = nm
        }

        super.init()

        locationService.applyMode(powerMode)
        locationAuth = locationService.authorizationStatus
        needsLocationSettings = locationService.needsManualSettingsUpgrade

        locationService.onAuthorizationChange = { [weak self] status in
            DispatchQueue.main.async {
                guard let self else { return }
                self.locationAuth = status
                self.needsLocationSettings = self.locationService.needsManualSettingsUpgrade
                if self.phase.isConnected && (status == .authorizedAlways || status == .authorizedWhenInUse) {
                    self.locationService.start()
                    self.gpsRunning = self.locationService.isRunning
                }
            }
        }
        locationService.onLocationUpdate = { [weak self] loc in
            self?.handleNewLocation(loc)
        }
        locationService.onRawSample = { [weak self] loc, accepted, reason in
            DispatchQueue.main.async {
                guard let self else { return }
                self.lastRawAccuracy = loc.horizontalAccuracy
                self.lastRawAt = loc.timestamp
                self.gpsFilteredCount = self.locationService.filteredCount
                if !accepted {
                    self.lastFilterReason = reason
                }
            }
            if !accepted {
                self?.appendLog("GPS drop (\(reason))")
            }
        }
        locationService.onError = { [weak self] err in
            self?.appendLog("GPS error: \(err.localizedDescription)")
        }
        locationService.onDebugLog = { [weak self] msg in
            self?.appendLog(msg)
        }

        tzObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.NSSystemTimeZoneDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.phase.isConnected, self.autoClockSync else { return }
            self.appendLog("Timezone changed -> syncing camera clock")
            self.bleQueue.async { self.sendTimeSync(force: true) }
        }

        centralManager = CBCentralManager(
            delegate: self,
            queue: bleQueue,
            options: [
                CBCentralManagerOptionRestoreIdentifierKey: Self.restoreIdentifier,
                CBCentralManagerOptionShowPowerAlertKey: true
            ]
        )
    }

    deinit {
        if let tzObserver { NotificationCenter.default.removeObserver(tzObserver) }
        stopKeepaliveTimer()
    }

    // MARK: - Public Actions

    func requestLocationPermission() {
        locationService.requestAlwaysPermission()
        DispatchQueue.main.async {
            self.needsLocationSettings = self.locationService.needsManualSettingsUpgrade
        }
    }

    func startScan() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            guard self.centralManager.state == .poweredOn else {
                self.appendLog("Scan skipped: BT state=\(Self.btStateLabel(self.centralManager.state))")
                return
            }
            self.isManualScanning = true
            self.isFallbackScanning = false
            DispatchQueue.main.async {
                self.isFallbackScanActive = false
                self.discoveredCameras.removeAll()
                self.phase = .scanning
            }
            self.discoveredPeripherals.removeAll()
            self.centralManager.scanForPeripherals(
                withServices: [GeotagProtocol.serviceUUID],
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
            )
            self.appendLog("Manual scan started (svc=7C4E0001...)")
        }
    }

    func stopScan() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.isManualScanning = false
            if !self.isFallbackScanning {
                self.centralManager.stopScan()
            }
            DispatchQueue.main.async {
                if self.phase == .scanning {
                    self.phase = (self.savedCameraID != nil) ? .waitingForCamera : .unpaired
                }
            }
        }
    }

    func selectAndConnect(cameraID: UUID) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.isManualScanning = false
            self.isFallbackScanning = false
            self.centralManager.stopScan()
            DispatchQueue.main.async { self.isFallbackScanActive = false }
            guard let peripheral = self.discoveredPeripherals[cameraID]
                    ?? self.centralManager.retrievePeripherals(withIdentifiers: [cameraID]).first else {
                self.appendLog("Camera not found in CoreBluetooth cache")
                return
            }
            let name = peripheral.name ?? self.discoveredCameras.first(where: { $0.id == cameraID })?.name ?? "Luminol-S5"
            self.persistCamera(id: peripheral.identifier, name: name)
            self.connectPeripheral(peripheral)
        }
    }

    func reconnectSavedCamera() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.appendLog("Manual reconnect requested")
            if let p = self.activePeripheral, p.state == .connecting {
                self.centralManager.cancelPeripheralConnection(p)
                self.activePeripheral = nil
            }
            self.armPendingReconnect(allowFallbackScan: true)
        }
    }

    func forgetCamera() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.isManualScanning = false
            self.isFallbackScanning = false
            self.centralManager.stopScan()
            if let p = self.activePeripheral {
                self.centralManager.cancelPeripheralConnection(p)
            }
            self.activePeripheral = nil
            self.gpsFixChar = nil
            self.timeSyncChar = nil
            self.camStatusChar = nil
            self.bleSavedCameraID = nil
            self.bleSavedCameraName = nil
            self.stopKeepaliveTimer()
            self.needFixFallbackWork?.cancel()
            self.needFixFallbackWork = nil
            DispatchQueue.main.async {
                self.locationService.stop()
                self.gpsRunning = false
                self.savedCameraID = nil
                self.savedCameraName = nil
                self.cameraStatus = nil
                self.isFallbackScanActive = false
                self.isNotifySubscribed = false
                self.gattCharsReady = "---"
                self.peripheralStateLabel = "None"
                self.phase = .unpaired
                UserDefaults.standard.removeObject(forKey: Self.kSavedCameraID)
                UserDefaults.standard.removeObject(forKey: Self.kSavedCameraName)
            }
            self.appendLog("Forgot saved camera")
        }
    }

    func syncNow() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            if let p = self.activePeripheral, p.state == .connected {
                p.readRSSI()
            }
            if self.bleAutoClockSync {
                self.sendTimeSync(force: true)
            }
            if let loc = self.latestLocation,
               abs(loc.timestamp.timeIntervalSinceNow) <= 60 {
                self.sendGPSFix(loc, reason: "manual")
            } else {
                DispatchQueue.main.async {
                    self.locationService.requestImmediateFix()
                }
                self.appendLog("Manual sync: nudged GPS for fresh fix...")
            }
            if let p = self.activePeripheral, let stChar = self.camStatusChar {
                p.readValue(for: stChar)
            }
        }
    }

    func clearCameraFix() {
        bleQueue.async { [weak self] in
            guard let self, let p = self.activePeripheral, let ch = self.gpsFixChar else { return }
            let pkt = GeotagProtocol.encodeGPSClear()
            let writeType: CBCharacteristicWriteType = ch.properties.contains(.writeWithoutResponse)
                ? .withoutResponse : .withResponse
            p.writeValue(pkt, for: ch, type: writeType)
            self.appendLog("TX clear-fix ('V') type=\(writeType == .withoutResponse ? "NR" : "RSP")")
            if let stChar = self.camStatusChar {
                p.readValue(for: stChar)
            }
        }
    }

    func clearLogs() {
        DispatchQueue.main.async {
            self.logs.removeAll()
        }
    }

    func exportLogsText() -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        var lines: [String] = []
        lines.append("=== Luminol iOS Geotag Debug Dump ===")
        lines.append("Phase: \(phase.label) | BT: \(Self.btStateLabel(bluetoothState)) | CBState: \(peripheralStateLabel)")
        lines.append("Camera: \(savedCameraName ?? "-") (\(savedCameraID?.uuidString ?? "-")) | RSSI: \(lastRSSI.map { "\($0) dBm" } ?? "-")")
        lines.append("GATT: \(gattCharsReady) | Notify: \(isNotifySubscribed) | MaxWriteNR: \(maxWriteNoRespLen) B | FallbackScan: \(isFallbackScanActive)")
        lines.append("Reconnects: \(reconnectCount) | BG Restores: \(restoreCount) | LastDisc: \(lastDisconnectReason)")
        lines.append("GPS Auth: \(LocationSyncService.authLabel(locationAuth)) | Running: \(gpsRunning) | Filtered: \(gpsFilteredCount) (\(lastFilterReason))")
        lines.append("Last GPS Sync: \(lastFixSentAt.map { df.string(from: $0) } ?? "Never") (\(lastFixReason)) | Total: \(totalFixesSent)")
        lines.append("Last CLK Sync: \(lastClockSentAt.map { df.string(from: $0) } ?? "Never") | Total: \(totalClocksSent)")
        lines.append("Last Status RX: \(lastStatusRxAt.map { df.string(from: $0) } ?? "Never") cmd=\(lastStatusCmd)")
        if let st = cameraStatus {
            lines.append("CamStatus: v\(st.protoVersion) flags=0x\(String(format: "%02X", st.flags.rawValue)) age=\(st.fixAgeSeconds.map { "\($0)s" } ?? "nil") gpsRx=\(st.gpsRxCount) clkRx=\(st.clkSyncCount)")
        }
        lines.append("--- Logs (\(logs.count)) ---")
        for e in logs {
            lines.append("[\(df.string(from: e.timestamp))] \(e.message)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Internal Connection & Adaptive Sync Logic

    private func persistCamera(id: UUID, name: String) {
        bleSavedCameraID = id
        bleSavedCameraName = name
        UserDefaults.standard.set(id.uuidString, forKey: Self.kSavedCameraID)
        UserDefaults.standard.set(name, forKey: Self.kSavedCameraName)
        DispatchQueue.main.async {
            self.savedCameraID = id
            self.savedCameraName = name
        }
    }

    private func stopFallbackScanIfNeeded() {
        guard isFallbackScanning else { return }
        isFallbackScanning = false
        if !isManualScanning {
            centralManager.stopScan()
        }
        DispatchQueue.main.async { self.isFallbackScanActive = false }
    }

    private func startFallbackScan() {
        guard centralManager.state == .poweredOn, !isManualScanning else { return }
        isFallbackScanning = true
        centralManager.scanForPeripherals(
            withServices: [GeotagProtocol.serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        DispatchQueue.main.async {
            self.isFallbackScanActive = true
            self.phase = .waitingForCamera
        }
        appendLog("CB cache miss -> fallback service scan active (7C4E0001)")
    }

    private func armPendingReconnect(allowFallbackScan: Bool = true) {
        guard centralManager.state == .poweredOn else { return }
        guard bleAutoReconnect, let savedID = bleSavedCameraID else {
            stopFallbackScanIfNeeded()
            DispatchQueue.main.async {
                if !self.phase.isConnected && self.phase != .scanning {
                    self.phase = .unpaired
                }
            }
            return
        }
        if let p = activePeripheral, (p.state == .connected || p.state == .connecting) {
            publishPeripheralState(p)
            if p.state == .connecting {
                DispatchQueue.main.async { self.phase = .waitingForCamera }
            }
            return
        }

        if let peripheral = centralManager.retrievePeripherals(withIdentifiers: [savedID]).first {
            stopFallbackScanIfNeeded()
            activePeripheral = peripheral
            peripheral.delegate = self
            publishPeripheralState(peripheral)
            DispatchQueue.main.async { self.phase = .waitingForCamera }
            // Pending zero-scan connect: bluetoothd waits indefinitely at ultra-low power
            // and wakes/relaunches the app in background the moment DC-S5 powers on.
            centralManager.connect(peripheral, options: nil)
            publishPeripheralState(peripheral)
            appendLog("Pending auto-reconnect armed for \(bleSavedCameraName ?? savedID.uuidString)")
        } else if allowFallbackScan {
            startFallbackScan()
        } else {
            DispatchQueue.main.async { self.phase = .waitingForCamera }
        }
    }

    private func connectPeripheral(_ peripheral: CBPeripheral) {
        stopFallbackScanIfNeeded()
        activePeripheral = peripheral
        peripheral.delegate = self
        DispatchQueue.main.async { self.phase = .connecting }
        centralManager.connect(peripheral, options: nil)
        publishPeripheralState(peripheral)
        appendLog("Connecting to \(peripheral.name ?? peripheral.identifier.uuidString)...")
    }

    private func handleNewLocation(_ loc: CLLocation) {
        DispatchQueue.main.async { self.lastLocation = loc }
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.latestLocation = loc
            guard let p = self.activePeripheral, p.state == .connected, self.gpsFixChar != nil else {
                return
            }
            let now = Date()
            let mode = self.blePowerMode

            if let prevDate = self.lastSentDate, let prevLoc = self.lastSentLocation {
                let dt = now.timeIntervalSince(prevDate)
                let dist = loc.distance(from: prevLoc)
                let improvedAcc = (loc.horizontalAccuracy + 8.0) < prevLoc.horizontalAccuracy

                // Throttle rapid movement updates, skip redundant stationary updates until keepalive.
                if dt < mode.minPushInterval && !improvedAcc {
                    return
                }
                if dist < mode.distanceFilterMeters && dt < mode.keepaliveInterval && !improvedAcc {
                    return
                }
            }
            self.needFixFallbackWork?.cancel()
            self.needFixFallbackWork = nil
            self.sendGPSFix(loc, reason: "move")
        }
    }

    private func sendGPSFix(_ loc: CLLocation, reason: String) {
        guard let p = activePeripheral, p.state == .connected, let ch = gpsFixChar else {
            appendLog("TX GPS skipped (\(reason)): link/char not ready")
            return
        }
        // Use current timestamp for stationary keepalive / NEED_FIX fallback so the camera
        // resets its 180 s stale timer while keeping the exact coordinate.
        let useNow = (reason == "keepalive" || reason == "need_fix" || reason == "need_fix_fallback")
        let fixTime = useNow ? Date() : loc.timestamp
        guard let pkt = GeotagProtocol.encodeGPSFix(
            latitude: loc.coordinate.latitude,
            longitude: loc.coordinate.longitude,
            altitudeMeters: loc.altitude,
            timestamp: fixTime
        ) else {
            appendLog("TX GPS encode failed (\(reason))")
            return
        }

        let writeType: CBCharacteristicWriteType = ch.properties.contains(.writeWithoutResponse)
            ? .withoutResponse : .withResponse
        p.writeValue(pkt, for: ch, type: writeType)

        let now = Date()
        lastSentLocation = loc
        lastSentDate = now
        DispatchQueue.main.async {
            self.lastFixSentAt = now
            self.lastFixReason = reason
            self.totalFixesSent += 1
        }
        let latStr = String(format: "%.4f", loc.coordinate.latitude)
        let lonStr = String(format: "%.4f", loc.coordinate.longitude)
        appendLog("TX GPS (\(reason)): \(latStr), \(lonStr) alt=\(Int(loc.altitude.rounded()))m ±\(Int(loc.horizontalAccuracy))m")
    }

    private func sendTimeSync(force: Bool) {
        guard bleAutoClockSync else { return }
        guard let p = activePeripheral, p.state == .connected, let ch = timeSyncChar else { return }
        let now = Date()
        if !force, let last = lastClockSyncDate, now.timeIntervalSince(last) < 3600 {
            return
        }
        guard let pkt = GeotagProtocol.encodeTimeSync(date: now, timeZone: .current) else { return }
        let writeType: CBCharacteristicWriteType = ch.properties.contains(.write)
            ? .withResponse : .withoutResponse
        p.writeValue(pkt, for: ch, type: writeType)
        lastClockSyncDate = now
        DispatchQueue.main.async {
            self.lastClockSentAt = now
            self.totalClocksSent += 1
        }
        let tzHours = Double(TimeZone.current.secondsFromGMT(for: now)) / 3600.0
        appendLog(String(format: "TX Time: UTC%+.1f DST=%d", tzHours, TimeZone.current.isDaylightSavingTime(for: now) ? 1 : 0))
    }

    private func startKeepaliveTimer() {
        stopKeepaliveTimer()
        let timer = DispatchSource.makeTimerSource(queue: bleQueue)
        timer.schedule(deadline: .now() + 30, repeating: 30, leeway: .seconds(5))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            guard let p = self.activePeripheral, p.state == .connected, self.gpsFixChar != nil else {
                return
            }
            let now = Date()
            if let last = self.lastSentDate, now.timeIntervalSince(last) < self.blePowerMode.keepaliveInterval {
                return
            }
            if let loc = self.latestLocation {
                self.sendGPSFix(loc, reason: "keepalive")
            } else {
                self.appendLog("Keepalive tick: waiting for first valid GPS fix")
            }
            if self.bleAutoClockSync, let lastClk = self.lastClockSyncDate, now.timeIntervalSince(lastClk) >= 4 * 3600 {
                self.sendTimeSync(force: true)
            }
        }
        timer.resume()
        keepaliveTimer = timer
    }

    private func stopKeepaliveTimer() {
        keepaliveTimer?.cancel()
        keepaliveTimer = nil
    }

    private func onServicesReady() {
        if let p = activePeripheral {
            let mtuLen = p.maximumWriteValueLength(for: .withoutResponse)
            p.readRSSI()
            DispatchQueue.main.async {
                self.maxWriteNoRespLen = mtuLen
            }
        }
        DispatchQueue.main.async {
            self.phase = .connected
            self.connectedAt = Date()
            self.locationService.start()
            self.gpsRunning = self.locationService.isRunning
        }
        startKeepaliveTimer()

        // 1. Immediately sync RTC/Timezone on connect (once per connection).
        sendTimeSync(force: true)

        // 2. If iPhone already has a fresh cached fix (< 60 s), send immediately so the first
        //    shot right after camera boot gets tagged without waiting for GPS cold lock.
        if let cached = latestLocation,
           abs(cached.timestamp.timeIntervalSinceNow) <= 60 {
            sendGPSFix(cached, reason: "cached")
        }
    }

    private func updateCharFlags() {
        let g = (gpsFixChar != nil) ? "G" : "-"
        let t = (timeSyncChar != nil) ? "T" : "-"
        let s = (camStatusChar != nil) ? "S" : "-"
        let str = "\(g)\(t)\(s)"
        DispatchQueue.main.async { self.gattCharsReady = str }
    }

    private func publishPeripheralState(_ p: CBPeripheral?) {
        let label: String
        switch p?.state {
        case .disconnected:  label = "Disconnected"
        case .connecting:    label = "Connecting"
        case .connected:     label = "Connected"
        case .disconnecting: label = "Disconnecting"
        case .none:          label = "None"
        @unknown default:    label = "Unknown"
        }
        DispatchQueue.main.async { self.peripheralStateLabel = label }
    }

    static func btStateLabel(_ st: CBManagerState) -> String {
        switch st {
        case .unknown:      return "Unknown"
        case .resetting:    return "Resetting"
        case .unsupported:  return "Unsupported"
        case .unauthorized: return "Unauthorized"
        case .poweredOff:   return "PoweredOff"
        case .poweredOn:    return "PoweredOn"
        @unknown default:   return "State(\(st.rawValue))"
        }
    }

    private func appendLog(_ msg: String) {
        DispatchQueue.main.async {
            self.logs.insert(SyncLogEntry(timestamp: Date(), message: msg), at: 0)
            if self.logs.count > 200 {
                self.logs.removeLast(self.logs.count - 200)
            }
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension BLEGeotagManager: CBCentralManagerDelegate {
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        DispatchQueue.main.async { self.restoreCount += 1 }
        if let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
           let first = peripherals.first {
            activePeripheral = first
            first.delegate = self
            publishPeripheralState(first)
            // Do NOT call discoverServices() here while central.state != .poweredOn;
            // centralManagerDidUpdateState(.poweredOn) will safely run discovery/reconnect.
            let stStr: String
            switch first.state {
            case .connected:     stStr = "connected"
            case .connecting:    stStr = "connecting"
            case .disconnected:  stStr = "disconnected"
            case .disconnecting: stStr = "disconnecting"
            @unknown default:    stStr = "unknown"
            }
            appendLog("BG restore: \(first.name ?? first.identifier.uuidString) state=\(stStr) svcs=\(first.services?.count ?? 0)")
        } else {
            appendLog("BG restore: 0 peripherals in state dict")
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        DispatchQueue.main.async {
            self.bluetoothState = central.state
        }
        appendLog("BT state -> \(Self.btStateLabel(central.state))")
        switch central.state {
        case .poweredOn:
            if let p = activePeripheral, p.state == .connected {
                publishPeripheralState(p)
                DispatchQueue.main.async { self.phase = .discovering }
                appendLog("Restored connected peripheral -> discovering GATT")
                p.discoverServices([GeotagProtocol.serviceUUID])
            } else {
                armPendingReconnect()
            }
        case .poweredOff:
            stopKeepaliveTimer()
            stopFallbackScanIfNeeded()
            DispatchQueue.main.async {
                self.locationService.stop()
                self.gpsRunning = false
                self.isNotifySubscribed = false
                self.phase = .bluetoothUnavailable("Bluetooth is Off")
            }
        case .unauthorized:
            DispatchQueue.main.async {
                self.phase = .bluetoothUnavailable("Bluetooth Permission Denied")
            }
        case .unsupported:
            DispatchQueue.main.async {
                self.phase = .bluetoothUnavailable("BLE Unsupported")
            }
        default:
            break
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let localName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? peripheral.name
            ?? "Luminol-S5"
        discoveredPeripherals[peripheral.identifier] = peripheral

        // Auto-recover saved camera when fallback scan finds it
        if isFallbackScanning && bleAutoReconnect {
            let idMatch = (bleSavedCameraID == peripheral.identifier)
            let nameMatch = (bleSavedCameraName != nil && localName == bleSavedCameraName)
            if idMatch || nameMatch {
                appendLog("Fallback scan matched \(localName) (RSSI \(RSSI.intValue) dBm) -> connecting")
                persistCamera(id: peripheral.identifier, name: localName)
                connectPeripheral(peripheral)
                return
            }
        }

        let item = DiscoveredCamera(
            id: peripheral.identifier,
            name: localName,
            rssi: RSSI.intValue,
            lastSeen: Date()
        )
        DispatchQueue.main.async {
            if let idx = self.discoveredCameras.firstIndex(where: { $0.id == item.id }) {
                self.discoveredCameras[idx] = item
            } else {
                self.discoveredCameras.append(item)
            }
            self.discoveredCameras.sort { $0.rssi > $1.rssi }
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        stopFallbackScanIfNeeded()
        activePeripheral = peripheral
        peripheral.delegate = self
        publishPeripheralState(peripheral)
        gpsFixChar = nil
        timeSyncChar = nil
        camStatusChar = nil
        updateCharFlags()
        lastSentDate = nil
        lastClockSyncDate = nil
        needFixFallbackWork?.cancel()
        needFixFallbackWork = nil
        if let name = peripheral.name, !name.isEmpty {
            persistCamera(id: peripheral.identifier, name: name)
        }
        DispatchQueue.main.async {
            self.reconnectCount += 1
            self.isNotifySubscribed = false
            self.phase = .discovering
        }
        appendLog("Connected to \(peripheral.name ?? "Luminol-S5") -> discovering GATT...")
        peripheral.discoverServices([GeotagProtocol.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        publishPeripheralState(peripheral)
        let errStr = error?.localizedDescription ?? "unknown"
        appendLog("Connect failed: \(errStr)")
        DispatchQueue.main.async { self.lastDisconnectReason = "Fail: \(errStr)" }
        armPendingReconnect()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        publishPeripheralState(peripheral)
        gpsFixChar = nil
        timeSyncChar = nil
        camStatusChar = nil
        updateCharFlags()
        stopKeepaliveTimer()
        needFixFallbackWork?.cancel()
        needFixFallbackWork = nil
        let shouldReconn = bleAutoReconnect
        let errDesc: String
        if let err = error as NSError? {
            errDesc = "\(err.domain)#\(err.code): \(err.localizedDescription)"
        } else {
            errDesc = "Clean disconnect"
        }
        DispatchQueue.main.async {
            // Immediately power off iPhone GPS when camera turns off / disconnects -> 0% GPS drain!
            self.locationService.stop()
            self.gpsRunning = false
            self.cameraStatus = nil
            self.isNotifySubscribed = false
            self.disconnectedAt = Date()
            self.lastDisconnectReason = errDesc
            self.phase = shouldReconn ? .waitingForCamera : .unpaired
        }
        appendLog("Disconnected (\(errDesc)) -> GPS stopped")
        armPendingReconnect()
    }
}

// MARK: - CBPeripheralDelegate

extension BLEGeotagManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard error == nil else { return }
        let val = RSSI.intValue
        DispatchQueue.main.async { self.lastRSSI = val }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            appendLog("Service discovery error: \(error.localizedDescription)")
            return
        }
        guard let svc = peripheral.services?.first(where: { $0.uuid == GeotagProtocol.serviceUUID }) else {
            appendLog("Luminol Geotag service 7C4E0001 NOT found (count=\(peripheral.services?.count ?? 0))")
            return
        }
        appendLog("Service 7C4E0001 found -> discovering 3 chars")
        peripheral.discoverCharacteristics(
            [GeotagProtocol.gpsFixCharUUID, GeotagProtocol.timeSyncCharUUID, GeotagProtocol.camStatusCharUUID],
            for: svc
        )
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            appendLog("Char discovery error: \(error.localizedDescription)")
            return
        }
        for ch in service.characteristics ?? [] {
            switch ch.uuid {
            case GeotagProtocol.gpsFixCharUUID:
                gpsFixChar = ch
            case GeotagProtocol.timeSyncCharUUID:
                timeSyncChar = ch
            case GeotagProtocol.camStatusCharUUID:
                camStatusChar = ch
                if ch.properties.contains(.notify) {
                    peripheral.setNotifyValue(true, for: ch)
                }
                if ch.properties.contains(.read) {
                    peripheral.readValue(for: ch)
                }
            default:
                break
            }
        }
        updateCharFlags()
        appendLog("Chars ready: GPS=\(gpsFixChar != nil) CLK=\(timeSyncChar != nil) STAT=\(camStatusChar != nil)")
        if gpsFixChar != nil && timeSyncChar != nil {
            onServicesReady()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            appendLog("Notify subscribe error: \(error.localizedDescription)")
            return
        }
        if characteristic.uuid == GeotagProtocol.camStatusCharUUID {
            let sub = characteristic.isNotifying
            DispatchQueue.main.async { self.isNotifySubscribed = sub }
            appendLog("CAM_STATUS notify -> \(sub ? "ON" : "OFF")")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            appendLog("Write error (\(characteristic.uuid.uuidString.prefix(8))): \(error.localizedDescription)")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            appendLog("Status RX error: \(error.localizedDescription)")
            return
        }
        guard characteristic.uuid == GeotagProtocol.camStatusCharUUID,
              let data = characteristic.value,
              let status = GeotagProtocol.decodeCameraStatus(data) else { return }

        let cmdName: String
        switch status.command {
        case .info:     cmdName = "INFO"
        case .needFix:  cmdName = "NEED_FIX"
        case .needTime: cmdName = "NEED_TIME"
        case .timeAck:  cmdName = "TIME_ACK"
        }

        let rxNow = Date()
        DispatchQueue.main.async {
            self.cameraStatus = status
            self.lastStatusRxAt = rxNow
            self.lastStatusCmd = cmdName
        }

        let ageStr = status.fixAgeSeconds.map { "\($0)s" } ?? "none"
        let lpStr = status.flags.contains(.lowPowerActive) ? "LP=1" : "LP=0"
        appendLog("RX Status cmd=\(cmdName) fix=\(status.flags.contains(.hasFix) ? 1 : 0) \(lpStr) age=\(ageStr) gps=\(status.gpsRxCount) clk=\(status.clkSyncCount)")

        // Handle camera demand-pull notifications (works even when app was suspended in background!)
        switch status.command {
        case .needFix:
            if let loc = latestLocation,
               abs(loc.timestamp.timeIntervalSinceNow) <= 30 {
                sendGPSFix(loc, reason: "need_fix")
            } else {
                DispatchQueue.main.async { self.locationService.requestImmediateFix() }
                // Indoor / stationary safety net: if no new GPS sample arrives within 5 s,
                // resend last known coordinate with fresh timestamp so camera EXIF doesn't expire.
                needFixFallbackWork?.cancel()
                let fallback = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    guard let p = self.activePeripheral, p.state == .connected else { return }
                    if let last = self.lastSentDate, Date().timeIntervalSince(last) < 10 {
                        return // Fresh fix already sent during the 5 s window
                    }
                    if let loc = self.latestLocation {
                        self.sendGPSFix(loc, reason: "need_fix_fallback")
                    } else {
                        self.appendLog("NEED_FIX fallback skipped: no cached GPS fix yet")
                    }
                }
                needFixFallbackWork = fallback
                bleQueue.asyncAfter(deadline: .now() + 5, execute: fallback)
            }
        case .needTime:
            sendTimeSync(force: true)
        case .timeAck:
            break
        case .info:
            break
        }
    }
}
