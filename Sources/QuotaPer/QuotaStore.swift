import Foundation
import Combine

@MainActor
final class QuotaStore: ObservableObject {
    @Published var states: [ProviderState] = [
        ProviderState(id: "Claude"),
        ProviderState(id: "ChatGPT"),
        ProviderState(id: "Antigravity"),
    ]
    private var refreshing = false

    static let defaultRefreshInterval = 100
    static let refreshIntervalRange = 15...3600
    private static let refreshIntervalKey = "refreshInterval"

    /// Seconds between fetches while a provider is in use; clamped to `refreshIntervalRange`,
    /// persisted, and applied at once (the schedule is reset on every change).
    @Published var refreshInterval: Int {
        didSet {
            let clamped = Self.clamp(refreshInterval)
            if clamped != refreshInterval { refreshInterval = clamped; return }
            defaults.set(clamped, forKey: Self.refreshIntervalKey)
            nextAllowed.removeAll()
        }
    }

    private static func clamp(_ v: Int) -> Int {
        min(max(v, refreshIntervalRange.lowerBound), refreshIntervalRange.upperBound)
    }

    /// Applies a typed value; empty or non-numeric text keeps the current interval.
    func setRefreshInterval(_ text: String) {
        guard let v = Int(text.trimmingCharacters(in: .whitespaces)) else { return }
        refreshInterval = v
    }

    private let fetchers: [String: () async throws -> FetchResult] = [
        "Claude": fetchClaude,
        "ChatGPT": fetchChatGPT,
        "Antigravity": fetchAntigravity,
    ]

    // Seconds between fetches. While a provider's app or CLI is closed, nothing on this Mac is
    // using its quota, so it is checked less often (never faster than every 300 s).
    private(set) var nextAllowed: [String: Date] = [:]
    private var active: [String: Bool] = [:]
    private let defaults: UserDefaults

    func pollInterval(idle: Bool) -> TimeInterval {
        idle ? max(TimeInterval(refreshInterval), 300) : TimeInterval(refreshInterval)
    }

    func schedule(_ name: String, idle: Bool) {
        nextAllowed[name] = Date().addingTimeInterval(pollInterval(idle: idle))
    }

    /// Ring fill: one progress value per provider (nil when it has no reading yet).
    var iconProgress: [Double?] {
        states.map { $0.windows.first.map { $0.pct / 100 } }
    }

    private struct Cached: Codable {
        var windows: [QuotaWindow]
        var at: Date
    }

    private func loadCache(_ name: String) -> Cached? {
        defaults.data(forKey: "cache.\(name)")
            .flatMap { try? JSONDecoder().decode(Cached.self, from: $0) }
    }

    private func saveCache(_ name: String, _ r: FetchResult) {
        let c = Cached(windows: r.windows, at: Date())
        if let data = try? JSONEncoder().encode(c) { defaults.set(data, forKey: "cache.\(name)") }
    }

    init(autoRefresh: Bool = true, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.object(forKey: Self.refreshIntervalKey) as? Int
        refreshInterval = Self.clamp(stored ?? Self.defaultRefreshInterval)
        // Show the last known values immediately (and keep them while a provider is offline).
        for i in states.indices {
            if let c = loadCache(states[i].id) {
                states[i].windows = c.windows.filter(\.isCurrent)
                states[i].lastGood = c.at
            }
        }
        guard autoRefresh else { return }
        Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(nanoseconds: 15 * 1_000_000_000)
            }
        }
    }

    func refresh(force: Bool = false) async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }

        for name in fetchers.keys {
            let now = await isProviderActive(name)
            if now, active[name] == false {
                // The app was just opened (and has likely refreshed its login): check right away.
                nextAllowed[name] = nil
            }
            active[name] = now
            if let i = states.firstIndex(where: { $0.id == name }), states[i].idle == now { states[i].idle = !now }
        }

        await withTaskGroup(of: Void.self) { group in
            for (name, fetch) in fetchers {
                if !force, let t = nextAllowed[name], t > Date() { continue }
                group.addTask { [self] in
                    let result: Result<FetchResult, Error>
                    do { result = .success(try await fetch()) }
                    catch { result = .failure(error) }
                    await apply(name, result)
                }
            }
            await group.waitForAll()
        }
    }

    private func apply(_ name: String, _ result: Result<FetchResult, Error>) {
        guard let i = states.firstIndex(where: { $0.id == name }) else { return }
        var state = states[i]   // changed as a copy, so one result publishes once
        switch result {
        case .success(let r):
            state.windows = r.windows
            state.error = nil
            state.closed = false
            state.lastGood = Date()
            saveCache(name, r)
        case .failure(let e):
            if case ProviderError.notRunning = e {
                // No CLI to ask: keep showing its last known (still current) quotas.
                state.windows = loadCache(name)?.windows.filter(\.isCurrent) ?? []
                state.error = nil
                state.closed = true
            } else {
                state.error = e.localizedDescription   // keep last good windows (shown as stale)
                state.closed = false
            }
        }
        states[i] = state
        schedule(name, idle: active[name] == false)
    }
}
