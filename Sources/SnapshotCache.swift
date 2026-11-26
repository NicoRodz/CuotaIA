import Foundation

/// Último snapshot bueno de cada proveedor, en disco, para que el panel arranque con datos y no
/// con "--%". Solo guarda lecturas exitosas: un error o un backoff no se persisten.
struct SnapshotCache {
    private struct Window: Codable {
        let percent: Double
        let resetsAt: Double?
    }

    private struct Detail: Codable {
        let label: String
        let percent: Double
    }

    private struct Credits: Codable {
        let used: Double
        let limit: Double
        let resetsAt: Double?
        let overageEnabled: Bool
    }

    private struct Stored: Codable {
        let plan: String?
        let short: Window?
        let week: Window?
        let details: [Detail]
        let fetchedAt: Double?
        let reportsShortWindow: Bool
        /// Solo Kiro; ausente en los snapshots guardados antes de que existiera.
        var credits: Credits?
    }

    let directory: URL

    static let standard = SnapshotCache(
        directory: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CuotaIA", isDirectory: true)
    )

    func url(id: String) -> URL {
        directory.appendingPathComponent("snapshot-" + id + ".json")
    }

    func save(_ snapshot: Snapshot, id: String) {
        func window(_ value: QuotaWindow?) -> Window? {
            value.map { Window(percent: $0.percent, resetsAt: $0.resetsAt?.timeIntervalSince1970) }
        }
        let stored = Stored(
            plan: snapshot.plan,
            short: window(snapshot.short),
            week: window(snapshot.week),
            details: snapshot.details.map { Detail(label: $0.label, percent: $0.percent) },
            fetchedAt: snapshot.fetchedAt?.timeIntervalSince1970,
            reportsShortWindow: snapshot.reportsShortWindow,
            credits: snapshot.credits.map {
                Credits(used: $0.used, limit: $0.limit, resetsAt: $0.resetsAt?.timeIntervalSince1970, overageEnabled: $0.overageEnabled)
            }
        )
        guard let data = try? JSONEncoder().encode(stored) else { return }
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: nil
        )
        try? data.write(to: url(id: id), options: .atomic)
    }

    func load(id: String) -> Snapshot? {
        guard let data = try? Data(contentsOf: url(id: id)),
              let stored = try? JSONDecoder().decode(Stored.self, from: data)
        else { return nil }
        func window(_ value: Window?) -> QuotaWindow? {
            value.map {
                QuotaWindow(percent: $0.percent, resetsAt: $0.resetsAt.map(Date.init(timeIntervalSince1970:)))
            }
        }
        var snapshot = Snapshot(
            plan: stored.plan,
            short: window(stored.short),
            week: window(stored.week),
            details: stored.details.map { QuotaDetail(label: $0.label, percent: $0.percent) },
            fetchedAt: stored.fetchedAt.map(Date.init(timeIntervalSince1970:))
        )
        snapshot.reportsShortWindow = stored.reportsShortWindow
        snapshot.credits = stored.credits.map {
            CreditUsage(
                used: $0.used, limit: $0.limit,
                resetsAt: $0.resetsAt.map(Date.init(timeIntervalSince1970:)), overageEnabled: $0.overageEnabled
            )
        }
        return snapshot
    }
}
