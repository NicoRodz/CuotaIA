import Foundation

/// Series de historial sintéticas y deterministas para `--render-matrix` y `--usage-selftest`.
/// Todo se calcula contra un reloj fijo: dos corridas dan los mismos píxeles.
enum UsageFixtures {
    /// 2026-01-01 12:00:00 UTC.
    static let now = Date(timeIntervalSince1970: 1_767_268_800)
    static let hour: TimeInterval = 3_600
    static let day: TimeInterval = 86_400

    struct Scenario {
        let name: String
        let note: String
        let samples: [UsageSample]
        var snapshot: Snapshot
        let range: UsageMath.ChartRange
    }

    /// Hash entero estable: la "aleatoriedad" de la actividad no puede cambiar entre corridas.
    private static func hash(_ value: Int) -> Int {
        var x = UInt64(bitPattern: Int64(value)) &* 0x9E37_79B9_7F4A_7C15
        x ^= x >> 29
        x = x &* 0xBF58_476D_1CE4_E5B9
        x ^= x >> 32
        return Int(x & 0x7FFF_FFFF)
    }

    /// Simula `duration` s de uso que terminan en `now - 60 s`, una muestra cada `step`.
    ///
    /// - `activity(t)`: pp/h que sube `s` en el instante `t`.
    /// - `shortReset` y `weekReset`: instantes de un reset de cada ventana; los demás resets caen a
    ///   múltiplos de 5 h y 7 d de ese ancla (también hacia atrás).
    /// - `gaps`: intervalos sin muestras (Mac dormido); tampoco hay consumo dentro.
    static func simulate(
        duration: TimeInterval,
        step: TimeInterval = 300,
        shortReset: Date,
        weekReset: Date,
        gaps: [ClosedRange<TimeInterval>] = [],
        activity: (TimeInterval) -> Double
    ) -> [UsageSample] {
        let end = now.timeIntervalSince1970 - 60
        let start = end - duration
        let shortAnchor = shortReset.timeIntervalSince1970
        let weekAnchor = weekReset.timeIntervalSince1970
        var samples: [UsageSample] = []
        var s = 0.0, w = 12.0
        var lastShortWindow = Int(((start - shortAnchor) / (5 * hour)).rounded(.down))
        var lastWeekWindow = Int(((start - weekAnchor) / (7 * day)).rounded(.down))
        var t = start
        while t <= end {
            let shortWindow = Int(((t - shortAnchor) / (5 * hour)).rounded(.down))
            if shortWindow != lastShortWindow { s = 0; lastShortWindow = shortWindow }
            let weekWindow = Int(((t - weekAnchor) / (7 * day)).rounded(.down))
            if weekWindow != lastWeekWindow { w = 0; lastWeekWindow = weekWindow }
            if !gaps.contains(where: { $0.contains(t) }) {
                let gain = activity(t) * step / hour
                s = min(100, s + gain)
                w = min(100, w + gain * 0.09)
                samples.append(UsageSample(
                    t: t, s: (s * 10).rounded() / 10, w: (w * 10).rounded() / 10,
                    r: nextBoundary(after: t, anchor: shortAnchor, length: 5 * hour),
                    wr: nextBoundary(after: t, anchor: weekAnchor, length: 7 * day)
                ))
            }
            t += step
        }
        return samples
    }

    static func nextBoundary(after t: TimeInterval, anchor: TimeInterval, length: TimeInterval) -> TimeInterval {
        anchor + ((t - anchor) / length).rounded(.down) * length + length
    }

    /// Jornada de trabajo con bolsillos de reposo: actividad entre 08:00 y 20:00 UTC, en tramos de
    /// 30 min que unas veces suben a ritmo parejo y otras quedan quietos.
    static func workday(_ t: TimeInterval) -> Double {
        let hourOfDay = (t / hour).truncatingRemainder(dividingBy: 24)
        guard hourOfDay >= 8, hourOfDay < 20 else { return 0 }
        let block = hash(Int(t / 1_800) + 11)
        return block % 4 == 0 ? 0 : Double(6 + block % 18)
    }

    static func snapshot(from samples: [UsageSample], shortReset: Date, weekReset: Date) -> Snapshot {
        let last = samples.last
        let weekLength = 7 * day
        let nextWeek = nextBoundary(
            after: now.timeIntervalSince1970, anchor: weekReset.timeIntervalSince1970, length: weekLength
        )
        let nextShort = nextBoundary(
            after: now.timeIntervalSince1970, anchor: shortReset.timeIntervalSince1970, length: 5 * hour
        )
        return Snapshot(
            plan: "team",
            short: QuotaWindow(percent: last?.s ?? 62, resetsAt: Date(timeIntervalSince1970: nextShort)),
            week: QuotaWindow(percent: last?.w ?? 58, resetsAt: Date(timeIntervalSince1970: nextWeek)),
            details: [QuotaDetail(label: "Fable", percent: 4)],
            fetchedAt: now.addingTimeInterval(-120)
        )
    }

    static func context(samples: [UsageSample], snapshot: Snapshot) -> PanelUI.Context {
        var context = PanelUI.Context(now: now, nextRead: now.addingTimeInterval(160), cycle: 300)
        if let rate = UsageMath.recentRate(samples: samples, now: now) { context.shortRates["claude"] = rate }
        if let pulse = UsageMath.pulse(samples: samples, now: now, fetchedAt: snapshot.fetchedAt) {
            context.pulses["claude"] = pulse
            context.pulseSeries["claude"] = UsageMath.pulseSeries(samples: samples, now: now)
        }
        return context
    }

    /// Los ocho casos de la matriz (más dos de reset reciente en 7 d y 14 d) de render del historial.
    static func scenarios() -> [Scenario] {
        func build(
            _ name: String, _ note: String, days: Double, range: UsageMath.ChartRange,
            shortResetIn: TimeInterval = 2.3 * hour, weekResetIn: TimeInterval = 2.5 * day,
            gaps: [ClosedRange<TimeInterval>] = [], activity: @escaping (TimeInterval) -> Double = { UsageFixtures.workday($0) }
        ) -> Scenario {
            let shortReset = now.addingTimeInterval(shortResetIn)
            let weekReset = now.addingTimeInterval(weekResetIn)
            let samples = simulate(
                duration: days * day, shortReset: shortReset, weekReset: weekReset, gaps: gaps, activity: activity
            )
            return Scenario(
                name: name, note: note, samples: samples,
                snapshot: snapshot(from: samples, shortReset: shortReset, weekReset: weekReset), range: range
            )
        }
        let nowT = now.timeIntervalSince1970
        let emptySnapshot = Snapshot(
            plan: "team",
            short: QuotaWindow(percent: 62, resetsAt: now.addingTimeInterval(2.33 * hour)),
            week: QuotaWindow(percent: 58, resetsAt: now.addingTimeInterval(2.5 * day)),
            details: [QuotaDetail(label: "Fable", percent: 4)],
            fetchedAt: now.addingTimeInterval(-120)
        )
        return [
            Scenario(name: "vacio", note: "sin historial", samples: [], snapshot: emptySnapshot, range: .day),
            build("40min", "40 min de historial, sin múltiplo", days: 40.0 / 1_440, range: .day,
                  activity: { _ in 36 }),
            build("14d-normal", "14 d de uso normal", days: 14, range: .fortnight),
            build("sobre-ritmo", "ritmo 3x el habitual", days: 6, range: .day,
                  shortResetIn: 1.6 * hour,
                  activity: { t in t > nowT - 45 * 60 ? 48 : workday(t) }),
            build("hueco-8h", "hueco de 8 h en las últimas 24 h", days: 3, range: .day,
                  gaps: [(nowT - 15 * hour)...(nowT - 7 * hour)],
                  activity: { t in workday(t) > 0 || t > nowT - 20 * hour ? max(workday(t), 10) : 0 }),
            build("reset-mitad", "reset de 5 h y de semana a mitad del rango", days: 3, range: .day,
                  shortResetIn: -12 * hour + 5 * hour, weekResetIn: -12 * hour,
                  activity: { t in 14 + Double(hash(Int(t / 900)) % 8) }),
            // Semana al 30 % a 9 h de su reset: "úsalo o piérdelo" (el % de la semana se fija a mano).
            {
                var scenario = build("usalo-o-pierdelo", "semana 30 % a 9 h del reset", days: 6, range: .week,
                                     weekResetIn: 9 * hour)
                scenario.snapshot.week = QuotaWindow(percent: 30, resetsAt: now.addingTimeInterval(9 * hour))
                return scenario
            }(),
            // Último dato de hace 45 min y la lectura falló: proyección y Pulso ocultos, reloj en naranja.
            {
                var scenario = build("dato-viejo-error", "dato de 45 min con error de lectura", days: 3, range: .day)
                scenario.snapshot.fetchedAt = now.addingTimeInterval(-45 * 60)
                scenario.snapshot.error = QuotaError("sin conexión")
                return scenario
            }(),
            // Semana reseteada hace 49 min y ventana de 5 h hace 20: el borde derecho debe caer a ~0.
            build("reset-reciente-7d", "reset de semana hace 49 min y de 5 h hace 20, rango 7 d", days: 14, range: .week,
                  shortResetIn: -20 * 60, weekResetIn: -49 * 60),
            build("reset-reciente-14d", "reset de semana hace 49 min y de 5 h hace 20, rango 14 d", days: 14, range: .fortnight,
                  shortResetIn: -20 * 60, weekResetIn: -49 * 60)
        ]
    }
}

/// Datos fijos de "Detalle de uso" para el renderizador: mismo reloj y mismo resultado siempre.
extension UsageFixtures {
    /// 2026-11-19 12:00 en Chile (15:00 UTC): el "hoy" de las capturas del bloque.
    static let detailNow = Date(timeIntervalSince1970: 1_795_100_400)
    static let detailTZ = TimeZone(identifier: "America/Santiago")!

    /// 30 días de agregados. `wide` infla las cifras para revisar que 284 pt alcanza con `999,9M`.
    static func detailSnapshot(wide: Bool = false) -> DetailSnapshot {
        var daily: DetailState.Daily = [:]
        let days = UsageDetail.daysBack(today: detailNow, count: 30, tz: detailTZ)
        let factor = wide ? 40 : 1
        for (index, day) in days.reversed().enumerated() {
            let k = (index % 5) + 1
            daily[day] = [
                "kavero": ["opus": [1_200 * k * factor, 11_000 * k * factor, 130_000 * k * factor, 7_000_000 * k * factor],
                           "sonnet": [900 * k * factor, 6_000 * k * factor, 90_000 * k * factor, 4_000_000 * k * factor]],
                "zebrands": ["sonnet": [300 * k * factor, 3_000 * k * factor, 30_000 * k * factor, 1_600_000 * k * factor]],
                "home": ["haiku": [150 * k * factor, 1_400 * k * factor, 20_000 * k * factor, 1_000_000 * k * factor]],
                "otros": ["opus": [10 * k, 100 * k, 500 * k, 20_000 * k]],
                "tmp": ["sonnet": [10 * k, 100 * k, 500 * k, 20_000 * k]]
            ]
        }
        if wide {
            // Una fila al tope del formato: `999,9M` en los cuatro tipos.
            daily[days[days.count - 1]]?["zebrands"] = ["sonnet": [999_900_000, 999_900_000, 999_900_000, 999_900_000]]
        }
        return DetailSnapshot(
            daily: daily, firstDay: days.first, lastScan: detailNow.addingTimeInterval(-3 * 60 + 5 * 60),
            scanning: false, progress: nil, initialScan: false, tz: detailTZ)
    }
}
