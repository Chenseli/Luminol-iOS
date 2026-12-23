import Foundation
import CoreLocation
import UIKit

/// Adaptive low-power GPS service tightly coupled to BLE connection lifecycle:
///   - Completely STOPPED (0% GPS drain) while camera is disconnected / powered off.
///   - Started automatically on BLE connect (including iOS background restore wakes).
///   - Filters noisy/stale fixes, throttles movement pushes, and avoids redundant writes
///     while stationary (keepalive sends a coordinate heartbeat at least every 3 min).
final class LocationSyncService: NSObject, CLLocationManagerDelegate {
    private static let kAlwaysPrompted = "luminol.geo.alwaysPrompted"

    private let manager = CLLocationManager()

    var onAuthorizationChange: ((CLAuthorizationStatus) -> Void)?
    var onLocationUpdate: ((CLLocation) -> Void)?
    var onRawSample: ((CLLocation, Bool, String) -> Void)?
    var onError: ((Error) -> Void)?
    var onDebugLog: ((String) -> Void)?

    private(set) var isRunning = false
    private(set) var lastValidLocation: CLLocation?
    private(set) var lastRawLocation: CLLocation?
    private(set) var filteredCount: Int = 0
    private var currentMode: SyncPowerMode = .eco
    private var filterBoostWorkItem: DispatchWorkItem?
    private var alwaysPrompted: Bool

    override init() {
        self.alwaysPrompted = UserDefaults.standard.bool(forKey: Self.kAlwaysPrompted)
        super.init()
        manager.delegate = self
        manager.activityType = .other
        manager.pausesLocationUpdatesAutomatically = false
        manager.showsBackgroundLocationIndicator = true
        let st = manager.authorizationStatus
        if st == .authorizedAlways || st == .authorizedWhenInUse {
            manager.allowsBackgroundLocationUpdates = true
        }
        applyMode(.eco)
    }

    var authorizationStatus: CLAuthorizationStatus {
        manager.authorizationStatus
    }

    var isReducedAccuracy: Bool {
        manager.accuracyAuthorization == .reducedAccuracy
    }

    /// True when iOS will no longer present an in-app authorization prompt and the user
    /// must switch Location permission to "Always" in iOS Settings.
    var needsManualSettingsUpgrade: Bool {
        switch manager.authorizationStatus {
        case .denied, .restricted:
            return true
        case .authorizedWhenInUse:
            return alwaysPrompted
        default:
            return false
        }
    }

    func requestAlwaysPermission() {
        let st = manager.authorizationStatus
        switch st {
        case .notDetermined:
            onDebugLog?("GPS auth: requesting WhenInUse")
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse:
            if !alwaysPrompted {
                alwaysPrompted = true
                UserDefaults.standard.set(true, forKey: Self.kAlwaysPrompted)
                onDebugLog?("GPS auth: escalating WhenInUse -> Always")
                manager.requestAlwaysAuthorization()
            } else {
                openAppSettings()
            }
        case .denied, .restricted:
            openAppSettings()
        case .authorizedAlways:
            break
        @unknown default:
            openAppSettings()
        }
    }

    func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        onDebugLog?("Opening iOS Settings for Always Location")
        UIApplication.shared.open(url)
    }

    func applyMode(_ mode: SyncPowerMode) {
        filterBoostWorkItem?.cancel()
        filterBoostWorkItem = nil
        currentMode = mode
        manager.desiredAccuracy = mode.desiredAccuracy
        manager.distanceFilter = mode.distanceFilterMeters
    }

    func start() {
        let st = manager.authorizationStatus
        guard st == .authorizedAlways || st == .authorizedWhenInUse else {
            onDebugLog?("GPS start skipped: auth=\(Self.authLabel(st))")
            return
        }
        manager.allowsBackgroundLocationUpdates = true
        applyMode(currentMode)
        guard !isRunning else { return }
        isRunning = true
        manager.startUpdatingLocation()
        onDebugLog?("GPS started (auth=\(Self.authLabel(st)), mode=\(currentMode.title), bg=true)")
    }

    func stop() {
        filterBoostWorkItem?.cancel()
        filterBoostWorkItem = nil
        guard isRunning else { return }
        isRunning = false
        manager.stopUpdatingLocation()
        onDebugLog?("GPS stopped (0% drain)")
    }

    /// Trigger a fresh fix without tearing down an active background location assertion.
    /// Never calls stopUpdatingLocation()/startUpdatingLocation() while running (which can
    /// drop background location privileges on iOS when invoked from a locked-screen BLE wake);
    /// instead temporarily lowers distanceFilter & boosts accuracy for 10 s.
    func requestImmediateFix() {
        let st = manager.authorizationStatus
        guard st == .authorizedAlways || st == .authorizedWhenInUse else {
            onDebugLog?("GPS nudge skipped: auth=\(Self.authLabel(st))")
            return
        }
        manager.allowsBackgroundLocationUpdates = true
        if isRunning {
            filterBoostWorkItem?.cancel()
            manager.distanceFilter = kCLDistanceFilterNone
            manager.desiredAccuracy = kCLLocationAccuracyBest
            onDebugLog?("GPS nudged (running -> distanceFilter=None, acc=Best for 10s)")
            let restore = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.manager.distanceFilter = self.currentMode.distanceFilterMeters
                self.manager.desiredAccuracy = self.currentMode.desiredAccuracy
                self.filterBoostWorkItem = nil
            }
            filterBoostWorkItem = restore
            DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: restore)
        } else {
            onDebugLog?("GPS one-shot requestLocation()")
            manager.requestLocation()
        }
    }

    static func authLabel(_ st: CLAuthorizationStatus) -> String {
        switch st {
        case .notDetermined:      return "Not Determined"
        case .restricted:         return "Restricted"
        case .denied:             return "Denied"
        case .authorizedAlways:   return "Always"
        case .authorizedWhenInUse:return "When In Use"
        @unknown default:         return "Unknown(\(st.rawValue))"
        }
    }

    static func authLabel(_ st: CLAuthorizationStatus, in lang: AppLanguage) -> String {
        switch st {
        case .notDetermined:      return lang.t("Not Determined", "未授权")
        case .restricted:         return lang.t("Restricted", "受限制")
        case .denied:             return lang.t("Denied", "已拒绝")
        case .authorizedAlways:   return lang.t("Always", "始终允许")
        case .authorizedWhenInUse:return lang.t("When In Use", "仅使用期间")
        @unknown default:         return lang.t("Unknown", "未知")
        }
    }

    // MARK: - CLLocationManagerDelegate

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let st = manager.authorizationStatus
        let accStr = (manager.accuracyAuthorization == .reducedAccuracy) ? "reduced" : "full"
        onDebugLog?("GPS auth changed -> \(Self.authLabel(st)) (acc=\(accStr))")
        if st == .notDetermined {
            alwaysPrompted = false
            UserDefaults.standard.removeObject(forKey: Self.kAlwaysPrompted)
        } else if st == .authorizedAlways {
            manager.allowsBackgroundLocationUpdates = true
        } else if st == .authorizedWhenInUse {
            manager.allowsBackgroundLocationUpdates = true
            if !alwaysPrompted {
                alwaysPrompted = true
                UserDefaults.standard.set(true, forKey: Self.kAlwaysPrompted)
                // Escalate seamlessly to Always so locked-screen BLE reconnect can start GPS.
                manager.requestAlwaysAuthorization()
            }
        }
        onAuthorizationChange?(st)
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        if let newest = locations.last {
            lastRawLocation = newest
        }
        // Pick the newest location that passes accuracy and freshness filters.
        for loc in locations.reversed() {
            let age = abs(loc.timestamp.timeIntervalSinceNow)
            if loc.horizontalAccuracy < 0 || loc.horizontalAccuracy > 65 {
                filteredCount += 1
                let reason = String(format: "acc=%.0fm>65m", loc.horizontalAccuracy)
                onRawSample?(loc, false, reason)
                continue
            }
            if age > 30 {
                filteredCount += 1
                let reason = String(format: "stale=%.0fs>30s", age)
                onRawSample?(loc, false, reason)
                continue
            }
            if loc.coordinate.latitude == 0 && loc.coordinate.longitude == 0 {
                filteredCount += 1
                onRawSample?(loc, false, "null_island")
                continue
            }
            lastValidLocation = loc
            if filterBoostWorkItem != nil {
                filterBoostWorkItem?.cancel()
                filterBoostWorkItem = nil
                manager.distanceFilter = currentMode.distanceFilterMeters
                manager.desiredAccuracy = currentMode.desiredAccuracy
            }
            onRawSample?(loc, true, "ok")
            onLocationUpdate?(loc)
            break
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // CLError.locationUnknown is transient during GPS warm-up; log concisely.
        if let clErr = error as? CLError, clErr.code == .locationUnknown {
            onDebugLog?("GPS transient: locationUnknown (acquiring...)")
            return
        }
        onError?(error)
    }
}
