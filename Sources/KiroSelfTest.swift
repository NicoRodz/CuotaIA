import Foundation

/// `--kiro-selftest`: lectura de la cuota de Kiro, aritmética del ciclo mensual, historial de
/// créditos, escáner de sesiones y catálogo de modelos. Reloj y calendario fijos (UTC), sin red.
enum KiroSelfTest {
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

    private static var utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    /// 2026-11-26 12:00 UTC; el ciclo cierra el 2026-12-01 00:00 UTC (1_796_083_200).
    private static let now = Date(timeIntervalSince1970: 1_795_694_400)
    private static let reset = Date(timeIntervalSince1970: 1_796_083_200)
    private static let day: TimeInterval = 86_400

    static func run() -> Int32 {
        passed = 0
        failed = 0
        parser()
        auth()
        cycle()
        history()
        ranges()
        utcBoundary()
        axisAndModels()
        sessions()
        catalog()
        store()
        print("\n\(passed) ok, \(failed) con falla")
        return failed == 0 ? 0 : 1
    }

    // MARK: Respuesta del servidor

    /// Respuesta real de `GetUsageLimits` (26-nov-2026) sin los datos personales.
    private static let response = """
    {"daysUntilReset":0,"limits":[],"nextDateReset":1796083200.0,
     "overageConfiguration":{"overageLimit":null,"overageStatus":"DISABLED"},
     "subscriptionInfo":{"subscriptionTitle":"KIRO POWER","type":"Q_DEVELOPER_STANDALONE_POWER"},
     "usageBreakdownList":[{"currency":"USD","currentUsage":6,"currentUsageWithPrecision":6.11,
       "nextDateReset":1796083200.0,"resourceType":"CREDIT","usageLimit":10000,"usageLimitWithPrecision":10000.0}]}
    """

    private static func parser() {
        let snapshot = try? KiroUsageParser.snapshot(from: Data(response.utf8), now: now)
        check("parser: créditos usados con decimales", near(snapshot?.credits?.used, 6.11))
        check("parser: tope", near(snapshot?.credits?.limit, 10_000))
        check("parser: plan sin el prefijo Kiro", snapshot?.plan == "power", snapshot?.plan ?? "nil")
        check("parser: reset del ciclo", snapshot?.credits?.resetsAt == reset)
        check("parser: excedente apagado", snapshot?.credits?.overageEnabled == false)
        check("parser: el % sale de usado/tope", near(snapshot?.credits?.percent, 0.0611))
        check("parser: no inventa ventanas de 5 h ni semanal", snapshot?.short == nil && snapshot?.week == nil)
        check("parser: isEmpty es falso con créditos", snapshot?.isEmpty == false)

        let integers = #"{"usageBreakdownList":[{"resourceType":"CREDIT","currentUsage":6,"usageLimit":10000}]}"#
        let fallback = try? KiroUsageParser.snapshot(from: Data(integers.utf8), now: now)
        check("parser: sin decimales cae a los enteros", near(fallback?.credits?.used, 6) && near(fallback?.credits?.limit, 10_000))

        let enabled = response.replacingOccurrences(of: "DISABLED", with: "ENABLED")
        let overage = try? KiroUsageParser.snapshot(from: Data(enabled.utf8), now: now)
        check("parser: excedente activo", overage?.credits?.overageEnabled == true)

        check("parser: lista vacía es un error", (try? KiroUsageParser.snapshot(from: Data(#"{"usageBreakdownList":[]}"#.utf8), now: now)) == nil)
        check("parser: tope cero es un error (evita dividir por cero)",
              (try? KiroUsageParser.snapshot(from: Data(#"{"usageBreakdownList":[{"resourceType":"CREDIT","currentUsage":1,"usageLimit":0}]}"#.utf8), now: now)) == nil)
        check("parser: JSON roto es un error", (try? KiroUsageParser.snapshot(from: Data("no".utf8), now: now)) == nil)
    }

    private static func auth() {
        let token = KiroAuth.parseToken(#"{"access_token":"abc","expires_at":"2026-11-26T21:21:41.817398Z"}"#)
        check("auth: lee el token", token?.accessToken == "abc")
        check("auth: fecha con fracción de 6 dígitos", near(token?.expiresAt?.timeIntervalSince1970, 1_795_728_101.817, 0.001))
        check("auth: token vacío no sirve", KiroAuth.parseToken(#"{"access_token":""}"#) == nil)
        check("auth: sin fecha de vencimiento sigue sirviendo", KiroAuth.parseToken(#"{"access_token":"abc"}"#)?.expiresAt == nil)
        check("auth: fecha sin fracción", KiroAuth.parseDate("2026-11-26T21:21:41Z") == Date(timeIntervalSince1970: 1_795_728_101))
        let arn = "arn:aws:codewhisperer:eu-central-1:123:profile/X"
        check("auth: lee el arn del perfil", KiroAuth.parseProfileArn(#"{"arn":"\#(arn)","profile_name":"p"}"#) == arn)
        check("auth: región del arn", KiroAuth(accessToken: "t", expiresAt: nil, profileArn: arn).region == "eu-central-1")
        check("auth: región por defecto con arn raro", KiroAuth(accessToken: "t", expiresAt: nil, profileArn: "x").region == "us-east-1")
        check("auth: vencido", KiroAuth(accessToken: "t", expiresAt: Date(timeIntervalSince1970: 1), profileArn: arn).isExpired)
        check("auth: base inexistente es .missing", {
            if case .missing = KiroAuth.read(database: URL(fileURLWithPath: "/tmp/no-existe.sqlite3")) { return true }
            return false
        }())
    }

    // MARK: Ciclo mensual

    private static func cycle() {
        let fraction = CreditMath.cycleFraction(resetsAt: reset, now: now)
        // 25,5 días de 30.
        check("ciclo: fracción transcurrida", near(fraction, 25.5 / 30), "\(String(describing: fraction))")
        check("ciclo: antes del inicio es nil", CreditMath.cycleFraction(resetsAt: reset, now: now.addingTimeInterval(-40 * day)) == nil)
        check("ciclo: ya cerrado es nil", CreditMath.cycleFraction(resetsAt: reset, now: reset.addingTimeInterval(1)) == nil)
        check("ciclo: sin reset es nil", CreditMath.cycleFraction(resetsAt: nil, now: now) == nil)

        let credits = CreditUsage(used: 8.5, limit: 10_000, resetsAt: reset, overageEnabled: false)
        let projected = CreditMath.projectedCredits(credits, fetchedAt: now, now: now)
        check("proyección: usado / fracción", near(projected, 8.5 / (25.5 / 30)), "\(String(describing: projected))")
        check("proyección: dato viejo no proyecta",
              CreditMath.projectedCredits(credits, fetchedAt: now.addingTimeInterval(-3_600), now: now) == nil)
        check("proyección: con menos del 10 % del ciclo no proyecta",
              CreditMath.projectedCredits(credits, fetchedAt: now, now: reset.addingTimeInterval(-29 * day)) == nil)
        check("proyección: sin consumo no proyecta",
              CreditMath.projectedCredits(CreditUsage(used: 0, limit: 10_000, resetsAt: reset, overageEnabled: false), fetchedAt: now, now: now) == nil)

        check("formato: bajo 1 % lleva dos decimales", CreditMath.percentText(0.0611) == "0,06%", CreditMath.percentText(0.0611))
        check("formato: bajo 10 % lleva uno", CreditMath.percentText(4.04) == "4,0%", CreditMath.percentText(4.04))
        check("formato: desde 10 % entero", CreditMath.percentText(62.4) == "62%", CreditMath.percentText(62.4))
        check("formato: miles con punto", CreditMath.number(10_000, decimals: 0) == "10.000", CreditMath.number(10_000, decimals: 0))
        check("formato: cero sin decimales", CreditMath.credits(0) == "0")
        check("formato: créditos bajo 10", CreditMath.credits(6.11) == "6,1")
        check("eje Y: techo redondo", CreditChartView.niceMax(12.19) == 20 && CreditChartView.niceMax(0) == 2 && CreditChartView.niceMax(4) == 5)
    }

    // MARK: Historial

    private static func sample(_ daysFromNow: Double, _ used: Double, reset resetDate: Date? = reset) -> CreditSample {
        CreditSample(t: now.addingTimeInterval(daysFromNow * day).timeIntervalSince1970, used: used, reset: resetDate?.timeIntervalSince1970)
    }

    private static func history() {
        let samples = [sample(-3, 1.0), sample(-2.9, 1.5), sample(-1, 2.0), sample(-0.5, 5.0), sample(0, 5.5)]
        let daily = CreditHistoryMath.dailyCredits(samples: samples, calendar: utc)
        check("historial: suma las diferencias por día", near(daily.map(\.credits).reduce(0, +), 4.5), "\(daily.map(\.credits))")
        check("historial: la primera lectura no aporta (parte vacío)", !daily.contains { near($0.credits, 1.0) })

        // El salto es positivo a propósito: solo la regla del reset puede descartarlo.
        let crossing = [sample(-2, 1.0, reset: reset.addingTimeInterval(-30 * day)), sample(-1, 9.0)]
        check("historial: un par que cruza un reset no aporta", CreditHistoryMath.dailyCredits(samples: crossing, calendar: utc).isEmpty)
        let drop = [sample(-2, 5.0), sample(-1, 4.0)]
        check("historial: un contador que baja no aporta", CreditHistoryMath.dailyCredits(samples: drop, calendar: utc).isEmpty)
        let unordered = [sample(0, 5.5), sample(-3, 1.0), sample(-1, 2.0)]
        check("historial: ordena por tiempo", near(CreditHistoryMath.dailyCredits(samples: unordered, calendar: utc).map(\.credits).reduce(0, +), 4.5))

        let from = now.addingTimeInterval(-6 * day)
        let stats = CreditHistoryMath.stats(daily: daily, samples: samples, from: from, now: now, calendar: utc)
        // Datos desde hace 3 días: 26-nov, 25, 24 y 23 = 4 días; el resto no se midió.
        check("estadística: no cuenta días anteriores a la primera lectura", stats?.days == 4, "\(String(describing: stats?.days))")
        check("estadística: promedio incluye los días sin consumo", near(stats?.average, 4.5 / 4), "\(String(describing: stats?.average))")
        check("estadística: mínimo y máximo", near(stats?.minimum, 0) && near(stats?.maximum, 3.5), "\(String(describing: stats))")
        check("estadística: con una sola lectura no hay nada que decir",
              CreditHistoryMath.stats(daily: [], samples: [sample(0, 1)], from: from, now: now, calendar: utc) == nil)

        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("kiro-hist-\(UUID().uuidString)")
        let file = CreditHistory(directory: temp)
        file.append(used: 1, reset: reset, at: now)
        file.append(used: 2, reset: reset, at: now.addingTimeInterval(300))
        check("historial en disco: se relee tras reiniciar", CreditHistory(readOnly: true, directory: temp).samples.count == 2)
        file.append(used: 3, reset: reset, at: now.addingTimeInterval(CreditHistory.retention + 1_000))
        check("historial en disco: poda lo que pasa la retención", CreditHistory(readOnly: true, directory: temp).samples.count == 1)
        try? FileManager.default.removeItem(at: temp)
    }

    private static func ranges() {
        let samples = [sample(-3, 100.0), sample(-1, 102.0), sample(0, 105.0)]
        let cycle = KiroRanges.chart(range: .cycle, samples: samples, resetsAt: reset, now: now, calendar: utc)
        check("gráfico del ciclo: el eje va del inicio del ciclo al reset", cycle.end == reset && cycle.start == reset.addingTimeInterval(-30 * day))
        check("gráfico del ciclo: la línea parte del contador real", near(cycle.line.first?.v, 100.0) && near(cycle.line.last?.v, 105.0), "\(cycle.line)")
        check("gráfico del ciclo: marcas 1, 8, 15, 22 y 29", cycle.ticks.map(\.label).suffix(4) == ["8", "15", "22", "29"], "\(cycle.ticks.map(\.label))")

        let week = KiroRanges.chart(range: .week, samples: samples, resetsAt: reset, now: now, calendar: utc)
        check("gráfico de 7 d: la línea parte de cero (acumulado de la ventana)", near(week.line.first?.v, 0) && near(week.line.last?.v, 5.0), "\(week.line)")
        check("gráfico de 7 d: una marca por día", week.ticks.count == 7, "\(week.ticks.count)")

        let other = [sample(-2, 50.0, reset: reset.addingTimeInterval(-30 * day)), sample(-1, 7.0), sample(0, 9.0)]
        let mixed = KiroRanges.chart(range: .cycle, samples: other, resetsAt: reset, now: now, calendar: utc)
        check("gráfico del ciclo: ignora lecturas de otro ciclo", near(mixed.line.first?.v, 7.0), "\(mixed.line)")
        let empty = KiroRanges.chart(range: .cycle, samples: [], resetsAt: reset, now: now, calendar: utc)
        check("gráfico vacío: sin lecturas no hay línea ni barras", empty.line.isEmpty && empty.bars.isEmpty)
    }

    // MARK: Frontera de mes UTC vs hora de Chile

    /// 2026-12-01 01:18 UTC = 2026-11-30 22:18 en Santiago (UTC-3): el ciclo de Kiro ya reinició,
    /// pero en hora local todavía es noviembre. Todo debe seguir al reloj UTC.
    private static let edge = Date(timeIntervalSince1970: 1_796_087_880)
    private static let newReset = Date(timeIntervalSince1970: 1_798_761_600)

    private static func utcBoundary() {
        var santiago = Calendar(identifier: .gregorian)
        santiago.timeZone = TimeZone(identifier: "America/Santiago")!
        check("UTC: el caso de borde es otro día en Santiago", santiago.component(.day, from: edge) == 30 && utc.component(.day, from: edge) == 1)
        check("UTC: 'Hoy' parte a las 00:00 UTC, no a medianoche de Chile", KiroRanges.start(days: 1, now: edge) == reset, "\(KiroRanges.start(days: 1, now: edge))")
        check("UTC: 7 d parte 6 días UTC antes", KiroRanges.start(days: 7, now: edge) == reset.addingTimeInterval(-6 * day))

        let flow = [
            CreditSample(t: reset.timeIntervalSince1970 - 1_800, used: 0.5, reset: reset.timeIntervalSince1970),
            CreditSample(t: reset.timeIntervalSince1970 - 600, used: 0.8, reset: reset.timeIntervalSince1970),
            CreditSample(t: reset.timeIntervalSince1970 + 600, used: 1.0, reset: reset.timeIntervalSince1970),
            CreditSample(t: reset.timeIntervalSince1970 + 1_800, used: 2.0, reset: reset.timeIntervalSince1970)
        ]
        let daily = CreditHistoryMath.dailyCredits(samples: flow)
        check("UTC: el historial separa 30-nov y 1-dic aunque en Chile sean el mismo día",
              daily.count == 2 && daily[0].start == reset.addingTimeInterval(-day) && daily[1].start == reset
                && near(daily[0].credits, 0.3) && near(daily[1].credits, 1.2), "\(daily)")

        check("UTC: reset vencido avanza al cierre del mes siguiente", KiroRanges.effectiveReset(reset, now: edge) == newReset)
        check("UTC: reset vigente no se mueve", KiroRanges.effectiveReset(reset, now: now) == reset)
        check("UTC: el ciclo vigente parte el 1-dic 00:00 UTC", KiroRanges.cycleStart(resetsAt: KiroRanges.effectiveReset(reset, now: edge)) == reset)
        let stale = CreditUsage(used: 9_000, limit: 10_000, resetsAt: reset, overageEnabled: false)
        check("UTC: tras el reset el dato anterior se marca cerrado", CreditMath.isClosed(stale, now: edge) && !CreditMath.isClosed(stale, now: now))

        // Lecturas del ciclo que cerró (su reset es el viejo): no deben pintar el gasto del mes nuevo.
        let old = [sample(-3, 9_000.0), sample(-1, 9_500.0)]
        let chart = KiroRanges.chart(range: .cycle, samples: old, resetsAt: reset, now: edge)
        check("UTC: tras el reset el gráfico del ciclo no arrastra el gasto del mes anterior",
              chart.bars.isEmpty && chart.line.isEmpty && chart.start == reset && chart.end == newReset, "\(chart.bars) \(chart.line)")

        let turns = [
            KiroTurn(t: reset.timeIntervalSince1970 - 3_600, c: 7, m: "auto"),
            KiroTurn(t: reset.timeIntervalSince1970 + 1_800, c: 0.4, m: "auto")
        ]
        let records = [KiroSessionRecord(id: "a", group: "zebrands", turns: turns, size: 1, mtime: 1)]
        let start = KiroRanges.cycleStart(resetsAt: KiroRanges.effectiveReset(reset, now: edge))!
        let cycle = KiroSessions.summarize(records: records, from: start, to: edge, catalog: [], lastScan: nil)
        check("UTC: el detalle del ciclo cuenta solo desde el 1-dic UTC", near(cycle.measured, 0.4), "\(cycle.measured)")
        let today = KiroSessions.summarize(records: records, from: KiroRanges.start(days: 1, now: edge), to: edge, catalog: [], lastScan: nil)
        check("UTC: 'Hoy' excluye el turno de 30-nov 23:00 UTC", near(today.measured, 0.4), "\(today.measured)")
    }

    // MARK: Eje del historial y lista de modelos

    private static func axisAndModels() {
        check("eje: con 6 créditos y cuota 10.000 el tope es 10.000, no 20.000", CreditChartView.axisTop(peak: 6.11, limit: 10_000) == 10_000)
        check("eje: el dato igual a la cuota no duplica por redondeo", CreditChartView.axisTop(peak: 10_000, limit: 10_000) == 10_000)
        check("eje: el dato sobre la cuota usa el techo redondo", CreditChartView.axisTop(peak: 12_000, limit: 10_000) == 20_000)
        check("eje: sin cuota (7 d, 30 d) usa el techo redondo", CreditChartView.axisTop(peak: 6.11, limit: nil) == 10)

        func row(_ name: String, _ credits: Double) -> KiroDetail.ModelRow {
            KiroDetail.ModelRow(name: name, credits: credits, turns: credits > 0 ? 1 : 0, multiplier: 1)
        }
        let long = KiroDetail(models: [row("a", 50), row("b", 30), row("c", 12), row("d", 5), row("e", 2), row("f", 1), row("g", 0), row("h", 0)])
        let split = long.modelSplit()
        check("modelos: se ven los que cubren el 90 % del gasto", split.top.map(\.name) == ["a", "b", "c"], "\(split.top.map(\.name))")
        check("modelos: el resto (usados menores y sin uso) queda plegado", split.rest.map(\.name) == ["d", "e", "f", "g", "h"], "\(split.rest.map(\.name))")
        let flat = KiroDetail(models: (0..<9).map { row("m\($0)", 10) })
        check("modelos: tope de 5 filas visibles", flat.modelSplit().top.count == 5 && flat.modelSplit().rest.count == 4)
        let none = KiroDetail(models: [row("a", 0), row("b", 0)]).modelSplit()
        check("modelos: sin gasto todo queda plegado", none.top.isEmpty && none.rest.count == 2)
        check("marcas: Kavero se muestra como KBrands SPA", DetailGroup.kavero.title == "KBrands SPA")
    }

    // MARK: Sesiones

    private static func line(_ stamp: String, _ payload: String) -> String {
        #"{"id":"x","timestamp":"\#(stamp)","payload":\#(payload)}"#
    }

    private static func sessions() {
        check("modelo: quita el prefijo del servicio", KiroSessions.normalizeModel("qdev::auto") == "auto")
        check("modelo: sin prefijo queda igual", KiroSessions.normalizeModel("claude-sonnet-4.5") == "claude-sonnet-4.5")
        check("modelo: prefijo sin nombre no deja vacío", KiroSessions.normalizeModel("qdev::") == "qdev::")

        check("carpeta: Zebrands", KiroSessions.group(workspacePaths: ["/Users/nicorodz/Desktop/Zebrands"]) == .zebrands)
        check("carpeta: Work/Zeb", KiroSessions.group(workspacePaths: ["/Users/nicorodz/Work/Zeb"]) == .zebrands)
        check("carpeta: Kavero", KiroSessions.group(workspacePaths: ["/Users/nicorodz/Desktop/Kavero/03-codigo"]) == .kavero)
        check("carpeta: Home es solo la carpeta exacta", KiroSessions.group(workspacePaths: ["/Users/nicorodz"]) == .home)
        check("carpeta: otra cosa es Otros", KiroSessions.group(workspacePaths: ["/Users/nicorodz/Documents/Personal/CuotaIA"]) == .otros)
        check("carpeta: un proyecto gana sobre Home", KiroSessions.group(workspacePaths: ["/Users/nicorodz", "/Users/nicorodz/Desktop/Kavero"]) == .kavero)
        check("carpeta: sin rutas es Otros", KiroSessions.group(workspacePaths: []) == .otros)

        let text = [
            line("2026-11-26T12:00:01.000Z", #"{"type":"assistant","turnId":"t1","reasoningModelId":"qdev::claude-sonnet-4.5"}"#),
            line("2026-11-26T12:00:02.000Z", #"{"type":"assistant","turnId":"t1","reasoningModelId":"qdev::claude-sonnet-4.5"}"#),
            line("2026-11-26T12:00:03.000Z", #"{"type":"assistant","turnId":"t1","reasoningModelId":"qdev::auto"}"#),
            line("2026-11-26T12:00:05.000Z", #"{"type":"usage_summary","turnId":"t1","promptTurnSummaries":[{"usage":0.5}]}"#),
            line("2026-11-26T12:01:00.000Z", #"{"type":"usage_summary","turnId":"t2","promptTurnSummaries":[{"usage":0.25},{"usage":0.25}]}"#),
            line("2026-11-26T12:02:00.000Z", #"{"type":"usage_summary","turnId":"t3","promptTurnSummaries":[{"usage":0}]}"#),
            line("2026-11-26T12:03:00.000Z", #"{"type":"tool_result","turnId":"t1","content":"usage_summary en texto"}"#),
            "no es json con \"usage_summary\"",
            line("2026-11-26T12:00:09.000Z", #"{"type":"usage_summary","turnId":"t1","promptTurnSummaries":[{"usage":0.75}]}"#)
        ].joined(separator: "\n")
        let turns = KiroSessions.parseTurns(messages: Data(text.utf8), defaultModel: "auto")
        check("turnos: uno por turno con costo", turns.count == 2, "\(turns)")
        check("turnos: el modelo es el más frecuente del turno", turns.first?.m == "claude-sonnet-4.5", "\(turns)")
        check("turnos: la última lectura del turno manda", near(turns.first?.c, 0.75), "\(turns)")
        check("turnos: sin modelo registrado usa el de la sesión", turns.last?.m == "auto", "\(turns)")
        check("turnos: suma varias entradas de un mismo resumen", near(turns.last?.c, 0.5), "\(turns)")
        check("turnos: un turno sin costo no cuenta", !turns.contains { $0.c == 0 })

        let now = Self.now
        func turn(_ ago: Double, _ credits: Double, _ model: String) -> KiroTurn {
            KiroTurn(t: now.addingTimeInterval(-ago * day).timeIntervalSince1970, c: credits, m: model)
        }
        let records = [
            KiroSessionRecord(id: "a", group: "zebrands", turns: [turn(0.5, 1, "auto"), turn(10, 2, "claude-opus-4.7")], size: 1, mtime: 1),
            KiroSessionRecord(id: "b", group: "kavero", turns: [turn(0.2, 3, "modelo-retirado")], size: 1, mtime: 1),
            KiroSessionRecord(id: "c", group: "otros", turns: [], size: 1, mtime: 1)
        ]
        let catalog = [KiroModel(id: "auto", multiplier: 1), KiroModel(id: "claude-opus-4.7", multiplier: 2.2), KiroModel(id: "glm-5", multiplier: 0.5)]
        let week = KiroSessions.summarize(records: records, from: now.addingTimeInterval(-7 * day), to: now, catalog: catalog, lastScan: nil)
        check("detalle: el rango deja fuera lo anterior", near(week.measured, 4), "\(week.measured)")
        check("detalle: carpetas ordenadas por créditos", week.origins.map(\.title) == ["KBrands SPA", "Zebrands"], "\(week.origins.map(\.title))")
        check("detalle: cuenta sesiones con turnos en el rango", week.origins.map(\.sessions) == [1, 1])
        check("detalle: lista todo el catálogo más lo usado fuera de él", Set(week.models.map(\.name)) == ["auto", "claude-opus-4.7", "glm-5", "modelo-retirado"], "\(week.models.map(\.name))")
        check("detalle: los modelos sin uso quedan con cero", week.models.first { $0.name == "glm-5" }?.credits == 0)
        check("detalle: usados primero, por créditos", week.models.map(\.name).prefix(2) == ["modelo-retirado", "auto"], "\(week.models.map(\.name))")
        check("detalle: multiplicador del catálogo", week.models.first { $0.name == "auto" }?.multiplier == 1)
        check("detalle: modelo retirado sin multiplicador", week.models.first { $0.name == "modelo-retirado" }?.multiplier == nil)
        let all = KiroSessions.summarize(records: records, from: now.addingTimeInterval(-30 * day), to: now, catalog: catalog, lastScan: nil)
        check("detalle: 30 d incluye el turno viejo", near(all.measured, 6) && all.models.first { $0.name == "claude-opus-4.7" }?.turns == 1)
    }

    private static func catalog() {
        let json = #"{"models":[{"model_id":"auto","rate_multiplier":1.0},{"model_id":"glm-5","rate_multiplier":0.5},{"model_name":"sin id"}]}"#
        let models = KiroCatalog.parse(Data(json.utf8))
        check("catálogo: lee id y multiplicador", models == [KiroModel(id: "auto", multiplier: 1), KiroModel(id: "glm-5", multiplier: 0.5)], "\(models)")
        check("catálogo: basura no rompe", KiroCatalog.parse(Data("{}".utf8)).isEmpty && KiroCatalog.parse(Data("x".utf8)).isEmpty)
    }

    private static func store() {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("kiro-store-\(UUID().uuidString)")
        let sessions = temp.appendingPathComponent("sessions/bucket/sess_one")
        try? FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let messages = sessions.appendingPathComponent("messages.jsonl")
        let first = line("2026-11-26T12:00:05.000Z", #"{"type":"usage_summary","turnId":"t1","promptTurnSummaries":[{"usage":1.5}]}"#) + "\n"
        try? first.write(to: messages, atomically: true, encoding: .utf8)
        try? #"{"workspacePaths":["/Users/nicorodz/Desktop/Kavero"],"modelId":"qdev::auto"}"#
            .write(to: sessions.appendingPathComponent("session.json"), atomically: true, encoding: .utf8)

        let store = KiroSessionStore(root: temp.appendingPathComponent("sessions"), file: temp.appendingPathComponent("cache.json"))
        check("escáner: lee la sesión nueva", store.scan() == 1)
        let record = store.snapshot.records.first
        check("escáner: carpeta y turnos", record?.group == "kavero" && record?.turns.count == 1 && near(record?.turns.first?.c, 1.5), "\(String(describing: record))")
        check("escáner: modelo por defecto sin prefijo", record?.turns.first?.m == "auto")
        check("escáner: sin cambios no relee", store.scan() == 0)

        let second = first + line("2026-11-26T13:00:05.000Z", #"{"type":"usage_summary","turnId":"t2","promptTurnSummaries":[{"usage":2}]}"#) + "\n"
        try? second.write(to: messages, atomically: true, encoding: .utf8)
        check("escáner: relee una sesión que cambió", store.scan() == 1 && store.snapshot.records.first?.turns.count == 2)

        let reloaded = KiroSessionStore(root: temp.appendingPathComponent("vacio"), file: temp.appendingPathComponent("cache.json"))
        check("escáner: lo leído sobrevive si Kiro poda las sesiones", reloaded.snapshot.records.first?.turns.count == 2)
        try? FileManager.default.removeItem(at: temp)
    }
}
