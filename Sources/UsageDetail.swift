import Foundation

// Lógica pura de la sección "Detalle de uso": tokens por grupo de proyecto y familia de modelo,
// leídos de los transcripts de Claude Code. Sin IO: el escáner vive en `UsageDetailStore.swift`.
// El ponderado es un supuesto para repartir el %, no la cuota oficial.

/// Grupo de proyecto según la carpeta de primer nivel de `~/.claude/projects`.
enum DetailGroup: String, CaseIterable, Codable {
    case zebrands, kavero, home, tmp, otros

    var title: String {
        switch self {
        case .zebrands: return "Zebrands"
        case .kavero: return "KBrands SPA"
        case .home: return "Home"
        case .tmp: return "tmp/bench"
        case .otros: return "Otros"
        }
    }

    /// Solo los grupos de trabajo muestran la línea de tokens por tipo.
    var showsTokens: Bool { self == .zebrands || self == .kavero || self == .home }
}

enum ModelFamily: String, CaseIterable, Codable {
    case opus, sonnet, haiku, otro
}

/// Rango de la sección, en días calendario locales.
enum DetailRange: Int, CaseIterable {
    case today = 1
    case week = 7
    case month = 30

    var title: String {
        switch self {
        case .today: return "Hoy"
        case .week: return "7 d"
        case .month: return "30 d"
        }
    }
}

/// Un mensaje con uso, ya normalizado. `tokens` = [in, out, cache write, cache read].
struct UsageEvent: Equatable {
    var key: String
    var model: ModelFamily
    var tokens: [Int]
    var date: Date
}

/// Reloj de parseo con instancias propias de `ISO8601DateFormatter` (no son thread-safe: cada
/// cola crea el suyo).
final class DetailClock {
    private let fractional: ISO8601DateFormatter
    private let plain: ISO8601DateFormatter

    init() {
        fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
    }

    func parse(_ text: String) -> Date? {
        fractional.date(from: text) ?? plain.date(from: text)
    }
}

/// Estado persistido: índice de archivos, mensajes vistos y agregados diarios.
struct DetailState: Codable, Equatable {
    struct FileEntry: Codable, Equatable {
        var inode: UInt64
        var size: Int
        var offset: Int
    }

    typealias Daily = [String: [String: [String: [Int]]]]

    var version = 1
    var files: [String: FileEntry] = [:]
    var seen: [String: String] = [:]
    /// día `yyyy-MM-dd` → grupo → modelo → [in, out, cw, cr].
    var daily: Daily = [:]
    var firstDay: String?
    var lastScan: Double = 0
}

enum UsageDetail {
    static let dailyRetentionDays = 90
    static let seenRetentionDays = 45
    static let usageNeedle = Data("\"usage\"".utf8)

    // MARK: Mapeo carpeta → grupo y modelo → familia

    /// Zebrands/Kavero se evalúan primero (un worktree en /private/tmp de esos proyectos sigue
    /// siendo de ellos); Home solo es la carpeta exacta; el resto de /private cae en tmp.
    static func detailGroup(projectDir: String) -> DetailGroup {
        let dir = projectDir.lowercased()
        if dir.contains("zebrands") || dir.contains("-work-zeb") { return .zebrands }
        if dir.contains("kavero") { return .kavero }
        if dir == "-users-nicorodz" || dir == "-users-nicorodz--claude" { return .home }
        if dir.hasPrefix("-private-tmp") || dir.hasPrefix("-private-var") { return .tmp }
        return .otros
    }

    static func modelFamily(_ model: String) -> ModelFamily {
        let name = model.lowercased()
        if name.contains("opus") { return .opus }
        if name.contains("sonnet") { return .sonnet }
        if name.contains("haiku") { return .haiku }
        return .otro
    }

    // MARK: Parseo de líneas

    /// nil si no es un mensaje con uso contable: sin `usage`, `<synthetic>`, o sin id/requestId.
    /// Los campos de tokens ausentes cuentan 0.
    static func parseUsageLine(_ line: Data, clock: DetailClock) -> UsageEvent? {
        guard line.range(of: usageNeedle) != nil else { return nil }
        guard let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
              let message = object["message"] as? [String: Any],
              let usage = message["usage"] as? [String: Any],
              let messageId = message["id"] as? String, !messageId.isEmpty,
              let requestId = object["requestId"] as? String, !requestId.isEmpty,
              let stamp = object["timestamp"] as? String,
              let date = clock.parse(stamp)
        else { return nil }
        let model = (message["model"] as? String) ?? ""
        if model == "<synthetic>" { return nil }
        func count(_ name: String) -> Int { (usage[name] as? NSNumber)?.intValue ?? 0 }
        return UsageEvent(
            key: dedupeKey(messageId: messageId, requestId: requestId),
            model: modelFamily(model),
            tokens: [
                count("input_tokens"), count("output_tokens"),
                count("cache_creation_input_tokens"), count("cache_read_input_tokens")
            ],
            date: date
        )
    }

    /// FNV-1a de 64 bits en hex. `hashValue` no sirve: Swift lo siembra por proceso.
    static func fnv1a64(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(format: "%016llx", hash)
    }

    static func dedupeKey(messageId: String, requestId: String) -> String {
        fnv1a64("\(messageId)|\(requestId)")
    }

    // MARK: Tiempo

    private static func calendar(_ tz: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = tz
        return calendar
    }

    static func dayKey(_ date: Date, tz: TimeZone) -> String {
        let parts = calendar(tz).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// Claves de los últimos `range` días calendario, de la más vieja a `today`. Se arma por
    /// componentes (mediodía) para que el cambio de horario no repita ni salte un día.
    static func rangeDays(today: Date, range: DetailRange, tz: TimeZone) -> [String] {
        daysBack(today: today, count: range.rawValue, tz: tz)
    }

    static func daysBack(today: Date, count: Int, tz: TimeZone) -> [String] {
        let cal = calendar(tz)
        let base = cal.dateComponents([.year, .month, .day], from: today)
        return (0..<count).reversed().compactMap { offset in
            var parts = DateComponents()
            parts.year = base.year
            parts.month = base.month
            parts.day = (base.day ?? 1) - offset
            parts.hour = 12
            return cal.date(from: parts).map { dayKey($0, tz: tz) }
        }
    }

    // MARK: Líneas completas y reanudación

    /// Parte `buf` en líneas completas (terminadas en `\n`). `consumed` llega hasta el último
    /// `\n` inclusive: lo que queda después es una línea a medio escribir.
    static func splitCompleteLines(_ buf: Data) -> (lines: [Data], consumed: Int) {
        var lines: [Data] = []
        var consumed = 0
        let base = buf.startIndex
        buf.withUnsafeBytes { raw in
            guard let start = raw.baseAddress else { return }
            let total = raw.count
            var cursor = 0
            while cursor < total {
                guard let hit = memchr(start + cursor, 0x0A, total - cursor) else { break }
                let end = start.distance(to: UnsafeRawPointer(hit))
                if end > cursor {
                    lines.append(buf[(base + cursor)..<(base + end)])
                }
                cursor = end + 1
                consumed = cursor
            }
        }
        return (lines, consumed)
    }

    enum ScanAction: Equatable {
        case skip
        case resume(Int)
        case restart
    }

    /// Qué hacer con un archivo según lo indexado: mismo inode y mismo tamaño → nada; mismo inode
    /// y más grande → seguir desde el offset; otro inode, o más chico que el offset → desde 0.
    static func scanAction(entry: DetailState.FileEntry?, inode: UInt64, size: Int) -> ScanAction {
        guard let entry = entry, entry.inode == inode, size >= entry.offset else { return .restart }
        return size == entry.offset ? .skip : .resume(entry.offset)
    }

    // MARK: Agregación

    /// Suma los eventos al estado. Gana la primera ocurrencia de cada (message.id, requestId); los
    /// eventos más viejos que el horizonte de `seen` se ignoran (ya no se podría deduplicarlos).
    @discardableResult
    static func ingest(_ events: [UsageEvent], group: DetailGroup, into state: inout DetailState,
                       now: Date, tz: TimeZone) -> Int {
        let horizon = dayKey(now.addingTimeInterval(-Double(seenRetentionDays) * 86_400), tz: tz)
        var added = 0
        for event in events {
            let day = dayKey(event.date, tz: tz)
            if day < horizon || state.seen[event.key] != nil { continue }
            state.seen[event.key] = day
            var slot = state.daily[day, default: [:]][group.rawValue, default: [:]][event.model.rawValue] ?? [0, 0, 0, 0]
            for index in 0..<4 { slot[index] += event.tokens[index] }
            state.daily[day, default: [:]][group.rawValue, default: [:]][event.model.rawValue] = slot
            if state.firstDay == nil || day < state.firstDay! { state.firstDay = day }
            added += 1
        }
        return added
    }

    /// `daily` conserva 90 días; `seen`, 45. Devuelve si cambió algo.
    @discardableResult
    static func prune(_ state: inout DetailState, today: Date, tz: TimeZone) -> Bool {
        let dailyCut = dayKey(today.addingTimeInterval(-Double(dailyRetentionDays) * 86_400), tz: tz)
        let seenCut = dayKey(today.addingTimeInterval(-Double(seenRetentionDays) * 86_400), tz: tz)
        let before = (state.daily.count, state.seen.count)
        state.daily = state.daily.filter { $0.key >= dailyCut }
        state.seen = state.seen.filter { $0.value >= seenCut }
        if let first = state.firstDay, first < dailyCut { state.firstDay = state.daily.keys.min() }
        return before != (state.daily.count, state.seen.count)
    }

    /// in + 5·out + 1,25·cw + 0,1·cr. Supuesto de pesos: sirve para repartir el %, no mide cuota.
    static func weighted(_ tokens: [Int]) -> Double {
        guard tokens.count >= 4 else { return 0 }
        return Double(tokens[0]) + 5 * Double(tokens[1]) + 1.25 * Double(tokens[2]) + 0.1 * Double(tokens[3])
    }

    struct Row: Equatable {
        var group: DetailGroup
        var tokens: [Int]
        var weighted: Double
        var percent: Int
    }

    struct ModelShare: Equatable {
        var family: ModelFamily
        var percent: Int
    }

    struct Summary: Equatable {
        var rows: [Row] = []
        var models: [ModelShare] = []
        var total: Double = 0
    }

    /// Porcentajes enteros que suman 100 (mayor resto). Pesos en 0 → 0; total 0 → todo 0.
    static func percentages(_ weights: [Double]) -> [Int] {
        let total = weights.reduce(0, +)
        guard total > 0 else { return weights.map { _ in 0 } }
        let exact = weights.map { $0 / total * 100 }
        var result = exact.map { Int($0.rounded(.down)) }
        var missing = 100 - result.reduce(0, +)
        let order = exact.indices.sorted {
            let a = exact[$0] - Double(result[$0]), b = exact[$1] - Double(result[$1])
            return a != b ? a > b : $0 < $1
        }
        for index in order where missing > 0 && weights[index] > 0 {
            result[index] += 1
            missing -= 1
        }
        return result
    }

    static func summarize(daily: DetailState.Daily, days: [String]) -> Summary {
        var perGroup: [DetailGroup: [Int]] = [:]
        var perModel: [ModelFamily: Double] = [:]
        for day in days {
            guard let groups = daily[day] else { continue }
            for (groupName, models) in groups {
                guard let group = DetailGroup(rawValue: groupName) else { continue }
                for (modelName, tokens) in models where tokens.count >= 4 {
                    var sum = perGroup[group] ?? [0, 0, 0, 0]
                    for index in 0..<4 { sum[index] += tokens[index] }
                    perGroup[group] = sum
                    perModel[ModelFamily(rawValue: modelName) ?? .otro, default: 0] += weighted(tokens)
                }
            }
        }
        var rows = perGroup.map { Row(group: $0.key, tokens: $0.value, weighted: weighted($0.value), percent: 0) }
            .filter { $0.weighted > 0 }
        let order = Dictionary(uniqueKeysWithValues: DetailGroup.allCases.enumerated().map { ($1, $0) })
        rows.sort { $0.weighted != $1.weighted ? $0.weighted > $1.weighted : order[$0.group]! < order[$1.group]! }
        let total = rows.reduce(0) { $0 + $1.weighted }
        guard total > 0 else { return Summary() }
        let rowPercents = percentages(rows.map(\.weighted))
        for index in rows.indices { rows[index].percent = rowPercents[index] }
        let families = ModelFamily.allCases.filter { (perModel[$0] ?? 0) > 0 }
        let familyPercents = percentages(families.map { perModel[$0] ?? 0 })
        let models = zip(families, familyPercents).map { ModelShare(family: $0, percent: $1) }
            .sorted { $0.percent > $1.percent }
        return Summary(rows: rows, models: models, total: total)
    }

    static func summarize(state: DetailState, days: [String]) -> Summary {
        summarize(daily: state.daily, days: days)
    }

    // MARK: Formato

    private static func decimal(_ value: Double) -> String {
        String(format: "%.1f", value).replacingOccurrences(of: ".", with: ",")
    }

    /// `12`, `340k`, `1,2M`, `3,4B`: coma decimal.
    static func formatTokens(_ count: Int) -> String {
        let value = Double(max(0, count))
        if value < 999.5 { return String(Int(value.rounded())) }
        if value < 999_500 { return "\(Int((value / 1_000).rounded()))k" }
        if value < 999_950_000 { return decimal(value / 1_000_000) + "M" }
        return decimal(value / 1_000_000_000) + "B"
    }

    private static let months = ["ene", "feb", "mar", "abr", "may", "jun", "jul", "ago", "sep", "oct", "nov", "dic"]

    /// `2026-10-12` → `12-oct`.
    static func shortDay(_ key: String) -> String {
        let parts = key.split(separator: "-")
        guard parts.count == 3, let month = Int(parts[1]), (1...12).contains(month), let day = Int(parts[2]) else {
            return key
        }
        return "\(day)-\(months[month - 1])"
    }

    static func clockText(_ date: Date, tz: TimeZone) -> String {
        let parts = calendar(tz).dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }
}
