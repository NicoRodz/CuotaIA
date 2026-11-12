import Foundation

/// `--usage-selftest`: tabla de casos de `UsageMath`, la caché de snapshot, el registro de login y la
/// compatibilidad de las muestras con `r`/`wr` frente al parser del detector. Reloj fijo.
enum UsageSelfTest {
    private static var passed = 0
    private static var failed = 0

    private static func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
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
        samples()
        cache()
        login()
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
