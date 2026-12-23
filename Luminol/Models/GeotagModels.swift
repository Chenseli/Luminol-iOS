import Foundation
import CoreLocation

enum SyncPowerMode: String, CaseIterable, Identifiable {
    case eco
    case balanced
    case track

    var id: String { rawValue }

    var title: String {
        switch self {
        case .eco:      return "Eco"
        case .balanced: return "Balanced"
        case .track:    return "High Freq"
        }
    }

    func title(in lang: AppLanguage) -> String {
        switch self {
        case .eco:      return lang.t("Eco", "省电")
        case .balanced: return lang.t("Balanced", "均衡")
        case .track:    return lang.t("High Freq", "高频")
        }
    }

    var subtitle: String {
        switch self {
        case .eco:      return "25 m · ≥10 s · 10 m acc"
        case .balanced: return "10 m · ≥5 s · 10 m acc"
        case .track:    return "5 m · ≥3 s · Best GPS"
        }
    }

    func subtitle(in lang: AppLanguage) -> String {
        switch self {
        case .eco:      return lang.t("25 m · ≥10 s · 10 m accuracy", "移动 ≥25 米 · 间隔 ≥10 秒 · 10 米精度")
        case .balanced: return lang.t("10 m · ≥5 s · 10 m accuracy", "移动 ≥10 米 · 间隔 ≥5 秒 · 10 米精度")
        case .track:    return lang.t("5 m · ≥3 s · Best GPS", "移动 ≥5 米 · 间隔 ≥3 秒 · 最高精度 GPS")
        }
    }

    var distanceFilterMeters: CLLocationDistance {
        switch self {
        case .eco:      return 25
        case .balanced: return 10
        case .track:    return 5
        }
    }

    var desiredAccuracy: CLLocationAccuracy {
        switch self {
        case .eco:      return kCLLocationAccuracyNearestTenMeters
        case .balanced: return kCLLocationAccuracyNearestTenMeters
        case .track:    return kCLLocationAccuracyBest
        }
    }

    /// Minimum spacing between movement-driven BLE GPS writes (seconds).
    var minPushInterval: TimeInterval {
        switch self {
        case .eco:      return 10
        case .balanced: return 5
        case .track:    return 3
        }
    }

    /// Guaranteed heartbeat interval (<= 180 s / 3 min) to keep the BLE link & camera status arrow fresh.
    var keepaliveInterval: TimeInterval {
        switch self {
        case .eco:      return 120
        case .balanced: return 90
        case .track:    return 60
        }
    }
}

enum ConnectionPhase: Equatable {
    case bluetoothUnavailable(String)
    case unpaired
    case disconnected
    case scanning
    case waitingForCamera
    case connecting
    case discovering
    case connected

    var label: String {
        switch self {
        case .bluetoothUnavailable(let reason): return reason
        case .unpaired:         return "Not Paired"
        case .disconnected:     return "Disconnected"
        case .scanning:         return "Scanning..."
        case .waitingForCamera: return "Waiting for Camera"
        case .connecting:       return "Connecting..."
        case .discovering:      return "Syncing Services..."
        case .connected:        return "Connected"
        }
    }

    func label(in lang: AppLanguage) -> String {
        switch self {
        case .bluetoothUnavailable(let reason):
            switch reason {
            case "Bluetooth is Off":           return lang.t("Bluetooth is Off", "蓝牙已关闭")
            case "Bluetooth Resetting":        return lang.t("Bluetooth Resetting", "蓝牙重置中")
            case "Bluetooth Permission Denied":return lang.t("Bluetooth Permission Denied", "未授予蓝牙权限")
            case "BLE Unsupported":            return lang.t("BLE Unsupported", "设备不支持低功耗蓝牙")
            default:                           return reason
            }
        case .unpaired:         return lang.t("Not Paired", "未配对")
        case .disconnected:     return lang.t("Disconnected", "未连接")
        case .scanning:         return lang.t("Scanning...", "正在扫描...")
        case .waitingForCamera: return lang.t("Waiting for Camera", "等待相机开机")
        case .connecting:       return lang.t("Connecting...", "正在连接...")
        case .discovering:      return lang.t("Syncing Services...", "正在同步服务...")
        case .connected:        return lang.t("Connected", "已连接")
        }
    }

    var isConnected: Bool { self == .connected }
}

struct DiscoveredCamera: Identifiable, Equatable {
    let id: UUID
    let name: String
    var rssi: Int
    var lastSeen: Date
}

struct SyncLogEntry: Identifiable {
    let id = UUID()
    let timestamp: Date
    let message: String
}
