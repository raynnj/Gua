import SwiftUI

public enum GuaColors {
    public static let background = Color(hex: 0x0D0F16)
    public static let surface = Color(hex: 0x141722)
    public static let elevated = Color(hex: 0x1C2030)
    public static let inputBg = Color(hex: 0x0B0D13)
    public static let glass = Color(hex: 0x141722).opacity(0.80)
    public static let border = Color.white.opacity(0.08)
    public static let textPrimary = Color(hex: 0xF3F4F6)
    public static let textSecondary = Color(hex: 0x8C95AE)
    public static let accent = Color(hex: 0x5865F2)
    public static let accentEnd = Color(hex: 0x7C5CFF)
    public static let speaking = Color(hex: 0x22C55E)
    public static let liveRed = Color(hex: 0xEF4444)
    public static let deafenAmber = Color(hex: 0xF59E0B)
    public static let selfName = Color(hex: 0xF472B6)

    public static var accentGradient: LinearGradient {
        LinearGradient(
            colors: [accent, accentEnd],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}

public extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}

public enum GuaFormatters {
    public static func fileSize(_ bytes: Int64) -> String {
        if bytes < 1024 {
            return "\(bytes) B"
        } else if bytes < 1024 * 1024 {
            return String(format: "%.1f KB", Double(bytes) / 1024.0)
        } else if bytes < 1024 * 1024 * 1024 {
            return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
        } else {
            return String(format: "%.2f GB", Double(bytes) / (1024.0 * 1024.0 * 1024.0))
        }
    }

    public static func durationMs(_ ms: Int64) -> String {
        let totalSec = max(0, ms / 1000)
        let hours = totalSec / 3600
        let mins = (totalSec % 3600) / 60
        let secs = totalSec % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, mins, secs)
        }
        return String(format: "%02d:%02d", mins, secs)
    }

    public static func timeHHmm(tsMs: Int64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(tsMs) / 1000.0)
        return LockedHHmmFormatter.shared.string(from: date)
    }
}

private final class LockedHHmmFormatter: @unchecked Sendable {
    static let shared = LockedHHmmFormatter()
    private let lock = NSLock()
    private let formatter: DateFormatter

    private init() {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        self.formatter = f
    }

    func string(from date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return formatter.string(from: date)
    }
}
