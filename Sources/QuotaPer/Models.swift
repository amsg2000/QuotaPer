import Foundation
import AppKit

struct QuotaWindow: Identifiable, Codable {
    var id = UUID()
    let label: String
    let pct: Double
    let reset: Date?
    /// Rows that share a quota (an Antigravity model group) carry the group's name and, when known,
    /// the models in it. The popover shows them under one heading.
    let group: String?
    let note: String?

    private enum CodingKeys: String, CodingKey { case label, pct, reset, group, note }

    init(label: String, pct: Double, reset: Date?, group: String? = nil, note: String? = nil) {
        self.label = label; self.pct = pct; self.reset = reset; self.group = group; self.note = note
    }

    /// False once the window's reset time has passed (a cached percentage no longer applies).
    var isCurrent: Bool { reset.map { $0 > Date() } ?? true }

    var color: NSColor {
        pct >= 90 ? NSColor(red: 0.90, green: 0.28, blue: 0.30, alpha: 1)
            : pct >= 70 ? NSColor(red: 0.94, green: 0.69, blue: 0.24, alpha: 1)
            : NSColor(red: 0.27, green: 0.47, blue: 0.85, alpha: 1)
    }

    /// Time left until the reset, two units at most: "3d 4h", "2h 10m", "45m", "now"; nil when unknown.
    var resetText: String? {
        guard let reset else { return nil }
        let secs = Int(reset.timeIntervalSinceNow)
        if secs <= 0 { return "now" }
        let d = secs / 86400, h = secs % 86400 / 3600, m = secs % 3600 / 60
        if d > 0 { return h > 0 ? "\(d)d \(h)h" : "\(d)d" }
        if h > 0 { return m > 0 ? "\(h)h \(m)m" : "\(h)h" }
        return "\(max(m, 1))m"
    }
}

/// "just now", "12m ago", "3h ago", "2d ago"
func ago(_ date: Date) -> String {
    let m = Int(-date.timeIntervalSinceNow / 60)
    return m < 1 ? "just now" : m < 60 ? "\(m)m ago" : m < 1440 ? "\(m / 60)h ago" : "\(m / 1440)d ago"
}

/// Each provider keeps its own tint so the popover can be read at a glance.
func accentColor(_ provider: String) -> NSColor {
    switch provider {
    case "Claude": return NSColor(red: 0.85, green: 0.45, blue: 0.32, alpha: 1)
    case "ChatGPT": return NSColor(red: 0.06, green: 0.63, blue: 0.48, alpha: 1)
    default: return NSColor(red: 0.44, green: 0.42, blue: 0.90, alpha: 1)
    }
}

struct FetchResult {
    let windows: [QuotaWindow]
}

struct ProviderState: Identifiable {
    let id: String          // provider name
    var windows: [QuotaWindow] = []
    var error: String?
    var closed = false
    /// The provider's app isn't open, so its quota is checked less often (the data is still current).
    var idle = false
    var lastGood: Date?

    var isStale: Bool { error != nil && !windows.isEmpty }
    /// The window that best represents the provider: its highest usage.
    var peak: QuotaWindow? { windows.max { $0.pct < $1.pct } }
}

enum ProviderError: LocalizedError {
    case notRunning
    case message(String)

    var errorDescription: String? {
        switch self {
        case .notRunning: return "Not running"
        case .message(let m): return m
        }
    }
}
