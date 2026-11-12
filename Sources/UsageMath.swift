import Foundation

/// Aritmética del ritmo de consumo: fracción transcurrida, proyección, runway y "úsalo o piérdelo".
///
/// Sin AppKit y sin leer el reloj: cada función recibe `now`, de modo que la tabla de casos de
/// `--usage-selftest` fija el instante y el resultado no depende de cuándo corre.
enum UsageMath {
    /// Ventana que mide una barra: define su largo y cómo se proyecta.
    enum WindowKind {
        case short
        case week

        var length: TimeInterval {
            switch self {
            case .short: return 5 * 3_600
            case .week: return 7 * 86_400
            }
        }
    }

    /// Gris bajo 90, naranja de 90 a 99, rojo desde 100.
    enum Level: Equatable {
        case calm
        case warn
        case over
    }

    /// Lo que dice la línea bajo una barra.
    enum Kind: Equatable {
        /// "A este ritmo llegas a N %".
        case reach(percent: Double)
        /// "Se agota en X (HH:mm)": el uso toca 100 antes del reset.
        case runout(after: TimeInterval, at: Date)
        /// "Sobra N %; resetea en X": la semana está por resetear con más de la mitad sin usar.
        case spare(free: Double, resetsIn: TimeInterval)
    }

    struct Projection: Equatable {
        let kind: Kind
        let level: Level
    }

    /// Una proyección con menos de esta fracción transcurrida extrapola ruido.
    static let minimumFraction = 0.10
    /// Con menos uso que esto la proyección no dice nada útil.
    static let minimumUsed = 5.0
    /// Un dato más viejo que esto no sostiene ni ritmo ni proyección.
    static let staleAfter: TimeInterval = 30 * 60
    /// Ventana en la que se mide el ritmo reciente.
    static let rateWindow: TimeInterval = 30 * 60
    /// Mínimo de muestras dentro de la ventana de ritmo.
    static let rateMinimumSamples = 3
    /// Un hueco mayor que esto (Mac dormido) corta el tramo: interpolar inventaría consumo.
    static let maximumGap: TimeInterval = 15 * 60
    /// Umbrales de color de la proyección.
    static let warnAt = 90.0
    static let overAt = 100.0
    /// "Úsalo o piérdelo": se avisa cuando falta menos de esto para el reset semanal.
    static let spareHorizon: TimeInterval = 24 * 3_600
    static let spareMinimumFree = 50.0

    /// Fracción de la ventana ya transcurrida, `(now − (reset − L)) / L`. Nil sin reset o con un
    /// reset ya vencido (el dato describe una ventana que cerró) o más lejano que la ventana.
    static func elapsedFraction(resetsAt: Date?, kind: WindowKind, now: Date) -> Double? {
        guard let resetsAt = resetsAt else { return nil }
        let length = kind.length
        let start = resetsAt.addingTimeInterval(-length)
        let fraction = now.timeIntervalSince(start) / length
        guard fraction >= 0, fraction <= 1 else { return nil }
        return fraction
    }

    /// Ritmo de `s` en pp/h sobre los últimos 30 min. Suma los deltas no negativos entre muestras
    /// consecutivas y los divide por el tiempo que cubren. Un delta negativo es un reset de la
    /// ventana y se descarta; un hueco mayor a 15 min corta el tramo. Nil con menos de 3 muestras.
    static func recentRate(samples: [UsageSample], now: Date) -> Double? {
        let end = now.timeIntervalSince1970
        let start = end - rateWindow
        let recent = samples.filter { $0.t >= start && $0.t <= end }.sorted { $0.t < $1.t }
        guard recent.count >= rateMinimumSamples else { return nil }
        var gained = 0.0
        var covered = 0.0
        for (previous, next) in zip(recent, recent.dropFirst()) {
            let seconds = next.t - previous.t
            let delta = next.s - previous.s
            guard seconds > 0, seconds <= maximumGap, delta >= 0 else { continue }
            gained += delta
            covered += seconds
        }
        guard covered > 0 else { return nil }
        return gained / (covered / 3_600)
    }

    /// Porcentaje al que llega la ventana al reset. Semana: `used / f`. 5 h: `used + rate × resto`;
    /// sin ritmo reciente cae a `used / f`.
    static func projectedPercent(
        kind: WindowKind, used: Double, fraction: Double, rate: Double?, resetsAt: Date, now: Date
    ) -> Double {
        if kind == .short, let rate = rate {
            let remaining = max(0, resetsAt.timeIntervalSince(now)) / 3_600
            return used + rate * remaining
        }
        return used / fraction
    }

    /// Tiempo hasta llegar a 100 al ritmo dado. Nil sin ritmo positivo o con la ventana ya llena.
    static func runway(used: Double, rate: Double) -> TimeInterval? {
        guard rate > 0, used < 100 else { return nil }
        return (100 - used) / rate * 3_600
    }

    /// Color de la proyección. Histéresis solo en el color: el rojo se mantiene hasta que la
    /// proyección baje de 90.
    static func level(projected: Double, wasOver: Bool) -> Level {
        if projected >= overAt { return .over }
        if wasOver && projected >= warnAt { return .over }
        if projected >= warnAt { return .warn }
        return .calm
    }

    /// Qué decir bajo una barra, o nil cuando no hay nada fiable que decir.
    static func projection(
        kind: WindowKind,
        used: Double,
        resetsAt: Date?,
        fetchedAt: Date?,
        rate: Double?,
        now: Date,
        wasOver: Bool = false
    ) -> Projection? {
        guard let resetsAt = resetsAt else { return nil }
        if let fetchedAt = fetchedAt, now.timeIntervalSince(fetchedAt) > staleAfter { return nil }

        let untilReset = resetsAt.timeIntervalSince(now)
        if kind == .week, untilReset > 0, untilReset < spareHorizon, 100 - used > spareMinimumFree {
            return Projection(kind: .spare(free: 100 - used, resetsIn: untilReset), level: .calm)
        }

        guard let fraction = elapsedFraction(resetsAt: resetsAt, kind: kind, now: now),
              fraction >= minimumFraction, used >= minimumUsed, used < 100
        else { return nil }

        let projected = projectedPercent(
            kind: kind, used: used, fraction: fraction, rate: rate, resetsAt: resetsAt, now: now
        )
        let level = level(projected: projected, wasOver: wasOver)
        let hourlyRate = (kind == .short ? rate : nil) ?? used / (fraction * kind.length / 3_600)
        if let left = runway(used: used, rate: hourlyRate), left < untilReset {
            return Projection(kind: .runout(after: left, at: now.addingTimeInterval(left)), level: level)
        }
        return Projection(kind: .reach(percent: projected), level: level)
    }

    // MARK: Texto

    /// "1 h 8 m", "9 h", "45 m", "2 d 3 h". Redondea al minuto más cercano; nunca "0 m".
    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int((seconds / 60).rounded()))
        if minutes < 60 { return "\(minutes) m" }
        if minutes < 1_440 {
            let hours = minutes / 60, rest = minutes % 60
            return rest == 0 ? "\(hours) h" : "\(hours) h \(rest) m"
        }
        let days = minutes / 1_440, hours = (minutes % 1_440) / 60
        return hours == 0 ? "\(days) d" : "\(days) d \(hours) h"
    }

    static func clock(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "es_CL")
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    static func text(_ projection: Projection) -> String {
        switch projection.kind {
        case .reach(let percent):
            return String(format: "A este ritmo llegas a %.0f %%", percent)
        case .runout(let after, let at):
            return "Se agota en \(duration(after)) (\(clock(at)))"
        case .spare(let free, let resetsIn):
            return String(format: "Sobra %.0f %%; resetea en ", free) + duration(resetsIn)
        }
    }

    /// "hace 2 min", "hace 1 h 5 m". Menos de un minuto: "ahora".
    static func age(of fetchedAt: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(fetchedAt))
        if seconds < 60 { return "ahora" }
        return "hace \(duration(seconds))".replacingOccurrences(of: " m", with: " min")
    }

    /// El dato lleva más de dos ciclos de lectura sin renovarse.
    static func isStale(fetchedAt: Date?, now: Date, cycle: TimeInterval) -> Bool {
        guard let fetchedAt = fetchedAt else { return false }
        return now.timeIntervalSince(fetchedAt) > 2 * cycle
    }

    /// Línea de estado del pie: reintento, error o cuenta atrás de la próxima lectura.
    static func footerText(now: Date, nextRead: Date?, retryAt: Date?, error: String?) -> String {
        if let retryAt = retryAt, retryAt > now {
            return "Reintento a las \(clock(retryAt))"
        }
        if let error = error { return error }
        guard let nextRead = nextRead else { return "Leyendo…" }
        let minutes = max(1, Int(ceil(nextRead.timeIntervalSince(now) / 60)))
        return "Próxima lectura en \(minutes) min"
    }
}
