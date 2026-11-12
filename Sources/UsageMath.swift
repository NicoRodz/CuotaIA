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
    static func recentRate(
        samples: [UsageSample], now: Date, minimumSamples: Int = rateMinimumSamples
    ) -> Double? {
        let end = now.timeIntervalSince1970
        let start = end - rateWindow
        let recent = samples.filter { $0.t >= start && $0.t <= end }.sorted { $0.t < $1.t }
        guard recent.count >= minimumSamples else { return nil }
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

    // MARK: Pulso

    /// Lo que dice la fila Pulso de la tarjeta.
    enum Pulse: Equatable {
        /// Menos de 2 muestras en 30 min (o ninguna con tramo válido): "sin lecturas recientes".
        case noReadings
        /// Ritmo 0: "en reposo".
        case resting
        /// pp/h de la ventana de 5 h; `multiple` es el cociente contra el ritmo habitual, y es nil
        /// con menos de 24 h de historial.
        case active(rate: Double, multiple: Double?)
    }

    /// Cuánto historial hace falta antes de comparar contra el ritmo habitual.
    static let habitualMinimumHistory: TimeInterval = 24 * 3_600
    /// Cubetas de ritmo activo mínimas para que la mediana signifique algo.
    static let habitualMinimumBuckets = 6
    /// Alcance de la mini-gráfica del Pulso.
    static let pulseSparkSpan: TimeInterval = 3 * 3_600

    /// Pulso de la ventana de 5 h. Nil (la fila se oculta) con un dato de más de 30 min.
    static func pulse(samples: [UsageSample], now: Date, fetchedAt: Date?) -> Pulse? {
        if let fetchedAt = fetchedAt, now.timeIntervalSince(fetchedAt) > staleAfter { return nil }
        guard let rate = recentRate(samples: samples, now: now, minimumSamples: 2) else {
            return .noReadings
        }
        guard rate > 0 else { return .resting }
        var multiple: Double?
        if let habitual = habitualRate(samples: samples, now: now), habitual > 0 {
            multiple = rate / habitual
        }
        return .active(rate: rate, multiple: multiple)
    }

    /// Mediana de los ritmos activos (> 0) del historial, en pp/h, por cubetas de 30 min. Deja fuera
    /// los últimos 30 min (el ritmo actual no se compara consigo mismo). Nil con menos de 24 h de
    /// historial o con muy pocas cubetas activas.
    static func habitualRate(samples: [UsageSample], now: Date) -> Double? {
        let sorted = samples.sorted { $0.t < $1.t }
        let end = now.timeIntervalSince1970
        guard let first = sorted.first, end - first.t >= habitualMinimumHistory else { return nil }
        let cutoff = end - rateWindow
        var gained: [Int: Double] = [:], covered: [Int: Double] = [:], pairs: [Int: Int] = [:]
        for (previous, next) in zip(sorted, sorted.dropFirst()) {
            let seconds = next.t - previous.t
            let delta = next.s - previous.s
            guard seconds > 0, seconds <= maximumGap, delta >= 0, next.t <= cutoff else { continue }
            let key = Int((next.t / rateWindow).rounded(.down))
            gained[key, default: 0] += delta
            covered[key, default: 0] += seconds
            pairs[key, default: 0] += 1
        }
        let rates = covered.compactMap { key, seconds -> Double? in
            guard (pairs[key] ?? 0) >= 2, seconds > 0 else { return nil }
            let rate = (gained[key] ?? 0) / (seconds / 3_600)
            return rate > 0 ? rate : nil
        }
        guard rates.count >= habitualMinimumBuckets else { return nil }
        let ordered = rates.sorted()
        let middle = ordered.count / 2
        return ordered.count.isMultiple(of: 2) ? (ordered[middle - 1] + ordered[middle]) / 2 : ordered[middle]
    }

    /// `s` de las últimas 3 h, para el sparkline del Pulso.
    static func pulseSeries(samples: [UsageSample], now: Date) -> [TimedSample] {
        let end = now.timeIntervalSince1970
        return samples
            .filter { $0.t >= end - pulseSparkSpan && $0.t <= end }
            .sorted { $0.t < $1.t }
            .map { TimedSample(date: Date(timeIntervalSince1970: $0.t), value: $0.s) }
    }

    static func decimal(_ value: Double, digits: Int) -> String {
        String(format: "%.\(digits)f", locale: Locale(identifier: "es_CL"), value)
    }

    static func rateText(_ rate: Double) -> String {
        (rate >= 10 ? decimal(rate, digits: 0) : decimal(rate, digits: 1)) + " pp/h"
    }

    /// "2,1× habitual".
    static func multipleText(_ multiple: Double) -> String { decimal(multiple, digits: 1) + "× habitual" }

    // MARK: Historial

    /// Rango del gráfico.
    enum ChartRange: Int, CaseIterable {
        case day, week, fortnight

        var seconds: TimeInterval {
            switch self {
            case .day: return 24 * 3_600
            case .week: return 7 * 86_400
            case .fortnight: return 14 * 86_400
            }
        }

        var title: String {
            switch self {
            case .day: return "24 h"
            case .week: return "7 d"
            case .fortnight: return "14 d"
            }
        }
    }

    /// Un punto del gráfico: lo que quedó de una cubeta (máximo de `s` y de `w`).
    struct ChartPoint: Equatable {
        let t: Double
        let s: Double
        let w: Double
    }

    /// Techo de puntos del gráfico: uno por cada 2 pt de ancho útil, aproximadamente.
    static let chartMaxPoints = 148
    /// Muestras mínimas en el rango para dibujar algo.
    static let chartMinimumSamples = 3

    struct ChartSeries {
        let range: ChartRange
        let end: Date
        /// Muestras crudas dentro del rango, antes de reducir.
        let sampleCount: Int
        let points: [ChartPoint]
        /// Un salto mayor a esto entre puntos consecutivos corta la línea.
        let gapLimit: TimeInterval
        let peakShort: Double
        /// pp de semana consumidos en el rango: suma de deltas positivos de `w`.
        let weekGain: Double

        var isGathering: Bool { sampleCount < UsageMath.chartMinimumSamples }
        var segments: [[ChartPoint]] { UsageMath.chartSegments(points, gapLimit: gapLimit) }
        /// "Pico 5 h 88 % · Semana +9 pp"; nil mientras se junta historial.
        var summary: String? {
            if isGathering { return nil }
            return "Pico 5 h \(UsageMath.decimal(peakShort, digits: 0)) % · Semana +\(UsageMath.decimal(weekGain, digits: 0)) pp"
        }
    }

    /// Reduce las muestras del rango a un máximo de 148 puntos tomando el máximo por cubeta, para no
    /// perder picos. Cada cubeta deja un punto en su centro; las vacías no dejan nada.
    ///
    /// Un reset (cualquier caída de `s` o de `w` entre dos muestras seguidas) nunca se absorbe en el
    /// máximo: parte la cubeta en tramos y cada tramo deja su propio punto (máximo del tramo, a la
    /// hora media de sus muestras), así el valor previo al reset y el posterior quedan en orden de
    /// tiempo. Además el último punto de la serie es siempre la muestra real más reciente.
    static func reduce(samples: [UsageSample], end: Date, range: ChartRange) -> ChartSeries {
        let endT = end.timeIntervalSince1970
        let startT = endT - range.seconds
        let inRange = samples.filter { $0.t >= startT && $0.t <= endT }.sorted { $0.t < $1.t }
        let width = range.seconds / Double(chartMaxPoints)
        struct Run { var first: Double; var last: Double; var s: Double; var w: Double }
        var buckets: [Int: [Run]] = [:]
        var previous: UsageSample?
        for sample in inRange {
            let index = min(chartMaxPoints - 1, Int((sample.t - startT) / width))
            var runs = buckets[index] ?? []
            let dropped = previous.map { sample.s < $0.s || sample.w < $0.w } ?? false
            if dropped || runs.isEmpty {
                runs.append(Run(first: sample.t, last: sample.t, s: sample.s, w: sample.w))
            } else {
                runs[runs.count - 1].last = sample.t
                runs[runs.count - 1].s = max(runs[runs.count - 1].s, sample.s)
                runs[runs.count - 1].w = max(runs[runs.count - 1].w, sample.w)
            }
            buckets[index] = runs
            previous = sample
        }
        var points: [ChartPoint] = []
        for index in buckets.keys.sorted() {
            let runs = buckets[index] ?? []
            let center = startT + (Double(index) + 0.5) * width
            for run in runs {
                // Cubeta sin reset: su centro (como siempre). Con reset: la hora media de cada tramo.
                let t = runs.count == 1 ? center : (run.first + run.last) / 2
                points.append(ChartPoint(t: t, s: run.s, w: run.w))
            }
        }
        if let latest = inRange.last, !points.isEmpty {
            points[points.count - 1] = ChartPoint(t: latest.t, s: latest.s, w: latest.w)
        }
        var gain = 0.0
        for (previous, next) in zip(inRange, inRange.dropFirst()) where next.w > previous.w {
            gain += next.w - previous.w
        }
        return ChartSeries(
            range: range,
            end: end,
            sampleCount: inRange.count,
            points: points,
            // Dos cubetas seguidas distan una; con una vacía de por medio ya hay un hueco real.
            gapLimit: max(maximumGap, 1.5 * width),
            peakShort: inRange.map(\.s).max() ?? 0,
            weekGain: gain
        )
    }

    /// Parte los puntos en tramos continuos: un salto mayor a `gapLimit` (Mac dormido) corta la
    /// línea. Unir los extremos inventaría consumo que no ocurrió.
    static func chartSegments(_ points: [ChartPoint], gapLimit: TimeInterval) -> [[ChartPoint]] {
        var result: [[ChartPoint]] = []
        var current: [ChartPoint] = []
        for point in points {
            if let last = current.last, point.t - last.t > gapLimit {
                result.append(current)
                current = []
            }
            current.append(point)
        }
        if !current.isEmpty { result.append(current) }
        return result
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
