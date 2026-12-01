import Foundation

/// Una lectura del consumo del ciclo: créditos usados hasta ese instante y el reset del ciclo.
struct CreditSample: Codable, Equatable {
    let t: Double
    let used: Double
    let reset: Double?
}

/// Estadística diaria de un período: promedio, mínimo y máximo de créditos por día.
struct CreditDayStats: Equatable {
    let average: Double
    let minimum: Double
    let maximum: Double
    let days: Int
}

/// Aritmética del historial de créditos. Sin IO ni reloj propio: recibe el calendario y `now`.
enum CreditHistoryMath {
    /// Créditos consumidos por día UTC (el día de la cuota de Kiro). Cada par de lecturas seguidas del mismo ciclo aporta su
    /// diferencia al día de la lectura más reciente. Un par que cruza un reset, o cuyo contador
    /// baja, no aporta nada: no hay forma de saber cuánto se gastó antes y después del corte.
    static func dailyCredits(samples: [CreditSample], calendar: Calendar = KiroRanges.utc) -> [CreditDay] {
        let ordered = samples.sorted { $0.t < $1.t }
        var perDay: [Date: Double] = [:]
        for (previous, next) in zip(ordered, ordered.dropFirst()) {
            guard previous.reset == next.reset else { continue }
            let delta = next.used - previous.used
            guard delta > 0 else { continue }
            let day = calendar.startOfDay(for: Date(timeIntervalSince1970: next.t))
            perDay[day, default: 0] += delta
        }
        return perDay.map { CreditDay(start: $0.key, credits: $0.value) }.sorted { $0.start < $1.start }
    }

    /// Promedio, mínimo y máximo diarios entre `from` y hoy. Los días anteriores a la primera
    /// lectura no se cuentan: no son días sin consumo, son días sin medir. Nil sin dos lecturas.
    static func stats(
        daily: [CreditDay],
        samples: [CreditSample],
        from: Date,
        now: Date,
        calendar: Calendar = KiroRanges.utc
    ) -> CreditDayStats? {
        guard samples.count >= 2, let first = samples.map(\.t).min() else { return nil }
        let today = calendar.startOfDay(for: now)
        let firstDay = calendar.startOfDay(for: Date(timeIntervalSince1970: first))
        var day = max(calendar.startOfDay(for: from), firstDay)
        let byDay = Dictionary(daily.map { ($0.start, $0.credits) }, uniquingKeysWith: +)
        var values: [Double] = []
        while day <= today {
            values.append(byDay[day] ?? 0)
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        guard let low = values.min(), let high = values.max(), !values.isEmpty else { return nil }
        return CreditDayStats(
            average: values.reduce(0, +) / Double(values.count), minimum: low, maximum: high, days: values.count
        )
    }

    /// Muestras como `UsageSample` para reutilizar el Pulso: el cálculo es el mismo y la unidad
    /// (créditos en vez de puntos porcentuales) no cambia la aritmética.
    static func asUsageSamples(_ samples: [CreditSample]) -> [UsageSample] {
        samples.map { UsageSample(t: $0.t, s: $0.used, w: 0, r: $0.reset, wr: nil) }
    }

    /// Últimas 3 h del acumulado, escalado a 0…100 para el sparkline (que dibuja en ese rango).
    static func pulseSeries(samples: [CreditSample], now: Date) -> [TimedSample] {
        let raw = UsageMath.pulseSeries(samples: asUsageSamples(samples), now: now)
        guard let low = raw.map(\.value).min(), let high = raw.map(\.value).max(), high > low else {
            return raw.map { TimedSample(date: $0.date, value: 0) }
        }
        return raw.map { TimedSample(date: $0.date, value: ($0.value - low) / (high - low) * 100) }
    }
}

/// Lecturas de créditos en disco (`kiro-historial.jsonl`), una línea por lectura. El historial
/// parte vacío y se llena con cada lectura; no hay forma de reconstruir lo anterior.
final class CreditHistory {
    private(set) var samples: [CreditSample] = []
    private let file: URL
    private let isReadOnly: Bool
    /// Cuánto se conserva: más que un ciclo, para que 30 d siempre tenga con qué dibujar.
    static let retention: TimeInterval = 120 * 86_400

    init(readOnly: Bool = false, directory: URL? = nil) {
        isReadOnly = readOnly
        let folder = directory ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CuotaIA", isDirectory: true)
        file = folder.appendingPathComponent("kiro-historial.jsonl")
        if !readOnly {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        load()
    }

    private func load() {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return }
        let decoder = JSONDecoder()
        samples = text.split(separator: "\n").compactMap {
            try? decoder.decode(CreditSample.self, from: Data($0.utf8))
        }
    }

    /// Agrega una lectura y poda las que superan la retención.
    func append(used: Double, reset: Date?, at date: Date = Date()) {
        let sample = CreditSample(t: date.timeIntervalSince1970, used: used, reset: reset?.timeIntervalSince1970)
        samples.append(sample)
        let cutoff = date.addingTimeInterval(-Self.retention).timeIntervalSince1970
        let retained = samples.filter { $0.t >= cutoff }
        guard !isReadOnly else { return }
        if retained.count != samples.count {
            samples = retained
            persist()
        } else {
            appendToFile(sample)
        }
    }

    private func appendToFile(_ sample: CreditSample) {
        guard let data = try? JSONEncoder().encode(sample) else { return }
        if !FileManager.default.fileExists(atPath: file.path) {
            FileManager.default.createFile(atPath: file.path, contents: nil)
        }
        guard let handle = FileHandle(forWritingAtPath: file.path) else { return }
        defer { try? handle.close() }
        handle.seekToEndOfFile()
        handle.write(data)
        handle.write(Data("\n".utf8))
    }

    private func persist() {
        let encoder = JSONEncoder()
        let text = samples.compactMap { try? String(data: encoder.encode($0), encoding: .utf8) }
            .joined(separator: "\n") + (samples.isEmpty ? "" : "\n")
        try? text.write(to: file, atomically: true, encoding: .utf8)
    }
}
