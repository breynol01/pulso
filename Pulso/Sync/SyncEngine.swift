import Foundation
import HealthKit

enum SyncReason: CustomStringConvertible, Sendable {
    case manual
    case foreground
    case observer(String)
    case backgroundRefresh
    case settingsChanged
    case reimport

    var description: String {
        switch self {
        case .manual: "manual"
        case .foreground: "app opened"
        case .observer(let key): "new \(key) data"
        case .backgroundRefresh: "background refresh"
        case .settingsChanged: "settings changed"
        case .reimport: "full re-import"
        }
    }

    /// Background wakes may share a pass; user-visible requests may not.
    var coalesces: Bool {
        switch self {
        case .observer, .backgroundRefresh: true
        case .manual, .foreground, .settingsChanged, .reimport: false
        }
    }
}

/// Types whose whole history is re-sent once per install. The server used to
/// acknowledge workouts without storing them, so their anchors claim a
/// delivery that never stuck. Until a full read of such a type has been
/// queued, its anchor and the /latest cutoff are both ignored; an interrupted
/// pass starts over (the server dedupes by uuid).
enum HistoryResend {
    static let keys: Set<String> = ["workout"]

    private static func flag(_ key: String) -> String { "sync.historyResent.\(key)" }

    static func isPending(_ key: String, defaults: UserDefaults = .standard) -> Bool {
        keys.contains(key) && !defaults.bool(forKey: flag(key))
    }

    static func markDone(_ key: String, defaults: UserDefaults = .standard) {
        guard keys.contains(key) else { return }
        defaults.set(true, forKey: flag(key))
    }
}

enum CatchUp {
    /// Safety margin subtracted from the server's newest timestamp: sources
    /// like WHOOP backfill days late, and re-sent overlap is free (the
    /// server dedupes by uuid).
    static let margin: TimeInterval = 72 * 3600

    /// Timestamps are clamped to `now` before the margin is applied: a
    /// future-dated server timestamp would otherwise produce an empty
    /// bounded query that persists a store-wide anchor and permanently
    /// skips the type's history.
    static func cutoffs(fromLatest latest: [String: String], now: Date = Date()) -> [String: Date] {
        let strict = ISO8601DateFormatter()
        strict.formatOptions = [.withInternetDateTime]
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return latest.compactMapValues { raw in
            guard let parsed = strict.date(from: raw) ?? fractional.date(from: raw) else { return nil }
            return min(parsed, now).addingTimeInterval(-margin)
        }
    }
}

/// Per enabled type: run an anchored query from the last anchor, hand the
/// results to the outbox, and let the outbox persist the new anchor once the
/// server ACKs. An in-memory anchor cache leads the persisted one so
/// overlapping triggers don't re-read samples that are already queued; after
/// a crash the cache is gone, the persisted anchor wins, and any re-read
/// samples dedupe server-side by uuid.
actor SyncEngine {
    static let queryLimit = 5000

    private let healthStore: HKHealthStore
    private let anchors: AnchorStore
    private let outbox: Outbox
    private let log: LogStore
    private let status: AppStatus
    /// GET /latest from the configured server; nil when unavailable.
    private let latestHints: @Sendable () async -> [String: String]?
    private var anchorCache: [String: HKQueryAnchor] = [:]
    private let queue = SyncQueue()
    /// Types whose query threw last time (typically authorization not yet
    /// granted for a newly added type). They must not hold the catch-up
    /// gate open on every background wake; cleared on user-visible passes
    /// so a grant is picked up promptly.
    private var authBlocked: Set<String> = []
    /// GET /latest result (including failure) cached briefly so background
    /// wakes don't pay a network round-trip per pass.
    private var latestFetch: (at: Date, hints: [String: String]?)?
    private static let latestCacheInterval: TimeInterval = 15 * 60

    init(
        healthStore: HKHealthStore, anchors: AnchorStore, outbox: Outbox,
        log: LogStore, status: AppStatus,
        latestHints: @escaping @Sendable () async -> [String: String]? = { nil }
    ) {
        self.healthStore = healthStore
        self.anchors = anchors
        self.outbox = outbox
        self.log = log
        self.status = status
        self.latestHints = latestHints
    }

    /// Every trigger funnels here. Passes are serialized; each caller returns
    /// after a pass that started after its request (and the outbox drain it
    /// triggers) completes. Background wakes coalesce (see SyncQueue): one
    /// HealthKit wake fires every observer at once, and each must not queue
    /// its own full pass.
    func requestSync(_ reason: SyncReason) async {
        await queue.submit(coalesce: reason.coalesces) {
            await self.performSync(reason)
        }
    }

    private func performSync(_ reason: SyncReason) async {
        guard AppSettings.currentTarget() != nil else {
            await log.info("sync skipped (\(reason)): no server configured")
            return
        }
        await status.setSyncing(true)
        let enabled = AppSettings.currentEnabledTypes()

        // A user-visible pass may follow a permission grant — retry types
        // that were failing. Background wakes keep them excluded.
        switch reason {
        case .manual, .foreground, .settingsChanged, .reimport:
            authBlocked.removeAll()
        case .observer, .backgroundRefresh:
            break
        }

        // Resolve every anchor exactly once; the catch-up gate and the
        // cutoff application below both derive from this resolution. (An
        // anchor file that exists but fails to decode counts as missing —
        // it must trigger catch-up, not an unbounded full read.)
        var resolvedAnchors: [String: HKQueryAnchor] = [:]
        let resending = Set(enabled.map(\.key).filter { HistoryResend.isPending($0) })
        for type in enabled where !resending.contains(type.key) {
            if let anchor = anchorCache[type.key] ?? anchors.load(type.key) {
                resolvedAnchors[type.key] = anchor
            }
        }
        let missing = enabled.map(\.key).filter { resolvedAnchors[$0] == nil && !authBlocked.contains($0) }

        // Catch-up: for types with no anchor (fresh install, newly enabled),
        // ask the server what it already has and skip re-reading history.
        // A full re-import must bypass this, or it couldn't re-send — and
        // the bypass must be durable state, not just this pass's reason:
        // an interleaved or resumed pass would otherwise catch-up against
        // the fully-populated server and defeat the re-import.
        var cutoffs: [String: Date] = [:]
        let reimporting = UserDefaults.standard.bool(forKey: SettingsKeys.reimportPending)
        if !reimporting && !missing.isEmpty {
            if let latest = await cachedLatestHints() {
                let parsed = CatchUp.cutoffs(fromLatest: latest)
                if parsed.count < latest.count {
                    await log.warn("server /latest: \(latest.count - parsed.count) unparseable timestamp(s) ignored")
                }
                cutoffs = parsed.filter { missing.contains($0.key) && !resending.contains($0.key) }
                if !cutoffs.isEmpty {
                    await log.info("server /latest: catching up instead of full backfill for \(cutoffs.count) type(s)")
                }
            }
        }

        var queued = 0
        var anyFailed = false
        for type in enabled {
            do {
                queued += try await sync(type, anchor: resolvedAnchors[type.key], cutoffs: cutoffs)
                if resending.contains(type.key) {
                    HistoryResend.markDone(type.key)
                    await log.info("\(type.key): full history re-sent")
                }
            } catch {
                anyFailed = true
                authBlocked.insert(type.key)
                await log.error("\(type.key): \(error.localizedDescription)")
            }
        }
        if reimporting && !anyFailed {
            UserDefaults.standard.set(false, forKey: SettingsKeys.reimportPending)
            await log.info("full re-import pass completed for all enabled types")
        }
        let force: Bool
        switch reason {
        case .manual, .foreground, .settingsChanged, .reimport: force = true
        case .observer, .backgroundRefresh: force = false
        }
        await outbox.drain(force: force)
        await status.setSyncing(false)
        if queued > 0 {
            await log.info("sync (\(reason)): queued \(queued) sample(s)")
        }
    }

    private func cachedLatestHints() async -> [String: String]? {
        if let cached = latestFetch, Date().timeIntervalSince(cached.at) < Self.latestCacheInterval {
            return cached.hints
        }
        let hints = await latestHints()
        latestFetch = (Date(), hints)
        return hints
    }

    private func sync(_ type: SyncedType, anchor resolvedAnchor: HKQueryAnchor?, cutoffs: [String: Date]) async throws -> Int {
        var anchor = resolvedAnchor
        // Date-bounding a nil-anchor query skips the historical read while
        // still returning a store-wide anchor, so later incremental syncs
        // (which drop the predicate) see every subsequent change.
        var datePredicate: NSPredicate?
        if anchor == nil, let cutoff = cutoffs[type.key] {
            datePredicate = HKQuery.predicateForSamples(withStart: cutoff, end: nil)
            await log.info("\(type.key): server has history — backfilling only from \(cutoff.formatted(.iso8601))")
        }
        var queued = 0
        while true {
            let descriptor = HKAnchoredObjectQueryDescriptor(
                predicates: [.sample(type: type.sampleType, predicate: datePredicate)],
                anchor: anchor,
                limit: Self.queryLimit
            )
            let result = try await descriptor.result(for: healthStore)
            let added = result.addedSamples
            let deleted = result.deletedObjects.map { $0.uuid.uuidString }
            let newAnchor = normalize(result.newAnchor)

            if added.isEmpty && deleted.isEmpty {
                // Nothing new — the anchor covers no undelivered samples, so
                // persisting it immediately is safe.
                if let newAnchor {
                    anchorCache[type.key] = newAnchor
                    anchors.save(newAnchor, for: type.key)
                }
                await status.recordChecked(type.key)
                return queued
            }

            let dtos = added.compactMap { type.serialize($0, .live) }
            if dtos.count < added.count {
                await log.warn("\(type.key): \(added.count - dtos.count) sample(s) not serializable — skipped")
            }
            var elements = dtos.map(BatchElement.sample)
            if !deleted.isEmpty {
                elements.append(.tombstone(deleted))
            }
            let anchorData = newAnchor.flatMap { anchors.archive($0) }
            try await outbox.enqueue(typeKey: type.key, elements: elements, anchor: anchorData)
            if let newAnchor {
                anchorCache[type.key] = newAnchor
                anchor = newAnchor
            }
            queued += dtos.count
            await status.recordChecked(type.key)
            if !deleted.isEmpty {
                await log.info("\(type.key): queued \(dtos.count) sample(s) + \(deleted.count) deletion(s)")
            } else {
                await log.info("\(type.key): queued \(dtos.count) sample(s)")
            }
            if added.count < Self.queryLimit && deleted.count < Self.queryLimit {
                return queued
            }
        }
    }

    /// The SDK has flip-flopped on the optionality of `newAnchor`; funneling
    /// it through an optional parameter compiles either way.
    private func normalize(_ anchor: HKQueryAnchor?) -> HKQueryAnchor? {
        anchor
    }

    func resetAllAnchors() {
        anchorCache = [:]
        authBlocked = []
        latestFetch = nil
    }
}
