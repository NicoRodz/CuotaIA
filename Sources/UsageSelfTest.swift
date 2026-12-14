import Foundation

/// `--usage-selftest`: tabla de casos de `UsageMath`, la caché de snapshot, el registro de login y la
/// compatibilidad de las muestras con `r`/`wr` frente al parser del detector. Reloj fijo.
enum UsageSelfTest {
    private static var passed = 0
    private static var failed = 0

    static func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        if ok {
            passed += 1
            print("ok    \(name)")
        } else {
            failed += 1
            print("FALLA \(name) \(detail())")
        }
    }

    private static func near(_ a: Double?, _ b: Double, _ eps: Double = 1e-6) -> Bool {
        guard let a = a else { return false }
        return abs(a - b) <= eps
    }

    /// 2026-01-01 12:00:00 UTC, a mano para que no dependa del reloj ni de la zona.
    private static let now = Date(timeIntervalSince1970: 1_767_268_800)
    private static let hour: TimeInterval = 3_600
    private static let day: TimeInterval = 86_400

    static func run() -> Int32 {
        passed = 0
        failed = 0
        fraction()
        rate()
        projection()
        colors()
        emptyStates()
        spare()
        text()
        footer()
        pulse()
        chart()
        samples()
        cache()
        login()
        detail()
        perAccount()
        print("usage-selftest: \(passed) ok, \(failed) fallas")
        return failed == 0 ? 0 : 1
    }

    // MARK: f

    private static func fraction() {
        // (horas hasta el reset, ventana, f esperada)
        let table: [(Double, UsageMath.WindowKind, Double?)] = [
            (5, .short, 0), (2.5, .short, 0.5), (1, .short, 0.8), (0, .short, 1),
            (-0.1, .short, nil), (5.1, .short, nil),
            (84, .week, 0.5), (168, .week, 0), (24, .week, 6.0 / 7.0)
        ]
        for (hours, kind, expected) in table {
            let f = UsageMath.elapsedFraction(resetsAt: now.addingTimeInterval(hours * hour), kind: kind, now: now)
            let ok = expected == nil ? f == nil : near(f, expected!)
            check("f: reset en \(hours) h, ventana \(kind) = \(expected.map { String($0) } ?? "nil")", ok, "obtuvo \(String(describing: f))")
        }
        check("f: sin reset es nil", UsageMath.elapsedFraction(resetsAt: nil, kind: .short, now: now) == nil)
    }

    // MARK: ritmo

    private static func sample(_ minutesAgo: Double, _ s: Double) -> UsageSample {
        UsageSample(t: now.timeIntervalSince1970 - minutesAgo * 60, s: s, w: 0)
    }

    private static func rate() {
        // 20 pp en 20 min = 60 pp/h
        let ramp = [sample(20, 10), sample(15, 15), sample(10, 20), sample(5, 25), sample(0, 30)]
        check("ritmo: rampa de 1 pp/min = 60 pp/h", near(UsageMath.recentRate(samples: ramp, now: now), 60), "\(String(describing: UsageMath.recentRate(samples: ramp, now: now)))")
        let flat = [sample(10, 40), sample(5, 40), sample(0, 40)]
        check("ritmo: sin consumo = 0 (reposo)", near(UsageMath.recentRate(samples: flat, now: now), 0))
        check("ritmo: con 2 muestras es nil", UsageMath.recentRate(samples: [sample(5, 1), sample(0, 2)], now: now) == nil)
        check("ritmo: muestras fuera de los 30 min no cuentan", UsageMath.recentRate(samples: [sample(50, 1), sample(40, 2), sample(0, 3)], now: now) == nil)
        // Un reset a mitad de ventana (s cae de 95 a 2) no puede restar ni inventar consumo.
        let reset = [sample(25, 90), sample(20, 95), sample(15, 2), sample(10, 4), sample(5, 6)]
        // tramos válidos: 90→95 (5 pp, 5 min), 2→4 y 4→6 (4 pp, 10 min): 9 pp / 15 min = 36 pp/h
        check("ritmo: un delta negativo (reset) se descarta", near(UsageMath.recentRate(samples: reset, now: now), 36), "\(String(describing: UsageMath.recentRate(samples: reset, now: now)))")
        // Hueco de 20 min (Mac dormido): ese tramo no cuenta ni como consumo ni como tiempo.
        let gap = [sample(29, 10), sample(9, 50), sample(4, 52), sample(0, 53)]
        // válidos: 50→52 (2 pp, 5 min) y 52→53 (1 pp, 4 min): 3 pp / 9 min = 20 pp/h
        check("ritmo: un hueco de más de 15 min corta el tramo", near(UsageMath.recentRate(samples: gap, now: now), 20), "\(String(describing: UsageMath.recentRate(samples: gap, now: now)))")
        check("ritmo: si todos los deltas son resets es nil", UsageMath.recentRate(samples: [sample(10, 50), sample(5, 3), sample(0, 1)], now: now) == nil)
    }

    // MARK: proyección

    private static func project(
        _ kind: UsageMath.WindowKind, used: Double, hoursToReset: Double, rate: Double? = nil,
        fetchedMinutesAgo: Double = 1, wasOver: Bool = false
    ) -> UsageMath.Projection? {
        UsageMath.projection(
            kind: kind, used: used, resetsAt: now.addingTimeInterval(hoursToReset * hour),
            fetchedAt: now.addingTimeInterval(-fetchedMinutesAgo * 60), rate: rate, now: now, wasOver: wasOver
        )
    }

    private static func projection() {
        // Semana: used / f. 50 % con f = 0.5 → 100 %; 30 % con f = 0.5 → 60 %.
        if case .reach(let p)? = project(.week, used: 30, hoursToReset: 84)?.kind {
            check("semana: 30 % a mitad de semana proyecta 60 %", near(p, 60), "\(p)")
        } else { check("semana: 30 % a mitad de semana proyecta 60 %", false) }
        // 5 h con ritmo: 40 + 30 pp/h × 1 h restante = 70.
        if case .reach(let p)? = project(.short, used: 40, hoursToReset: 1, rate: 30)?.kind {
            check("5 h: used + ritmo × resto = 70", near(p, 70), "\(p)")
        } else { check("5 h: used + ritmo × resto = 70", false) }
        // Sin ritmo cae a used / f: 40 % con f = 0.8 → 50.
        if case .reach(let p)? = project(.short, used: 40, hoursToReset: 1)?.kind {
            check("5 h: sin ritmo cae a used / f = 50", near(p, 50), "\(p)")
        } else { check("5 h: sin ritmo cae a used / f = 50", false) }
        // Runway: 62 % con 33 pp/h → 38/33 h = 1 h 9 m, antes de las 2,33 h al reset.
        if case .runout(let after, let at)? = project(.short, used: 62, hoursToReset: 2.33, rate: 33)?.kind {
            check("runway: (100 − 62) / 33 h", near(after, 38.0 / 33.0 * hour, 1e-3), "\(after)")
            check("runway: la hora es now + runway", near(at.timeIntervalSince(now), after, 1e-6))
        } else { check("runway: se agota antes del reset", false) }
        // Si el runway cae después del reset, no se muestra: 40 % con 10 pp/h y 1 h → 50 %.
        if case .reach? = project(.short, used: 40, hoursToReset: 1, rate: 10)?.kind {
            check("runway: después del reset no se muestra", true)
        } else { check("runway: después del reset no se muestra", false) }
        // Semana al ritmo medio: 70 % con f = 0.5 → 140 %, se agota a las 36 h de 84 restantes.
        if case .runout(let after, _)? = project(.week, used: 70, hoursToReset: 84)?.kind {
            check("semana: 70 % a mitad de semana se agota en 36 h", near(after, 36 * hour, 1e-3), "\(after)")
        } else { check("semana: 70 % a mitad de semana se agota en 36 h", false) }
        check("runway: ritmo 0 no tiene runway", UsageMath.runway(used: 50, rate: 0) == nil)
        check("runway: ventana llena no tiene runway", UsageMath.runway(used: 100, rate: 5) == nil)
        check("runway: 50 % a 10 pp/h = 5 h", near(UsageMath.runway(used: 50, rate: 10), 5 * hour))
    }

    private static func colors() {
        let table: [(Double, Bool, UsageMath.Level)] = [
            (89.9, false, .calm), (90, false, .warn), (99.9, false, .warn), (100, false, .over),
            (95, true, .over), (90, true, .over), (89.9, true, .calm), (120, true, .over)
        ]
        for (value, wasOver, expected) in table {
            let got = UsageMath.level(projected: value, wasOver: wasOver)
            check("color: \(value) % (rojo previo: \(wasOver)) = \(expected)", got == expected, "\(got)")
        }
    }

    private static func emptyStates() {
        check("vacío: f < 0,10 oculta la proyección", project(.week, used: 30, hoursToReset: 168 - 10) == nil)
        check("vacío: f apenas sobre 0,10 la muestra", project(.week, used: 30, hoursToReset: 168 * 0.9 - 0.001) != nil)
        check("vacío: used < 5 la oculta", project(.week, used: 4.9, hoursToReset: 84) == nil)
        check("vacío: used = 5 la muestra", project(.week, used: 5, hoursToReset: 84) != nil)
        check("vacío: sin reset la oculta", UsageMath.projection(kind: .week, used: 50, resetsAt: nil, fetchedAt: now, rate: nil, now: now) == nil)
        check("vacío: dato de más de 30 min la oculta", project(.week, used: 30, hoursToReset: 84, fetchedMinutesAgo: 31) == nil)
        check("vacío: dato de 30 min aún la muestra", project(.week, used: 30, hoursToReset: 84, fetchedMinutesAgo: 30) != nil)
        check("vacío: ventana llena no se proyecta", project(.short, used: 100, hoursToReset: 1) == nil)
        check("vacío: reset vencido la oculta", project(.short, used: 50, hoursToReset: -1) == nil)
    }

    private static func spare() {
        if case .spare(let free, let after)? = project(.week, used: 42, hoursToReset: 9)?.kind {
            check("úsalo o piérdelo: 42 % usado, reset en 9 h", near(free, 58) && near(after, 9 * hour), "\(free) \(after)")
        } else { check("úsalo o piérdelo: 42 % usado, reset en 9 h", false) }
        check("úsalo o piérdelo: exactamente 50 % libre no aplica", {
            if case .spare? = project(.week, used: 50, hoursToReset: 9)?.kind { return false }
            return true
        }())
        check("úsalo o piérdelo: reset a 24 h o más no aplica", {
            if case .spare? = project(.week, used: 10, hoursToReset: 24)?.kind { return false }
            return true
        }())
        check("úsalo o piérdelo: no aplica a la ventana de 5 h", {
            if case .spare? = project(.short, used: 10, hoursToReset: 4)?.kind { return false }
            return true
        }())
        check("úsalo o piérdelo: aplica aunque used < 5", {
            if case .spare? = project(.week, used: 2, hoursToReset: 5)?.kind { return true }
            return false
        }())
        check("úsalo o piérdelo: con dato viejo se oculta", project(.week, used: 10, hoursToReset: 5, fetchedMinutesAgo: 45) == nil)
    }

    private static func text() {
        let durations: [(Double, String)] = [
            (20, "1 m"), (60, "1 m"), (45 * 60, "45 m"), (68 * 60, "1 h 8 m"), (9 * hour, "9 h"),
            (26 * hour, "1 d 2 h"), (2 * day, "2 d")
        ]
        for (seconds, expected) in durations {
            check("duración: \(seconds) s = \(expected)", UsageMath.duration(seconds) == expected, UsageMath.duration(seconds))
        }
        let reach = UsageMath.Projection(kind: .reach(percent: 94.4), level: .warn)
        check("texto: llegas a 94 %", UsageMath.text(reach) == "A este ritmo llegas a 94 %", UsageMath.text(reach))
        let spare = UsageMath.Projection(kind: .spare(free: 58, resetsIn: 9 * hour), level: .calm)
        check("texto: sobra 58 %", UsageMath.text(spare) == "Sobra 58 %; resetea en 9 h", UsageMath.text(spare))
        let out = UsageMath.text(UsageMath.Projection(kind: .runout(after: 68 * 60, at: now), level: .over))
        check("texto: se agota en 1 h 8 m", out.hasPrefix("Se agota en 1 h 8 m ("), out)
        check("edad: 30 s = ahora", UsageMath.age(of: now.addingTimeInterval(-30), now: now) == "ahora")
        check("edad: 2 min", UsageMath.age(of: now.addingTimeInterval(-120), now: now) == "hace 2 min", UsageMath.age(of: now.addingTimeInterval(-120), now: now))
        check("edad: 1 h 5 m", UsageMath.age(of: now.addingTimeInterval(-65 * 60), now: now) == "hace 1 h 5 min", UsageMath.age(of: now.addingTimeInterval(-65 * 60), now: now))
        check("reloj: más de dos ciclos es dato viejo", UsageMath.isStale(fetchedAt: now.addingTimeInterval(-601), now: now, cycle: 300))
        check("reloj: dos ciclos justos no", !UsageMath.isStale(fetchedAt: now.addingTimeInterval(-600), now: now, cycle: 300))
        check("reloj: sin fetchedAt no", !UsageMath.isStale(fetchedAt: nil, now: now, cycle: 300))
    }

    private static func footer() {
        check("pie: próxima lectura en 3 min", UsageMath.footerText(now: now, nextRead: now.addingTimeInterval(170), retryAt: nil, error: nil) == "Próxima lectura en 3 min")
        check("pie: redondea hacia arriba, mínimo 1", UsageMath.footerText(now: now, nextRead: now.addingTimeInterval(5), retryAt: nil, error: nil) == "Próxima lectura en 1 min")
        let retry = UsageMath.footerText(now: now, nextRead: now.addingTimeInterval(170), retryAt: now.addingTimeInterval(600), error: "x")
        check("pie: backoff dice la hora de reintento", retry.hasPrefix("Reintento a las ") && retry.count == "Reintento a las 00:00".count, retry)
        check("pie: error sin reintento futuro", UsageMath.footerText(now: now, nextRead: nil, retryAt: now.addingTimeInterval(-1), error: "sin conexión") == "sin conexión")
        check("pie: sin dato dice Leyendo", UsageMath.footerText(now: now, nextRead: nil, retryAt: nil, error: nil) == "Leyendo…")
    }

    // MARK: Pulso

    /// Historial de `hours` h con una muestra cada 5 min que termina en `now`. `s` sube `step` pp por
    /// muestra (`recentStep` en los últimos 30 min) y vuelve a 0 al llegar a 60: ese delta negativo es
    /// un reset que el ritmo debe descartar.
    private static func ramp(hours: Double, step: Double, recentStep: Double) -> [UsageSample] {
        let count = Int(hours * 12)
        var counter = 0.0
        var out: [UsageSample] = []
        for i in 0...count {
            let t = now.timeIntervalSince1970 - Double(count - i) * 300
            if i > 0 { counter += t > now.timeIntervalSince1970 - 1_800 ? recentStep : step }
            out.append(UsageSample(t: t, s: counter.truncatingRemainder(dividingBy: 60), w: 0))
        }
        return out
    }

    /// 30 h con una muestra cada 5 min; solo 6 cubetas de 30 min suben (1 pp por muestra = 12 pp/h) y
    /// en una de ellas `s` cae a 0 a mitad de la cubeta (reset).
    private static func habitualWithReset() -> [UsageSample] {
        var out: [UsageSample] = []
        var level = 50.0
        let active: Set<Int> = [4, 6, 8, 10, 12, 14]
        for step in stride(from: 30 * 12, through: 0, by: -1) {
            let minutesAgo = Double(step * 5)
            let bucket = Int((minutesAgo / 30).rounded(.up))
            if step < 30 * 12, active.contains(bucket) { level += 1 }
            if step == 33 { level = 0 } // 165 min atrás, dentro de la cubeta 6
            out.append(UsageSample(t: now.timeIntervalSince1970 - minutesAgo * 60, s: level, w: 0))
        }
        return out
    }

    private static func pulse() {
        let fresh = now.addingTimeInterval(-60)
        check("pulso: sin muestras dice sin lecturas recientes",
              UsageMath.pulse(samples: [], now: now, fetchedAt: fresh) == .noReadings)
        check("pulso: una muestra no alcanza (mínimo 2 en 30 min)",
              UsageMath.pulse(samples: [sample(5, 10)], now: now, fetchedAt: fresh) == .noReadings)
        check("pulso: muestras de hace más de 30 min no cuentan",
              UsageMath.pulse(samples: [sample(50, 10), sample(40, 12)], now: now, fetchedAt: fresh) == .noReadings)
        check("pulso: ritmo 0 es reposo",
              UsageMath.pulse(samples: [sample(10, 40), sample(5, 40), sample(0, 40)], now: now, fetchedAt: fresh) == .resting)
        // Con 2 muestras ya hay pulso: 5 pp en 5 min = 60 pp/h, sin historial para el múltiplo.
        if case .active(let rate, let multiple)? = UsageMath.pulse(samples: [sample(5, 10), sample(0, 15)], now: now, fetchedAt: fresh) {
            check("pulso: 2 muestras dan pp/h y no hay múltiplo", near(rate, 60) && multiple == nil, "\(rate) \(String(describing: multiple))")
        } else { check("pulso: 2 muestras dan pp/h y no hay múltiplo", false) }
        check("pulso: dato de más de 30 min oculta la fila",
              UsageMath.pulse(samples: [sample(5, 10), sample(0, 15)], now: now, fetchedAt: now.addingTimeInterval(-31 * 60)) == nil)
        check("pulso: dato de 30 min aún se muestra",
              UsageMath.pulse(samples: [sample(5, 10), sample(0, 15)], now: now, fetchedAt: now.addingTimeInterval(-30 * 60)) != nil)
        check("pulso: todos los deltas son resets = sin lecturas",
              UsageMath.pulse(samples: [sample(10, 50), sample(5, 3)], now: now, fetchedAt: fresh) == .noReadings)

        // Múltiplo: 30 h a 12 pp/h (con resets al pasar de 60) y los últimos 30 min a 24 pp/h.
        let long = ramp(hours: 30, step: 1, recentStep: 2)
        check("habitual: la mediana de ritmos activos es 12 pp/h", near(UsageMath.habitualRate(samples: long, now: now), 12), "\(String(describing: UsageMath.habitualRate(samples: long, now: now)))")
        if case .active(let rate, let multiple)? = UsageMath.pulse(samples: long, now: now, fetchedAt: fresh) {
            check("pulso: ritmo actual 24 pp/h", near(rate, 24), "\(rate)")
            check("pulso: 2,0× habitual", near(multiple, 2), "\(String(describing: multiple))")
        } else { check("pulso: ritmo y múltiplo con 30 h de historial", false) }
        let short = ramp(hours: 23, step: 1, recentStep: 2)
        check("habitual: con 23 h de historial no hay múltiplo", UsageMath.habitualRate(samples: short, now: now) == nil)
        if case .active(_, let multiple)? = UsageMath.pulse(samples: short, now: now, fetchedAt: fresh) {
            check("pulso: sin 24 h de historial se omite el múltiplo", multiple == nil)
        } else { check("pulso: sin 24 h de historial se omite el múltiplo", false) }
        let exact = ramp(hours: 24, step: 1, recentStep: 2)
        check("habitual: con 24 h justas ya hay múltiplo", UsageMath.habitualRate(samples: exact, now: now) != nil)
        check("habitual: un historial de puro reposo no tiene mediana", UsageMath.habitualRate(samples: ramp(hours: 30, step: 0, recentStep: 0), now: now) == nil)
        // Un reset dentro de una cubeta activa no la tira de la mediana: el delta negativo se descarta
        // (habitualRate) y el resto de sus pasos cuenta. Sin ese descarte la cubeta queda en ritmo
        // negativo, sale de la mediana y quedan 5 cubetas (< 6): nil.
        let withReset = habitualWithReset()
        check("habitual: un reset dentro de una cubeta activa no la descarta", near(UsageMath.habitualRate(samples: withReset, now: now), 12), "\(String(describing: UsageMath.habitualRate(samples: withReset, now: now)))")
        check("pulso: texto 33 pp/h", UsageMath.rateText(33.4) == "33 pp/h", UsageMath.rateText(33.4))
        check("pulso: texto 4,5 pp/h con coma", UsageMath.rateText(4.5) == "4,5 pp/h", UsageMath.rateText(4.5))
        check("pulso: texto 2,1× habitual", UsageMath.multipleText(2.14) == "2,1× habitual", UsageMath.multipleText(2.14))
        check("pulso: sparkline de 3 h recorta las muestras viejas", UsageMath.pulseSeries(samples: ramp(hours: 6, step: 1, recentStep: 1), now: now).count == 37)
    }

    // MARK: Historial

    /// Muestras cada 5 min entre `from` y `to` (horas antes de `now`), con `s` y `w` dados.
    private static func run(from: Double, to: Double, s: (Double) -> Double = { _ in 20 }, w: (Double) -> Double = { _ in 30 }) -> [UsageSample] {
        var out: [UsageSample] = []
        var h = from
        while h >= to {
            out.append(UsageSample(t: now.timeIntervalSince1970 - h * 3_600, s: s(h), w: w(h)))
            h -= 5.0 / 60
        }
        return out
    }

    private static func chart() {
        // 14 d a 5 min = 4.033 muestras: ≤ 148 puntos en cada rango.
        let big = run(from: 14 * 24, to: 0)
        for range in UsageMath.ChartRange.allCases {
            let series = UsageMath.reduce(samples: big, end: now, range: range)
            check("gráfico: \(range.title) se reduce a ≤ 148 puntos", series.points.count <= 148 && series.points.count > 100, "\(series.points.count)")
        }
        // Un pico de una sola muestra no puede perderse al reducir (máximo por cubeta, no promedio).
        var spiky = run(from: 14 * 24, to: 0, s: { _ in 10 })
        spiky[2_000] = UsageSample(t: spiky[2_000].t, s: 97, w: spiky[2_000].w)
        let spikySeries = UsageMath.reduce(samples: spiky, end: now, range: .fortnight)
        check("gráfico: el pico de 97 sobrevive a la reducción", spikySeries.points.contains { $0.s == 97 } && spikySeries.peakShort == 97)
        let times = spikySeries.points.map(\.t)
        check("gráfico: los puntos quedan en orden de tiempo", times == times.sorted())

        // Huecos: 8 h sin muestras corta la línea en 2 tramos, en cualquier rango; no se interpola.
        let gapped = run(from: 20, to: 14) + run(from: 6, to: 0)
        for range in [UsageMath.ChartRange.day, .week] {
            let segments = UsageMath.reduce(samples: gapped, end: now, range: range).segments
            check("hueco: 8 h corta el tramo en 2 (\(range.title))", segments.count == 2, "\(segments.count)")
            if segments.count == 2 {
                let bridged = segments[1].first!.t - segments[0].last!.t
                check("hueco: ningún tramo une los extremos del hueco (\(range.title))", bridged > 5 * 3_600, "\(bridged)")
            }
        }
        check("hueco: sin huecos queda un solo tramo", UsageMath.reduce(samples: run(from: 20, to: 0), end: now, range: .day).segments.count == 1)
        let tiny = run(from: 10, to: 9.9) + run(from: 9.5, to: 0) // 24 min de hueco con 5 min de cadencia
        check("hueco: 24 min también corta en 24 h", UsageMath.reduce(samples: tiny, end: now, range: .day).segments.count == 2)
        let brief = run(from: 10, to: 5) + run(from: 4.9, to: 0) // sin hueco real
        check("hueco: una cadencia normal no corta", UsageMath.reduce(samples: brief, end: now, range: .day).segments.count == 1)
        check("hueco: tramos en crudo se parten por gapLimit", UsageMath.chartSegments(
            [UsageMath.ChartPoint(t: 0, s: 1, w: 1), UsageMath.ChartPoint(t: 100, s: 1, w: 1), UsageMath.ChartPoint(t: 5_000, s: 1, w: 1)],
            gapLimit: 900).map(\.count) == [2, 1])

        // Reset a mitad de rango: la caída queda (diente de sierra), no se aplana ni se interpola.
        let resetting = run(from: 20, to: 0, s: { $0 > 10 ? 85 - ($0 - 10) * 0.5 : 2 + (10 - $0) * 0.5 }, w: { $0 > 10 ? 60 : 3 })
        let resetSeries = UsageMath.reduce(samples: resetting, end: now, range: .day)
        let drops = zip(resetSeries.points, resetSeries.points.dropFirst()).filter { $1.s < $0.s - 50 }.count
        check("reset: la caída de 5 h queda en el gráfico", drops == 1, "\(drops)")
        check("reset: el pico de 5 h es el máximo previo al reset", near(resetSeries.peakShort, 85, 0.01), "\(resetSeries.peakShort)")
        // Semana +N pp: suma de deltas positivos; el reset (60 → 3) no resta.
        let ramping = run(from: 20, to: 0, s: { _ in 5 }, w: { $0 > 10 ? 60 + (20 - $0) : 3 + (10 - $0) })
        let gain = UsageMath.reduce(samples: ramping, end: now, range: .day).weekGain
        check("resumen: semana suma deltas positivos y descarta el reset", near(gain, 10 + 10, 0.5), "\(gain)")
        check("resumen: texto", UsageMath.reduce(samples: ramping, end: now, range: .day).summary == "Pico 5 h 5 % · Semana +20 pp", "\(String(describing: UsageMath.reduce(samples: ramping, end: now, range: .day).summary))")

        // Reset reciente: la caída no se absorbe en el máximo de la cubeta y el borde derecho es la
        // muestra real más reciente (antes, 7 d y 14 d mostraban ~98 % tras un reset de hace 49 min).
        let nowT = now.timeIntervalSince1970
        let weekReset = run(from: 14 * 24, to: 0, s: { $0 > 0.2 ? 40 : 3 }, w: { $0 > 49.0 / 60 ? 98 : 0.5 })
        let shortReset = run(from: 14 * 24, to: 0, s: { $0 > 20.0 / 60 ? 90 : 2 }, w: { _ in 30 })
        for range in UsageMath.ChartRange.allCases {
            let weekSeries = UsageMath.reduce(samples: weekReset, end: now, range: range)
            let last = weekSeries.points.last
            check("reset reciente: el último punto es la muestra real más reciente, semana (\(range.title))",
                  last.map { $0.t == nowT && $0.w == 0.5 && $0.s == 3 } ?? false, "\(String(describing: last))")
            let resetT = nowT - 49 * 60
            check("reset reciente: nada después del reset conserva el 98 % de la semana (\(range.title))",
                  weekSeries.points.filter { $0.t > resetT }.allSatisfy { $0.w < 50 }, "\(weekSeries.points.suffix(4))")
            check("reset reciente: el 98 % previo sigue en la serie (\(range.title))",
                  weekSeries.points.contains { $0.w == 98 })
            let pts = weekSeries.points.map(\.t)
            check("reset reciente: los puntos siguen en orden de tiempo (\(range.title))", pts == pts.sorted() && Set(pts).count == pts.count)
            check("reset reciente: sigue habiendo ≤ 148 + resets puntos (\(range.title))", weekSeries.points.count <= 148 + 3, "\(weekSeries.points.count)")
            let shortSeries = UsageMath.reduce(samples: shortReset, end: now, range: range)
            let lastShort = shortSeries.points.last
            check("reset de 5 h reciente: el borde derecho es el valor posterior al reset (\(range.title))",
                  lastShort.map { $0.t == nowT && $0.s == 2 } ?? false, "\(String(describing: lastShort))")
            check("reset de 5 h reciente: nada después del reset conserva el 90 % (\(range.title))",
                  shortSeries.points.filter { $0.t > nowT - 20 * 60 }.allSatisfy { $0.s < 50 }, "\(shortSeries.points.suffix(4))")
        }
        // Sin reset, el último punto también es la muestra real (no el centro de su cubeta).
        let calm = UsageMath.reduce(samples: run(from: 14 * 24, to: 0), end: now, range: .week)
        check("último punto: sin reset también es la muestra más reciente", calm.points.last?.t == nowT, "\(String(describing: calm.points.last))")

        // Juntando historial: menos de 3 muestras en el rango.
        let two = run(from: 0.2, to: 0.1)
        check("juntando: 2 muestras no se dibujan", UsageMath.reduce(samples: two, end: now, range: .day).isGathering && UsageMath.reduce(samples: two, end: now, range: .day).summary == nil)
        check("juntando: 3 muestras sí", !UsageMath.reduce(samples: run(from: 0.3, to: 0.1), end: now, range: .day).isGathering)
        check("juntando: sin muestras", UsageMath.reduce(samples: [], end: now, range: .week).isGathering)
        check("juntando: lo que está fuera del rango no cuenta", UsageMath.reduce(samples: run(from: 60, to: 40), end: now, range: .day).isGathering)
        check("rangos: títulos y duraciones", UsageMath.ChartRange.allCases.map(\.title) == ["24 h", "7 d", "14 d"] && UsageMath.ChartRange.week.seconds == 7 * day)
    }

    // MARK: muestras r / wr y detector

    private static func samples() {
        let legacy = Data(#"{"t":1788000000,"s":1,"w":10.1}"#.utf8)
        let decoded = try? JSONDecoder().decode(UsageSample.self, from: legacy)
        check("muestra: una línea sin r/wr sigue decodificando", decoded != nil && decoded?.r == nil && decoded?.wr == nil)
        let full = UsageSample(t: 1_788_000_000, s: 1, w: 10.1, r: 1_788_010_000, wr: 1_788_400_000)
        let line = (try? JSONEncoder().encode(full)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        check("muestra: r y wr se escriben", line.contains("\"r\":1788010000") && line.contains("\"wr\":1788400000"), line)
        let plain = (try? JSONEncoder().encode(UsageSample(t: 1, s: 1, w: 1))).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        check("muestra: sin r/wr no escribe claves nulas", !plain.contains("\"r\"") && !plain.contains("null"), plain)
        let back = (try? JSONDecoder().decode(UsageSample.self, from: Data(line.utf8)))
        check("muestra: ida y vuelta con r/wr", back?.r == full.r && back?.wr == full.wr)

        // El parser del detector (UsageHistory.load) lee el mismo jsonl: con y sin r/wr debe dar lo mismo.
        let dir = NSTemporaryDirectory() + "usage-selftest-\(getpid())"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        var oldLines: [String] = [], newLines: [String] = []
        for i in 0..<40 {
            let t = 1_788_000_000 + Double(i) * 300
            let s = Double(i) * 0.5, w = 10 + Double(i) * 0.1
            oldLines.append("{\"t\":\(t),\"s\":\(s),\"w\":\(w)}")
            newLines.append("{\"t\":\(t),\"s\":\(s),\"w\":\(w),\"r\":\(t + 9_000),\"wr\":\(t + 300_000)}")
        }
        // línea mixta a mitad del archivo, como queda cuando se actualiza la app con historial previo
        let mixed = Array(oldLines[0..<20]) + Array(newLines[20..<40])
        func result(_ lines: [String], _ name: String) -> (Int, Double?, Double?)? {
            let url = URL(fileURLWithPath: dir + "/" + name)
            try? (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
            let history = UsageHistory(id: "usage-selftest", readOnly: true)
            guard (try? history.load(from: url)) != nil else { return nil }
            let r = history.result()
            return (r.sampleCount, r.median, r.currentRate)
        }
        let a = result(oldLines, "old.jsonl"), b = result(newLines, "new.jsonl"), c = result(mixed, "mixed.jsonl")
        check("detector: mismas muestras con y sin r/wr", a?.0 == 40 && b?.0 == 40 && c?.0 == 40, "\(String(describing: a)) \(String(describing: b)) \(String(describing: c))")
        check("detector: misma tasa actual con r/wr", a?.2 != nil && near(a?.2, b?.2 ?? -1) && near(a?.2, c?.2 ?? -1), "\(String(describing: a?.2)) \(String(describing: b?.2))")
    }

    // MARK: caché de snapshot

    private static func cache() {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory() + "usage-cache-\(getpid())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = SnapshotCache(directory: dir)
        check("caché: sin archivo no hay snapshot", cache.load(id: "claude") == nil)
        var snapshot = Snapshot(
            plan: "team",
            short: QuotaWindow(percent: 62.5, resetsAt: now.addingTimeInterval(2 * hour)),
            week: QuotaWindow(percent: 0, resetsAt: nil),
            details: [QuotaDetail(label: "Fable", percent: 4)],
            fetchedAt: now.addingTimeInterval(-60)
        )
        snapshot.reportsShortWindow = false
        cache.save(snapshot, id: "claude")
        check("caché: el archivo se llama snapshot-<id>.json", FileManager.default.fileExists(atPath: dir.appendingPathComponent("snapshot-claude.json").path))
        let loaded = cache.load(id: "claude")
        check("caché: ida y vuelta conserva ventanas, plan y detalle",
              loaded?.plan == "team" && near(loaded?.short?.percent, 62.5) && near(loaded?.week?.percent, 0)
                && loaded?.week?.resetsAt == nil && loaded?.details.first?.label == "Fable"
                && near(loaded?.short?.resetsAt?.timeIntervalSince(now), 2 * hour), "\(String(describing: loaded))")
        check("caché: conserva fetchedAt y reportsShortWindow", near(loaded?.fetchedAt?.timeIntervalSince(now), -60) && loaded?.reportsShortWindow == false)
        check("caché: no persiste errores", loaded?.error == nil && loaded?.retryAt == nil)
        try? "no es json".write(to: cache.url(id: "roto"), atomically: true, encoding: .utf8)
        check("caché: un archivo corrupto se ignora", cache.load(id: "roto") == nil)
    }

    // MARK: login siempre

    private static func login() {
        let exe = "/Apps/CuotaIA.app/Contents/MacOS/CuotaIA"
        let other = "/Other/CuotaIA.app/Contents/MacOS/CuotaIA"
        let mine = LoginItem.plistText(label: "com.nicorodz.cuotaia", executable: exe)
        let theirs = LoginItem.plistText(label: "com.nicorodz.cuotaia", executable: other)
        check("login: sin plist se escribe", LoginItem.needsWrite(existing: nil, executable: exe, executableExists: { _ in true }))
        check("login: con plist propio no se toca", !LoginItem.needsWrite(existing: mine, executable: exe, executableExists: { _ in true }))
        check("login: plist de otra copia que existe no se pisa", !LoginItem.needsWrite(existing: theirs, executable: exe, executableExists: { $0 == other }))
        check("login: plist a un ejecutable borrado se reescribe", LoginItem.needsWrite(existing: theirs, executable: exe, executableExists: { _ in false }))
        check("login: plist ilegible se reescribe", LoginItem.needsWrite(existing: "basura", executable: exe, executableExists: { _ in true }))
        check("login: lee la ruta del plist", LoginItem.programPath(in: mine) == exe)
        check("login: fuera de un .app no registra nada", !LoginItem().ensureRegistered(bundleURL: URL(fileURLWithPath: "/tmp/build"), executable: URL(fileURLWithPath: "/tmp/build/CuotaIA")))
    }
}
