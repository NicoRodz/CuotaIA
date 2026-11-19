import Foundation

/// Casos de `--usage-selftest` para "Detalle de uso": lógica pura (dedupe, mapeo de grupos,
/// ventanas, zona horaria Chile, poda, formato) y el escáner incremental sobre un árbol temporal.
extension UsageSelfTest {
    private static let santiago = TimeZone(identifier: "America/Santiago")!
    /// 2026-11-19 15:00 UTC.
    private static let detailNow = Date(timeIntervalSince1970: 1_795_100_400)

    private static func jsonLine(
        id: String, req: String, model: String = "claude-opus-4-8", ts: String = "2026-11-18T12:00:00.000Z",
        input: Int = 10, output: Int = 20, cw: Int = 30, cr: Int = 40
    ) -> String {
        "{\"type\":\"assistant\",\"requestId\":\"\(req)\",\"timestamp\":\"\(ts)\",\"message\":{\"id\":\"\(id)\"," +
            "\"model\":\"\(model)\",\"usage\":{\"input_tokens\":\(input),\"output_tokens\":\(output)," +
            "\"cache_creation_input_tokens\":\(cw),\"cache_read_input_tokens\":\(cr)}}}"
    }

    private static func event(_ line: String) -> UsageEvent? {
        UsageDetail.parseUsageLine(Data(line.utf8), clock: DetailClock())
    }

    private static func total(_ state: DetailState) -> [Int] {
        var sum = [0, 0, 0, 0]
        for groups in state.daily.values {
            for models in groups.values {
                for tokens in models.values { for index in 0..<4 { sum[index] += tokens[index] } }
            }
        }
        return sum
    }

    private static func groupTotal(_ state: DetailState, _ group: DetailGroup) -> Int {
        state.daily.values.reduce(0) { $0 + ($1[group.rawValue]?.values.reduce(0) { $0 + $1[0] } ?? 0) }
    }

    static func detail() {
        let tz = santiago
        detailPure(tz)
        detailScanner(tz)
    }

    // MARK: lógica pura

    private static func detailPure(_ tz: TimeZone) {
        // 1 y 2: dedupe.
        var state = DetailState()
        let first = event(jsonLine(id: "m1", req: "r1"))!
        let added = UsageDetail.ingest([first, first], group: .kavero, into: &state, now: detailNow, tz: tz)
        let again = UsageDetail.ingest([first], group: .zebrands, into: &state, now: detailNow, tz: tz)
        check("detalle: mismo (id, req) repetido y en otro archivo cuenta una vez",
              added == 1 && again == 0 && total(state) == [10, 20, 30, 40] && groupTotal(state, .zebrands) == 0, "\(total(state))")
        let other = event(jsonLine(id: "m1", req: "r2"))!
        UsageDetail.ingest([other], group: .kavero, into: &state, now: detailNow, tz: tz)
        check("detalle: mismo id con otro requestId cuenta dos", total(state) == [20, 40, 60, 80], "\(total(state))")

        // 3: descartes.
        check("detalle: <synthetic> se descarta", event(jsonLine(id: "s", req: "r", model: "<synthetic>")) == nil)
        check("detalle: línea sin usage se descarta",
              event("{\"type\":\"user\",\"message\":{\"id\":\"x\",\"content\":\"hablemos del \\\"usage\\\"\"},\"requestId\":\"r\"}") == nil)
        check("detalle: sin requestId o sin id se descarta",
              event("{\"timestamp\":\"2026-11-18T12:00:00Z\",\"message\":{\"id\":\"a\",\"usage\":{\"input_tokens\":1}}}") == nil
                && event("{\"requestId\":\"r\",\"timestamp\":\"2026-11-18T12:00:00Z\",\"message\":{\"usage\":{\"input_tokens\":1}}}") == nil)
        let sparse = event("{\"requestId\":\"r\",\"timestamp\":\"2026-11-18T12:00:00Z\",\"message\":{\"id\":\"a\",\"model\":\"claude-haiku-4\",\"usage\":{\"input_tokens\":7}}}")
        check("detalle: campos de tokens ausentes cuentan 0 y la fecha sin fracción parsea",
              sparse?.tokens == [7, 0, 0, 0] && sparse?.model == .haiku, "\(String(describing: sparse))")

        // Líneas completas (parte pura del caso 4).
        let split = UsageDetail.splitCompleteLines(Data("uno\ndos\ntre".utf8))
        check("detalle: splitCompleteLines no consume la línea parcial",
              split.lines.count == 2 && split.consumed == 8 && String(data: split.lines[1], encoding: .utf8) == "dos", "\(split.consumed)")
        check("detalle: splitCompleteLines con buffer vacío o sin salto de línea",
              UsageDetail.splitCompleteLines(Data()).consumed == 0 && UsageDetail.splitCompleteLines(Data("abc".utf8)).lines.isEmpty)

        // 5 (parte pura): acciones por archivo.
        let entry = DetailState.FileEntry(inode: 7, size: 100, offset: 100)
        check("detalle: scanAction skip / resume / restart",
              UsageDetail.scanAction(entry: entry, inode: 7, size: 100) == .skip
                && UsageDetail.scanAction(entry: entry, inode: 7, size: 150) == .resume(100)
                && UsageDetail.scanAction(entry: entry, inode: 8, size: 150) == .restart
                && UsageDetail.scanAction(entry: entry, inode: 7, size: 50) == .restart
                && UsageDetail.scanAction(entry: nil, inode: 7, size: 50) == .restart)

        // 6: mapeo carpeta → grupo.
        let mapping: [(String, DetailGroup)] = [
            ("-Users-nicorodz", .home), ("-Users-nicorodz--claude", .home),
            ("-Users-nicorodz--claude-hooks", .otros), ("-Users-nicorodz-Work-Zeb-x", .zebrands),
            ("-Users-nicorodz-Desktop-Zebrands-BR", .zebrands), ("-Users-nicorodz-Documents-Personal-kavero", .kavero),
            ("-private-tmp-x", .tmp), ("-private-tmp-claude-501--Users-nicorodz-Desktop-Kavero-wt", .kavero),
            ("_dream-archive-2026-07-22", .otros), ("-Users-nicorodz-Work", .otros)
        ]
        let wrong = mapping.filter { UsageDetail.detailGroup(projectDir: $0.0) != $0.1 }.map(\.0)
        check("detalle: mapeo carpeta → grupo", wrong.isEmpty, "\(wrong)")
        check("detalle: modelFamily por substring",
              UsageDetail.modelFamily("claude-opus-4-8") == .opus && UsageDetail.modelFamily("claude-sonnet-5-5") == .sonnet
                && UsageDetail.modelFamily("claude-3-5-haiku-x") == .haiku && UsageDetail.modelFamily("gpt") == .otro)

        // 7: zona horaria Chile.
        let summer = event(jsonLine(id: "t1", req: "r", ts: "2026-11-19T02:30:00.123Z"))!
        let winter = event(jsonLine(id: "t2", req: "r", ts: "2026-07-01T03:30:00Z"))!
        check("detalle: TZ Chile verano UTC-3 (02:30Z del 19 es el 18)", UsageDetail.dayKey(summer.date, tz: tz) == "2026-11-18")
        check("detalle: TZ Chile invierno UTC-4 (03:30Z del 1-jul es el 30-jun)", UsageDetail.dayKey(winter.date, tz: tz) == "2026-06-30")
        let april = Date(timeIntervalSince1970: 1_775_476_800) // 2026-04-06 12:00 UTC
        let crossEnd = UsageDetail.rangeDays(today: april, range: .week, tz: tz)
        let sep = Date(timeIntervalSince1970: 1_788_868_800) // 2026-09-08 12:00 UTC
        let crossStart = UsageDetail.rangeDays(today: sep, range: .week, tz: tz)
        check("detalle: rango de 7 d que cruza el fin del horario de verano da 7 claves distintas",
              Set(crossEnd).count == 7 && crossEnd.first == "2026-03-31" && crossEnd.last == "2026-04-06", "\(crossEnd)")
        check("detalle: rango de 7 d que cruza el inicio del horario de verano da 7 claves distintas",
              Set(crossStart).count == 7 && crossStart.first == "2026-09-02" && crossStart.last == "2026-09-08", "\(crossStart)")

        // 8: ventanas.
        let today = UsageDetail.rangeDays(today: detailNow, range: .today, tz: tz)
        let week = UsageDetail.rangeDays(today: detailNow, range: .week, tz: tz)
        let month = UsageDetail.rangeDays(today: detailNow, range: .month, tz: tz)
        check("detalle: Hoy = 1 clave, 7 d = 7, 30 d = 30, contiguas y terminando hoy",
              today == ["2026-11-19"] && week.count == 7 && month.count == 30 && Set(month).count == 30
                && week.first == "2026-11-13" && month.first == "2026-10-21" && month.last == "2026-11-19", "\(week) \(month)")

        // 9: total 0 y mayor resto.
        let empty = UsageDetail.summarize(daily: [:], days: week)
        check("detalle: total 0 no divide por cero y no hay filas", empty.rows.isEmpty && empty.models.isEmpty && empty.total == 0)
        check("detalle: porcentajes con mayor resto suman 100",
              UsageDetail.percentages([1, 1, 1]).reduce(0, +) == 100 && UsageDetail.percentages([62, 33, 5]) == [62, 33, 5]
                && UsageDetail.percentages([0, 0]) == [0, 0] && UsageDetail.percentages([2, 1]) == [67, 33])
        var mix = DetailState()
        let day = "2026-11-18"
        mix.daily[day] = ["kavero": ["opus": [100, 100, 0, 0], "sonnet": [200, 0, 0, 0]], "home": ["haiku": [0, 0, 0, 1000]]]
        let summary = UsageDetail.summarize(state: mix, days: [day])
        check("detalle: summarize ordena por ponderado, omite ceros y % suman 100",
              summary.rows.map(\.group) == [.kavero, .home] && summary.rows.map(\.percent).reduce(0, +) == 100
                && summary.models.map(\.family) == [.opus, .sonnet, .haiku] && summary.models.map(\.percent).reduce(0, +) == 100
                && summary.rows[0].tokens == [300, 100, 0, 0], "\(summary)")
        check("detalle: ponderado in + 5·out + 1,25·cw + 0,1·cr", UsageDetail.weighted([1, 1, 4, 10]) == 12)

        // 10: poda.
        var old = DetailState()
        old.daily = ["2026-08-01": ["kavero": ["opus": [1, 1, 1, 1]]], "2026-09-30": ["kavero": ["opus": [2, 2, 2, 2]]], "2026-11-18": ["kavero": ["opus": [3, 3, 3, 3]]]]
        old.seen = ["a": "2026-08-01", "b": "2026-09-30", "c": "2026-10-10", "d": "2026-11-18"]
        old.firstDay = "2026-08-01"
        UsageDetail.prune(&old, today: detailNow, tz: tz)
        check("detalle: prune borra daily de más de 90 d y seen de más de 45 d",
              Set(old.daily.keys) == ["2026-09-30", "2026-11-18"] && Set(old.seen.keys) == ["c", "d"] && old.firstDay == "2026-09-30",
              "\(old.daily.keys.sorted()) \(old.seen.keys.sorted()) \(String(describing: old.firstDay))")
        var stale = DetailState()
        let ancient = event(jsonLine(id: "z", req: "z", ts: "2026-08-01T12:00:00Z"))!
        check("detalle: ingest ignora eventos fuera del horizonte de seen",
              UsageDetail.ingest([ancient], group: .home, into: &stale, now: detailNow, tz: tz) == 0 && stale.daily.isEmpty)

        // 11: FNV estable entre procesos.
        check("detalle: FNV-1a 64 con vectores conocidos",
              UsageDetail.fnv1a64("") == "cbf29ce484222325" && UsageDetail.fnv1a64("a") == "af63dc4c8601ec8c"
                && UsageDetail.fnv1a64("foobar") == "85944171f73967e8")
        check("detalle: dedupeKey fijo para (id, req)", UsageDetail.dedupeKey(messageId: "m", requestId: "r") == UsageDetail.fnv1a64("m|r")
                && UsageDetail.dedupeKey(messageId: "m", requestId: "r").count == 16)

        // Formato.
        let formats: [(Int, String)] = [(12, "12"), (340_000, "340k"), (1_200_000, "1,2M"), (3_400_000_000, "3,4B"),
                                        (0, "0"), (999_700, "1,0M"), (999_900_000, "999,9M"), (210_000_000, "210,0M")]
        let badFormats = formats.filter { UsageDetail.formatTokens($0.0) != $0.1 }.map { "\($0.0)→\(UsageDetail.formatTokens($0.0))" }
        check("detalle: formatTokens con coma decimal", badFormats.isEmpty, "\(badFormats)")
        check("detalle: shortDay y reloj en Chile",
              UsageDetail.shortDay("2026-10-12") == "12-oct" && UsageDetail.clockText(detailNow, tz: tz) == "12:00")
    }

    // MARK: escáner sobre un árbol temporal

    private static func detailScanner(_ tz: TimeZone) {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("cuotaia-detail-selftest-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: root) }
        let projects = root.appendingPathComponent("projects", isDirectory: true)
        let stateURL = root.appendingPathComponent("state/usage-detail-v1.json")
        func write(_ text: String, to path: String) {
            let url = projects.appendingPathComponent(path)
            try? manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? text.write(to: url, atomically: false, encoding: .utf8)
        }
        func append(_ text: String, to path: String) {
            guard let handle = FileHandle(forWritingAtPath: projects.appendingPathComponent(path).path) else { return }
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
            try? handle.close()
        }
        func makeStore() -> UsageDetailStore { UsageDetailStore(projectsDir: projects, stateURL: stateURL, tz: tz) }

        // Directorio ausente: estado vacío, sin crash.
        let missing = UsageDetailStore(projectsDir: root.appendingPathComponent("no-existe"), stateURL: stateURL, tz: tz)
        let missingStats = missing.scan(now: detailNow)
        check("detalle: directorio ausente → estado vacío sin crash",
              missingStats.filesTotal == 0 && missing.state.daily.isEmpty && missing.snapshot().daily.isEmpty)

        let kavero = "-Users-nicorodz-Documents-Personal-kavero/a.jsonl"
        let zeb = "-Users-nicorodz-Desktop-Zebrands-BR/sess/subagents/b.jsonl"
        let line1 = jsonLine(id: "m1", req: "r1", input: 100)
        let line2 = jsonLine(id: "m2", req: "r2", input: 200)
        let line3 = jsonLine(id: "m3", req: "r3", input: 400)
        write(line1 + "\n" + line2.prefix(40), to: kavero)
        write(jsonLine(id: "z1", req: "rz", input: 1000) + "\n", to: zeb)

        // Corrupto, binario e ilegible.
        write("esto no es json \"usage\" {{{\n\u{1}\u{2}\u{3}\n" + jsonLine(id: "c1", req: "rc", input: 5) + "\n", to: "-private-tmp-x/corrupto.jsonl")
        write(jsonLine(id: "p1", req: "rp", input: 9) + "\n", to: "-Users-nicorodz/ilegible.jsonl")
        chmod(projects.appendingPathComponent("-Users-nicorodz/ilegible.jsonl").path, 0o000)

        var store = makeStore()
        let stats = store.scan(now: detailNow)
        check("detalle: escáner agrupa por carpeta y lee subagents/ (kavero 100, zebrands 1000, tmp 5)",
              groupTotal(store.state, .kavero) == 100 && groupTotal(store.state, .zebrands) == 1000
                && groupTotal(store.state, .tmp) == 5, "k\(groupTotal(store.state, .kavero)) z\(groupTotal(store.state, .zebrands)) t\(groupTotal(store.state, .tmp))")
        check("detalle: archivo corrupto se ignora y archivo ilegible no tumba el escaneo",
              groupTotal(store.state, .home) == 0 && stats.filesTotal == 4 && stats.events == 3, "\(stats)")
        chmod(projects.appendingPathComponent("-Users-nicorodz/ilegible.jsonl").path, 0o644)

        // 4: línea parcial → no se consume; se completa y cuenta una vez.
        let entryAfterPartial = store.state.files[projects.appendingPathComponent(kavero).path]
        check("detalle: la línea parcial no se consume (offset al final de la última línea completa)",
              entryAfterPartial?.offset == line1.utf8.count + 1 && (entryAfterPartial?.size ?? 0) > (entryAfterPartial?.offset ?? 0), "\(String(describing: entryAfterPartial))")
        append(String(line2.dropFirst(40)) + "\n", to: kavero)
        store.scan(now: detailNow)
        check("detalle: la línea parcial se completa en la pasada siguiente y cuenta una vez",
              groupTotal(store.state, .kavero) == 300, "\(groupTotal(store.state, .kavero))")

        // Incremental: sin cambios no lee nada; con un append lee solo lo nuevo.
        let idle = store.scan(now: detailNow)
        check("detalle: sin cambios no se relee ningún archivo (conteo de archivos escaneados = 0)",
              idle.filesScanned == 0 && idle.bytesRead == 0 && idle.events == 0, "\(idle)")
        append(line3 + "\n", to: kavero)
        let grown = store.scan(now: detailNow)
        check("detalle: un append escanea solo ese archivo y suma solo lo nuevo",
              grown.filesScanned == 1 && grown.events == 1 && groupTotal(store.state, .kavero) == 700, "\(grown) k\(groupTotal(store.state, .kavero))")

        // 5: reescritura (inode nuevo, copia la historia): .restart + re-ingesta sin doble conteo.
        let before = total(store.state)
        let kaveroURL = projects.appendingPathComponent(kavero)
        try? manager.removeItem(at: kaveroURL)
        write(line1 + "\n" + line2 + "\n" + line3 + "\n" + jsonLine(id: "m4", req: "r4", input: 800) + "\n", to: kavero)
        let rewritten = store.scan(now: detailNow)
        check("detalle: archivo reescrito se reindexa desde 0 y solo suma el mensaje nuevo",
              rewritten.filesScanned == 1 && groupTotal(store.state, .kavero) == 1500 && total(store.state)[0] == before[0] + 800,
              "\(rewritten) k\(groupTotal(store.state, .kavero))")

        // Estado en disco: ida y vuelta, y una instancia nueva no cuenta dos veces.
        store = makeStore()
        let saved = store.state
        let reload = store.scan(now: detailNow)
        check("detalle: el estado persistido se recarga (daily, seen e índice) y no relee archivos",
              !saved.daily.isEmpty && !saved.seen.isEmpty && !saved.files.isEmpty && reload.filesScanned == 0 && total(store.state) == total(saved))
        let tempLeft = manager.fileExists(atPath: stateURL.path + ".tmp")
        check("detalle: la escritura es atómica (sin .tmp residual) y bajo un solo archivo", !tempLeft && manager.fileExists(atPath: stateURL.path))
        try? "{ corrupto".write(to: stateURL, atomically: false, encoding: .utf8)
        check("detalle: estado ilegible → vacío (se reindexa)", makeStore().state == DetailState())
        try? "{\"version\":99,\"files\":{},\"seen\":{},\"daily\":{}}".write(to: stateURL, atomically: false, encoding: .utf8)
        check("detalle: versión desconocida → vacío", makeStore().state == DetailState())

        // Cola de fondo: el escaneo no corre en el hilo principal y respeta minAge.
        try? manager.removeItem(at: stateURL)
        let finished = DispatchSemaphore(value: 0)
        var startedOnMain: [Bool] = []
        let scanner = DetailScanner(makeStore: { makeStore() }, deliver: { $0() }, now: { detailNow })
        scanner.onScanStart = { startedOnMain.append(Thread.isMainThread) }
        scanner.onChange = { if !scanner.snapshot.scanning, scanner.snapshot.lastScan != nil { finished.signal() } }
        scanner.requestScan()
        let completed = finished.wait(timeout: .now() + 20) == .success
        check("detalle: el escáner corre en la cola de fondo y entrega un snapshot con datos",
              completed && startedOnMain == [false] && !scanner.snapshot.daily.isEmpty && scanner.snapshot.lastScan != nil,
              "completed=\(completed) main=\(startedOnMain)")
        scanner.requestScan(minAge: 3_600)
        Thread.sleep(forTimeInterval: 0.3)
        check("detalle: requestScan con minAge reciente no relanza el escaneo", startedOnMain.count == 1, "\(startedOnMain)")
    }
}
