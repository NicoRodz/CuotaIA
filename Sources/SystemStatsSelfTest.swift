import AppKit

/// `--stats-selftest`: umbrales, histéresis, delta de CPU, composición de memoria y formato.
enum SystemStatsSelfTest {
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

    private static let gib: UInt64 = 1_073_741_824

    /// Snapshot mínimo con los valores que cada prueba necesita.
    private static func snapshot(ram: Double = 50, swap: Double = 0, pressure: Int = 1) -> SystemSnapshot {
        let total = 100 * gib
        return SystemSnapshot(
            memory: MemoryComposition(total: total, app: UInt64(ram / 100 * Double(total)), wired: 0, compressed: 0),
            pressureLevel: pressure,
            swap: SwapUsage(total: 1000, used: UInt64((swap * 10).rounded())),
            cpuPercent: nil,
            cores: [],
            coreKinds: [],
            gpu: nil,
            date: Date(timeIntervalSince1970: 0)
        )
    }

    static func run() -> Int32 {
        passed = 0
        failed = 0
        thresholds()
        text()
        alerts()
        cpu()
        memory()
        sources()
        history()
        panelSpec()
        temperature()
        timeAxis()
        processes()
        alertDelivery()
        swapAndBar()
        processColumns()
        panelHeight()
        print("selftest: \(passed) ok, \(failed) fallas")
        return failed == 0 ? 0 : 1
    }

    private static func thresholds() {
        let swap: [(Double, StatLevel)] = [(79.9, .ok), (80, .ok), (80.1, .warn), (90, .warn), (90.1, .crit)]
        for (value, expected) in swap {
            let level = SystemStatsSpec.swapLevel(snapshot(swap: value))
            check("umbral swap \(value)% -> \(expected)", level == expected, "obtuvo \(level)")
        }
        let ram: [(Double, StatLevel)] = [(85, .ok), (85.5, .warn), (95, .warn), (95.5, .crit)]
        for (value, expected) in ram {
            let level = SystemStatsSpec.ramLevel(snapshot(ram: value))
            check("umbral RAM \(value)% -> \(expected)", level == expected, "obtuvo \(level)")
        }
        let pressure: [(Int, StatLevel)] = [(1, .ok), (2, .warn), (4, .crit)]
        for (value, expected) in pressure {
            let level = SystemStatsSpec.pressureLevel(snapshot(pressure: value))
            check("presión nivel \(value) -> \(expected)", level == expected, "obtuvo \(level)")
        }
        check("peor nivel: swap crítico domina", SystemStatsSpec.worstLevel(snapshot(ram: 90, swap: 95, pressure: 2)) == .crit)
        check("peor nivel: presión advertencia con todo lo demás normal", SystemStatsSpec.worstLevel(snapshot(pressure: 2)) == .warn)
        check("peor nivel: todo normal", SystemStatsSpec.worstLevel(snapshot(ram: 40, swap: 10)) == .ok)
    }

    private static func text() {
        check("texto de barra", SystemStatsSpec.barText(snapshot(ram: 78, swap: 86)) == "RAM 78% · SW 86%",
              SystemStatsSpec.barText(snapshot(ram: 78, swap: 86)))
        check("texto de barra redondea", SystemStatsSpec.barText(snapshot(ram: 77.6, swap: 85.4)) == "RAM 78% · SW 85%")
        check("GB con coma decimal", SystemStatsSpec.gigabytes(UInt64(18.7 * Double(gib))) == "18,7")
        check("GB redondo sin decimales", SystemStatsSpec.gigabytes(24 * gib, trimWhole: true) == "24")
        check("GB redondo con decimales por defecto", SystemStatsSpec.gigabytes(24 * gib) == "24,0")
        check("GB no redondo conserva decimal", SystemStatsSpec.gigabytes(UInt64(7.04 * Double(gib)), trimWhole: true) == "7,0"
              || SystemStatsSpec.gigabytes(UInt64(7.04 * Double(gib)), trimWhole: true) == "7")
    }

    private static func alerts() {
        var gate = SystemAlertGate()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        func at(_ minutes: Double) -> Date { t0.addingTimeInterval(minutes * 60) }
        check("alerta swap: 90 exacto no dispara", !gate.evaluate(.swap, value: 90, now: at(0)))
        check("alerta swap: entra en crítico dispara", gate.evaluate(.swap, value: 91, now: at(1)))
        check("alerta swap: sigue crítico no repite", !gate.evaluate(.swap, value: 95, now: at(2)))
        check("alerta swap: 76% (sobre el rearme) no rearma", { _ = gate.evaluate(.swap, value: 76, now: at(3)); return !gate.evaluate(.swap, value: 92, now: at(40)) }())
        check("alerta swap: bajo 75% rearma", !gate.evaluate(.swap, value: 70, now: at(41)))
        // Tiempos siempre crecientes. Último aviso en at(1); entrar de nuevo a los 41 min ya pasó el intervalo.
        check("alerta swap: reentrada pasado el intervalo dispara", gate.evaluate(.swap, value: 92, now: at(42)))
        _ = gate.evaluate(.swap, value: 60, now: at(43))
        check("alerta swap: nueva entrada dentro de 30 min se silencia", !gate.evaluate(.swap, value: 92, now: at(50)))
        check("alerta swap: silenciada sigue callada dentro del intervalo", !gate.evaluate(.swap, value: 93, now: at(60)))
        check("alerta swap: silenciada avisa en el primer tick pasados 30 min", gate.evaluate(.swap, value: 93, now: at(73)))
        check("alerta swap: y luego no repite", !gate.evaluate(.swap, value: 93, now: at(74)))
        var gateSilenced = SystemAlertGate()
        _ = gateSilenced.evaluate(.swap, value: 95, now: at(0))
        _ = gateSilenced.evaluate(.swap, value: 60, now: at(1))
        check("alerta swap: entrada silenciada no avisa", !gateSilenced.evaluate(.swap, value: 95, now: at(5)))
        _ = gateSilenced.evaluate(.swap, value: 85, now: at(10))
        check("alerta swap: silenciada que baja a zona media y vuelve avisa pasado el intervalo",
              gateSilenced.evaluate(.swap, value: 95, now: at(31)))
        // Rearme tras silencio y pasado el intervalo.
        var gate2 = SystemAlertGate()
        _ = gate2.evaluate(.swap, value: 95, now: at(0))
        _ = gate2.evaluate(.swap, value: 60, now: at(1))
        check("alerta swap: reentrada pasados 30 min dispara", gate2.evaluate(.swap, value: 95, now: at(31)))
        var gate3 = SystemAlertGate()
        check("alerta presión: nivel 2 no dispara", !gate3.evaluate(.pressure, value: 2, now: at(0)))
        check("alerta presión: nivel 4 dispara", gate3.evaluate(.pressure, value: 4, now: at(1)))
        check("alerta presión: nivel 4 sostenido no repite", !gate3.evaluate(.pressure, value: 4, now: at(2)))
        var gate4 = SystemAlertGate()
        check("alerta temperatura: 100 exacto no dispara", !gate4.evaluate(.temperature, value: 100, now: at(0)))
        check("alerta temperatura: 101 dispara", gate4.evaluate(.temperature, value: 101, now: at(1)))
        _ = gate4.evaluate(.temperature, value: 86, now: at(2))
        check("alerta temperatura: 86 (sobre 85) no rearma", !gate4.evaluate(.temperature, value: 105, now: at(60)))
        var gate5 = SystemAlertGate()
        check("alertas: cada tipo tiene su propio estado",
              gate5.evaluate(.swap, value: 95, now: at(0)) && gate5.evaluate(.pressure, value: 4, now: at(0)))
    }

    /// Snapshot con swap, RAM y SoC explícitos (los bytes de swap en GiB).
    private static func system(ram: Double = 50, swapGB: Double, swapTotalGB: Double, celsius: Double? = nil,
                               source: TemperatureReading.Source = .soc, pressure: Int = 1) -> SystemSnapshot {
        var shot = snapshot(ram: ram, pressure: pressure)
        shot.swap = SwapUsage(total: UInt64(swapTotalGB * Double(gib)), used: UInt64(swapGB * Double(gib)))
        shot.temperature = celsius.map { TemperatureReading(celsius: $0, source: source, sensorCount: 1, hottestSensor: nil) }
        return shot
    }

    private static func swapAndBar() {
        // Swap: manda el porcentaje; el absoluto >= 10 GB solo sube a warn.
        check("swap: 9 GB de 10 (90%) es warn por porcentaje", SystemStatsSpec.swapLevel(system(swapGB: 9, swapTotalGB: 10)) == .warn)
        check("swap: 9,5 GB de 10 (95%) es crit", SystemStatsSpec.swapLevel(system(swapGB: 9.5, swapTotalGB: 10)) == .crit)
        check("swap: 10 GB de 40 (25%) escala a warn por absoluto", SystemStatsSpec.swapLevel(system(swapGB: 10, swapTotalGB: 40)) == .warn)
        check("swap: 9,9 GB de 40 (25%) sigue ok", SystemStatsSpec.swapLevel(system(swapGB: 9.9, swapTotalGB: 40)) == .ok)
        check("swap: absoluto enorme con % bajo nunca es crit", SystemStatsSpec.swapLevel(system(swapGB: 30, swapTotalGB: 100)) == .warn)
        check("swap: 6 GB de 8 (75%) es ok", SystemStatsSpec.swapLevel(system(swapGB: 6, swapTotalGB: 8)) == .ok)
        var gate = SystemAlertGate()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        check("swap: alerta por % ignora el absoluto (12 GB de 40 no avisa)",
              SystemStatsSpec.alerts(system(swapGB: 12, swapTotalGB: 40), gate: &gate, now: t0).isEmpty)
        check("swap: alerta por % sí avisa (9,5 de 10)",
              SystemStatsSpec.alerts(system(swapGB: 9.5, swapTotalGB: 10), gate: &gate, now: t0).map { $0.kind } == [.swap])
        // Texto: absoluto + relativo en panel y tooltip.
        check("swap: texto absoluto y relativo", SystemStatsSpec.swapText(SwapUsage(total: 10 * gib, used: UInt64(9.1 * Double(gib)))) == "9,1 de 10 GB · 91%")
        let tip = SystemStatsSpec.barTooltip(system(ram: 88, swapGB: 9.1, swapTotalGB: 10, celsius: 92))
        check("tooltip: RAM y swap con GB y %", tip.contains("RAM: 88,0 de 100 GB · 88%") && tip.contains("Swap: 9,1 de 10 GB · 91%"), tip)
        check("tooltip: incluye la temperatura del SoC", tip.contains("SoC: 92 °C"), tip)
        // Barra: temperatura solo con SoC >= warn.
        func text(_ celsius: Double?, source: TemperatureReading.Source = .soc) -> String {
            SystemStatsSpec.barText(system(ram: 78, swapGB: 8.6, swapTotalGB: 10, celsius: celsius, source: source))
        }
        check("barra: sin lectura no muestra temperatura", text(nil) == "RAM 78% · SW 86%", text(nil))
        check("barra: SoC 90 (ok) no muestra temperatura", text(90) == "RAM 78% · SW 86%", text(90))
        check("barra: SoC 92 (warn) agrega 92°", text(92) == "RAM 78% · SW 86% · 92°", text(92))
        check("barra: SoC 103 (crit) agrega 103°", text(103) == "RAM 78% · SW 86% · 103°", text(103))
        check("barra: la batería nunca agrega temperatura", text(120, source: .battery) == "RAM 78% · SW 86%", text(120, source: .battery))
        // Cada segmento con su propio nivel.
        let mixed = SystemStatsSpec.barSegments(system(ram: 40, swapGB: 9.5, swapTotalGB: 10, celsius: 95))
        check("barra: niveles por segmento (RAM ok, swap crit, temp warn)",
              mixed.map { $0.level } == [.ok, .crit, .warn] && mixed.map { $0.kind } == [.ram, .swap, .temperature],
              "\(mixed)")
        let pressured = SystemStatsSpec.barSegments(system(ram: 40, swapGB: 1, swapTotalGB: 10, pressure: 4))
        check("barra: la presión crítica tiñe el segmento de RAM, no el de swap",
              pressured.map { $0.level } == [.crit, .ok], "\(pressured)")
        // Paleta: la temperatura tiene tonos propios, distintos de la memoria, y todos cambian con la apariencia.
        func segment(_ kind: SystemStatsSpec.BarSegment.Kind, _ level: StatLevel) -> SystemStatsSpec.BarSegment {
            SystemStatsSpec.BarSegment(kind: kind, text: "", level: level)
        }
        func rgb(_ color: NSColor, _ name: NSAppearance.Name) -> [CGFloat] {
            var out: [CGFloat] = []
            NSAppearance(named: name)!.performAsCurrentDrawingAppearance {
                let c = color.usingColorSpace(.sRGB)!
                out = [c.redComponent, c.greenComponent, c.blueComponent]
            }
            return out
        }
        let tempWarn = BarPalette.color(segment(.temperature, .warn))
        let tempCrit = BarPalette.color(segment(.temperature, .crit))
        let memWarn = BarPalette.color(segment(.swap, .warn))
        let memCrit = BarPalette.color(segment(.ram, .crit))
        check("paleta: memoria warn/crit y temperatura warn/crit son cuatro tonos distintos",
              Set([tempWarn, tempCrit, memWarn, memCrit].map { rgb($0, .aqua).description }).count == 4)
        check("paleta: temperatura warn es amarillo (R y G altos, B bajo) en claro y oscuro",
              [NSAppearance.Name.aqua, .darkAqua].allSatisfy { let c = rgb(tempWarn, $0); return c[0] > 0.6 && c[1] > 0.45 && c[2] < 0.1 })
        check("paleta: temperatura crit es magenta (R y B altos, G bajo) en claro y oscuro",
              [NSAppearance.Name.aqua, .darkAqua].allSatisfy { let c = rgb(tempCrit, $0); return c[0] > 0.7 && c[2] > 0.45 && c[1] < 0.4 })
        check("paleta: memoria warn/crit se mantiene naranjo/rojo",
              rgb(memWarn, .darkAqua)[0] > 0.9 && rgb(memWarn, .darkAqua)[1] > 0.4 && rgb(memCrit, .darkAqua)[0] > 0.9 && rgb(memCrit, .darkAqua)[1] < 0.4)
        check("paleta: el tono claro es más oscuro que el oscuro (contraste en barra clara)",
              [tempWarn, tempCrit, memWarn, memCrit].allSatisfy { rgb($0, .aqua).reduce(0, +) < rgb($0, .darkAqua).reduce(0, +) })
        check("paleta: segmento ok usa el color de etiqueta", BarPalette.color(segment(.swap, .ok)) == NSColor.labelColor)
        let title = BarPalette.title(system(ram: 78, swapGB: 9.5, swapTotalGB: 10, celsius: 103))
        var seen: [String: NSColor] = [:]
        title.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: title.length)) { value, range, _ in
            if let color = value as? NSColor { seen[(title.string as NSString).substring(with: range)] = color }
        }
        check("barra: cada segmento del título lleva su color", seen["103°"] == tempCrit && seen["SW 95%"] == memCrit && seen["RAM 78% · "] == NSColor.labelColor,
              "\(seen.keys.sorted())")
    }

    /// Columnas fijas de la fila de procesos: un nombre largo no mueve la barra ni el valor.
    private static func processColumns() {
        func frames(_ name: String, _ value: String) -> (CGRect, CGRect, CGRect, CGFloat) {
            let row = ProcessRowView()
            row.appearance = NSAppearance(named: .aqua)
            row.set(SystemStatsSpec.ProcessRow(name: name, value: value, fraction: 0.5), animated: false)
            row.layoutSubtreeIfNeeded()
            let views = row.arrangedSubviews
            return (views[0].frame, views[1].frame, views[2].frame, row.fittingSize.width)
        }
        let short = frames("Xcode", "910 MB")
        let long = frames("Google Chrome Helper (Renderer) de una pestaña con nombre larguísimo", "2,4 GB")
        check("procesos: la barra queda en la misma columna con nombre corto o largo", short.1.minX == long.1.minX && short.1.width == 44,
              "\(short.1) vs \(long.1)")
        check("procesos: el valor queda en la misma columna", short.2 == long.2 && abs(short.2.width - 66) < 0.01, "\(short.2) vs \(long.2)")
        check("procesos: la fila mantiene el ancho del panel con un nombre largo", long.3 == PanelChrome.rowWidth, "\(long.3)")
        check("procesos: el nombre largo no pasa de su columna", abs(long.0.width - (ProcessRowView.nameWidth + 4)) < 0.01 && long.0.minX <= 0, "\(long.0)")
        let row = ProcessRowView()
        row.set(SystemStatsSpec.ProcessRow(name: "x", value: "1 MB", fraction: 1), animated: false)
        let nameField = row.arrangedSubviews[0] as? NSTextField
        check("procesos: nombre alineado a la izquierda y truncado con …",
              nameField?.lineBreakMode == .byTruncatingTail && nameField?.alignment == .left)
        let valueField = row.arrangedSubviews[2] as? NSTextField
        check("procesos: valor alineado a la derecha", valueField?.alignment == .right)
    }

    private static func cpu() {
        let a = CoreTicks(user: 100, system: 50, idle: 850, nice: 0)
        let b = CoreTicks(user: 150, system: 70, idle: 930, nice: 0)
        // Delta: user 50 + system 20 = 70 ocupado de 150 en total.
        let busy = CoreTicks.busy(from: a, to: b)
        check("delta de CPU: 70 de 150 ticks", abs(busy - 70.0 / 150.0) < 1e-9, "\(busy)")
        check("delta de CPU: sin avance devuelve 0", CoreTicks.busy(from: a, to: a) == 0)
        let allIdle = CoreTicks(user: 100, system: 50, idle: 1_000, nice: 0)
        check("delta de CPU: todo idle devuelve 0", CoreTicks.busy(from: a, to: allIdle) == 0)
        let allBusy = CoreTicks(user: 200, system: 50, idle: 850, nice: 0)
        check("delta de CPU: todo ocupado devuelve 1", CoreTicks.busy(from: a, to: allBusy) == 1)
        let wrapPrevious = CoreTicks(user: UInt32.max - 9, system: 0, idle: 0, nice: 0)
        let wrapCurrent = CoreTicks(user: 10, system: 0, idle: 20, nice: 0)
        check("delta de CPU: sobrevive al desborde de 32 bits",
              abs(CoreTicks.busy(from: wrapPrevious, to: wrapCurrent) - 20.0 / 40.0) < 1e-9)
        let niced = CoreTicks(user: 100, system: 50, idle: 850, nice: 30)
        check("delta de CPU: nice cuenta como ocupado", CoreTicks.busy(from: a, to: niced) == 1)
    }

    private static func memory() {
        let page: UInt64 = 16_384
        let memory = MemoryComposition(
            pageSize: page, total: 24 * gib,
            internalPages: 415_860, purgeablePages: 4_566, wiredPages: 268_319, compressorPages: 618_452
        )
        check("memoria: app = internal - purgeable", memory.app == (415_860 - 4_566) * page)
        check("memoria: usada = app + wired + comprimida",
              memory.used == memory.app + memory.wired + memory.compressed)
        check("memoria: usada + libre = total", memory.used + memory.free == memory.total)
        check("memoria: porcentaje en rango", memory.usedPercent > 0 && memory.usedPercent < 100)
        let inverted = MemoryComposition(
            pageSize: page, total: gib, internalPages: 10, purgeablePages: 50, wiredPages: 0, compressorPages: 0
        )
        check("memoria: purgeable > internal no desborda", inverted.app == 0)
        let over = MemoryComposition(total: gib, app: 2 * gib, wired: 0, compressed: 0)
        check("memoria: usada nunca supera el total", over.used == gib && over.free == 0)
        check("swap: porcentaje", SwapUsage(total: 10_240, used: 5_120).percent == 50)
        check("swap deshabilitado (total 0) da 0%", SwapUsage(total: 0, used: 0).percent == 0)
    }

    private static func sources() {
        let apple: [String: Any] = ["Device Utilization %": 23, "Renderer Utilization %": 21, "In use system memory": 1_573_732_352]
        let gpu = GPUStats.parse(apple)
        check("GPU: lee utilización y memoria", gpu?.devicePercent == 23 && gpu?.memoryInUse == 1_573_732_352)
        check("GPU: sin Device Utilization no hay lectura", GPUStats.parse(["Renderer Utilization %": 5]) == nil)
        check("GPU: acota a 100", GPUStats.parse(["Device Utilization %": 140])?.devicePercent == 100)
        // El M5 expone los ids 0-5 como E y 6-9 como P: el orden de ids no sigue a los niveles.
        var clusters: [Int: String] = [:]
        for id in 0..<10 { clusters[id] = id < 6 ? "E" : "P" }
        let kinds = SystemSampler.kinds(fromClusters: clusters)
        check("núcleos: ids 0-5 E y 6-9 P", kinds == Array(repeating: .efficiency, count: 6) + Array(repeating: .performance, count: 4))
        clusters[3] = "X"
        check("núcleos: cluster desconocido anula la lectura", SystemSampler.kinds(fromClusters: clusters) == nil)
        check("núcleos: ids con hueco anulan la lectura", SystemSampler.kinds(fromClusters: [0: "E", 2: "P"]) == nil)
        check("sampler: la primera muestra no inventa CPU", SystemSampler().sample().cpuPercent == nil)
        let sampler = SystemSampler()
        _ = sampler.sample()
        let second = sampler.sample()
        check("sampler: segunda muestra trae CPU en 0…100",
              (second.cpuPercent ?? -1) >= 0 && (second.cpuPercent ?? 101) <= 100, "\(String(describing: second.cpuPercent))")
        check("sampler: un uso por núcleo, con su tipo", second.cores.count == second.coreKinds.count && !second.cores.isEmpty)
        check("sampler: RAM y swap reales coherentes", second.memory.total > 0 && second.swap.used <= second.swap.total)
    }

    private static func history() {
        var ring = RingBuffer<Int>(capacity: 3)
        for value in 1...5 { ring.append(value) }
        check("historial: descarta lo más antiguo y conserva el orden", ring.values == [3, 4, 5])
    }

    private static func panelSpec() {
        let (shot, _) = SystemStatsCLI.fixture()
        let panel = SystemStatsSpec.panel(shot)
        check("panel: P primero y E después", panel.cpuCores.prefix(4).allSatisfy { $0.kind == .performance }
              && panel.cpuCores.suffix(6).allSatisfy { $0.kind == .efficiency })
        check("panel: conteo P/E", panel.performanceCount == 4 && panel.efficiencyCount == 6)
        check("panel: el primer núcleo mostrado es el id 6 (0,88)", panel.cpuCores.first?.fraction == 0.88)
        check("panel: segmentos suman 1", abs(panel.segments.map { $0.fraction }.reduce(0, +) - 1) < 1e-9)
        check("panel: texto de swap", panel.swapText == "9,1 de 10 GB · 91%", panel.swapText)
        check("panel: presión advertencia", panel.pressureText == "Presión alta" && panel.pressureLevel == .warn)
        let first = SystemStatsSpec.panel(snapshot())
        check("panel: sin CPU muestra guion", first.cpuHeadline == "—" && first.gpuHeadline == "—")
    }

    // MARK: Fase 3: temperatura

    private static func temperature() {
        let sensors: [(name: String, celsius: Double)] = [
            ("PMU tdie1", 78.5), ("PMU tdie2", 67.5), ("PMU2 tdie3", 82.25),
            ("PMU tdev1", -9201.14), ("PMU tcal", 99), ("NAND CH0 temp", 46), ("gas gauge battery", 31.3)
        ]
        let soc = TemperatureReading.soc(from: sensors)
        check("temperatura: SoC = máximo de los sensores die", soc?.celsius == 82.25 && soc?.sensorCount == 3, "\(String(describing: soc))")
        check("temperatura: ignora tcal, tdev, NAND y batería (aunque sean más calientes)",
              TemperatureReading.soc(from: [("PMU tcal", 120), ("NAND CH0 temp", 110)]) == nil)
        check("temperatura: descarta lecturas imposibles (-9201, NaN, 0)",
              TemperatureReading.soc(from: [("PMU tdie1", -9201), ("PMU tdie2", .nan), ("PMU tdie3", 0)]) == nil)
        check("temperatura: batería en centésimas de °C", TemperatureReading.battery(centiDegrees: 3041)?.celsius == 30.41
              && TemperatureReading.battery(centiDegrees: 3041)?.source == .battery)
        check("temperatura: batería imposible no da lectura", TemperatureReading.battery(centiDegrees: 0) == nil)
        func level(_ celsius: Double, _ source: TemperatureReading.Source = .soc) -> StatLevel {
            var shot = snapshot()
            shot.temperature = TemperatureReading(celsius: celsius, source: source, sensorCount: 1, hottestSensor: nil)
            return SystemStatsSpec.temperatureLevel(shot)
        }
        let table: [(Double, StatLevel)] = [(90, .ok), (90.1, .warn), (100, .warn), (100.1, .crit)]
        for (value, expected) in table {
            check("umbral temperatura \(value) °C -> \(expected)", level(value) == expected, "obtuvo \(level(value))")
        }
        check("temperatura: la batería nunca alerta ni pinta nivel", level(120, .battery) == .ok)
        check("temperatura: sin lectura es normal", SystemStatsSpec.temperatureLevel(snapshot()) == .ok)
        var shot = snapshot()
        shot.temperature = soc
        let panel = SystemStatsSpec.panel(shot)
        check("panel: temperatura SoC con rótulo", panel.temperatureHeadline == "82 °C" && panel.temperatureCaption == "SoC · máx. de 3 sensores",
              "\(panel.temperatureHeadline) / \(panel.temperatureCaption)")
        shot.temperature = TemperatureReading.battery(centiDegrees: 3041)
        check("panel: batería rotulada Batería", SystemStatsSpec.panel(shot).temperatureCaption == "Batería")
        check("panel: sin temperatura muestra guion", SystemStatsSpec.panel(snapshot()).temperatureHeadline == "—")
        let live = TemperatureSensors().read()
        check("sensores reales: hay lectura plausible (SoC o batería)", live.map { TemperatureReading.plausible($0.celsius) } ?? false,
              "\(String(describing: live))")
    }

    // MARK: Eje temporal de los sparklines

    private static func timeAxis() {
        let end = Date(timeIntervalSince1970: 10_000)
        // 10 s de cadencia hasta los 120 s finales y 2 s después: mezcla de cadencias.
        var samples: [TimedSample] = []
        var age = 290.0
        while age > 120 { samples.append(TimedSample(date: end.addingTimeInterval(-age), value: 50)); age -= 10 }
        while age >= 0 { samples.append(TimedSample(date: end.addingTimeInterval(-age), value: 50)); age -= 2 }
        let segments = TimeSeries.segments(samples, end: end)
        let points = segments.flatMap { $0 }
        check("eje temporal: sin huecos queda un solo tramo", segments.count == 1, "\(segments.count)")
        check("eje temporal: la muestra más nueva cae en x = 1", abs((points.last?.x ?? 0) - 1) < 1e-9)
        let at60 = points.first { abs($0.x - (1 - 60.0 / 300)) < 1e-9 }
        check("eje temporal: una muestra de hace 60 s cae en x = 0,8 aunque hubiera otra cadencia antes", at60 != nil)
        let at200 = points.first { abs($0.x - (1 - 200.0 / 300)) < 1e-9 }
        check("eje temporal: una muestra de hace 200 s cae en x = 1/3", at200 != nil)
        // Por índice, los pasos de 10 s y de 2 s serían iguales; por tiempo, no.
        let steps = zip(points, points.dropFirst()).map { $1.x - $0.x }
        check("eje temporal: paso de 10 s es 5 veces el de 2 s", abs((steps.first ?? 0) / (steps.last ?? 1) - 5) < 1e-6,
              "\(String(describing: steps.first)) \(String(describing: steps.last))")
        let old = [TimedSample(date: end.addingTimeInterval(-301), value: 10), TimedSample(date: end.addingTimeInterval(-300), value: 10),
                   TimedSample(date: end.addingTimeInterval(1), value: 10)]
        check("eje temporal: omite fuera de ventana, conserva el borde de 300 s",
              TimeSeries.segments(old, end: end).flatMap { $0 }.count == 1)
        let gap = [TimedSample(date: end.addingTimeInterval(-200), value: 10), TimedSample(date: end.addingTimeInterval(-199), value: 10),
                   TimedSample(date: end.addingTimeInterval(-100), value: 20), TimedSample(date: end.addingTimeInterval(-98), value: 20)]
        check("eje temporal: un hueco de más de 30 s corta la línea", TimeSeries.segments(gap, end: end).count == 2)
        check("eje temporal: valores se acotan a 0…1",
              TimeSeries.segments([TimedSample(date: end, value: 250)], end: end).first?.first?.y == 1)
        // Historial: recorte por tiempo y no por conteo.
        var history = SystemHistory()
        var shot = snapshot()
        for index in 0..<400 {
            shot.cpuPercent = Double(index)
            shot.date = end.addingTimeInterval(Double(index) * 2)
            history.record(shot)
        }
        let newest = shot.date
        check("historial: solo guarda los últimos 5 min", history.cpu.values.allSatisfy { newest.timeIntervalSince($0.date) <= 300 }
              && history.cpu.values.count == 151, "\(history.cpu.values.count)")
        var sparse = SystemHistory()
        for index in 0..<20 {
            shot.cpuPercent = 1
            shot.date = end.addingTimeInterval(Double(index) * 10)
            sparse.record(shot)
        }
        check("historial: a 10 s conserva todo dentro de la ventana (no recorta por conteo)", sparse.cpu.values.count == 20)
        shot.cpuPercent = nil
        shot.date = newest.addingTimeInterval(2)
        history.record(shot)
        check("historial: sin CPU no agrega muestra", history.cpu.values.last?.value == 399)
        let (fixtureShot, fixtureHistory) = SystemStatsCLI.fixture()
        check("fixture: el historial termina en la fecha del snapshot", fixtureHistory.cpu.values.last?.date == fixtureShot.date)
    }

    // MARK: Fase 4: procesos

    private static func processes() {
        let list = [
            ProcessUsage(pid: 1, name: "a", footprint: 500 * 1_048_576, cpuPercent: 5),
            ProcessUsage(pid: 2, name: "b", footprint: 3 * gib, cpuPercent: 70),
            ProcessUsage(pid: 3, name: "c", footprint: 2 * gib, cpuPercent: nil),
            ProcessUsage(pid: 4, name: "d", footprint: 2 * gib, cpuPercent: 12),
            ProcessUsage(pid: 5, name: "e", footprint: 100 * 1_048_576, cpuPercent: 0.3),
            ProcessUsage(pid: 6, name: "f", footprint: 900 * 1_048_576, cpuPercent: 40),
            ProcessUsage(pid: 7, name: "g", footprint: 1 * gib, cpuPercent: 1)
        ]
        let byMemory = SystemStatsSpec.topProcesses(list, sort: .memory)
        check("procesos: top 5 por RAM ordenado, empate por pid", byMemory.map { $0.name } == ["b", "c", "d", "g", "f"], "\(byMemory.map { $0.name })")
        check("procesos: valores de RAM en GB o MB", byMemory.first?.value == "3,0 GB" && byMemory.last?.value == "900 MB",
              "\(byMemory.map { $0.value })")
        let byCPU = SystemStatsSpec.topProcesses(list, sort: .cpu)
        check("procesos: top 5 por CPU omite los sin delta", byCPU.map { $0.name } == ["b", "f", "d", "a", "g"], "\(byCPU.map { $0.name })")
        check("procesos: fracción relativa al primero", byMemory.first?.fraction == 1 && abs((byCPU[1].fraction) - 40.0 / 70) < 1e-9)
        check("procesos: lista vacía da lista vacía", SystemStatsSpec.topProcesses([], sort: .cpu).isEmpty)
        check("procesos: CPU formatea decimales bajo 10 y enteros desde 10",
              SystemStatsSpec.cpuText(4.3) == "4,3%" && SystemStatsSpec.cpuText(34.4) == "34%", SystemStatsSpec.cpuText(4.3))
        check("CPU por proceso: 0,5 s de 1 s = 50%",
              ProcessSampler.cpuPercent(previousNs: 1_000_000_000, currentNs: 1_500_000_000, wallSeconds: 1) == 50)
        check("CPU por proceso: pid reciclado (contador retrocede) no inventa uso",
              ProcessSampler.cpuPercent(previousNs: 5, currentNs: 1, wallSeconds: 1) == nil)
        check("CPU por proceso: sin tiempo transcurrido es nil",
              ProcessSampler.cpuPercent(previousNs: 1, currentNs: 2, wallSeconds: 0) == nil)
        check("CPU por proceso: mach ticks a ns con timebase 125/3",
              ProcessSampler.nanoseconds(machTicks: 24, timebase: mach_timebase_info_data_t(numer: 125, denom: 3)) == 1_000)
        let sampler = SystemSampler()
        check("sampler: sin pedir procesos no los recorre", sampler.sample().processes.isEmpty)
        _ = sampler.sample(includeProcesses: true)
        Thread.sleep(forTimeInterval: 0.3)
        let live = sampler.sample(includeProcesses: true).processes
        check("sampler real: lista procesos con huella", live.count > 20 && live.contains { $0.footprint > 0 }, "\(live.count)")
        check("sampler real: la segunda lectura trae CPU", live.contains { $0.cpuPercent != nil })
        let me = live.first { $0.pid == getpid() }
        check("sampler real: se ve a sí mismo con nombre y huella", me != nil && !(me?.name.isEmpty ?? true) && (me?.footprint ?? 0) > 0)
    }

    // MARK: Fase 4: alertas

    private static func alertDelivery() {
        let t0 = Date(timeIntervalSince1970: 2_000_000)
        func shot(swap: Double = 10, pressure: Int = 1, celsius: Double? = nil, source: TemperatureReading.Source = .soc) -> SystemSnapshot {
            var value = snapshot(swap: swap, pressure: pressure)
            value.temperature = celsius.map { TemperatureReading(celsius: $0, source: source, sensorCount: 1, hottestSensor: nil) }
            return value
        }
        var gate = SystemAlertGate()
        check("alertas: todo normal no avisa", SystemStatsSpec.alerts(shot(celsius: 60), gate: &gate, now: t0).isEmpty)
        let hot = SystemStatsSpec.alerts(shot(celsius: 103), gate: &gate, now: t0.addingTimeInterval(60))
        check("alertas: SoC a 103 °C avisa una vez con el valor", hot.map { $0.kind } == [.temperature] && hot.first?.title == "Mac a 103 °C",
              "\(hot)")
        check("alertas: SoC sigue caliente no repite", SystemStatsSpec.alerts(shot(celsius: 105), gate: &gate, now: t0.addingTimeInterval(120)).isEmpty)
        var batteryGate = SystemAlertGate()
        check("alertas: la batería no dispara la de temperatura",
              SystemStatsSpec.alerts(shot(celsius: 150, source: .battery), gate: &batteryGate, now: t0).isEmpty)
        var multi = SystemAlertGate()
        let all = SystemStatsSpec.alerts(shot(swap: 95, pressure: 4, celsius: 101), gate: &multi, now: t0)
        check("alertas: swap, presión y temperatura salen juntas", all.map { $0.kind } == [.swap, .pressure, .temperature], "\(all.map { $0.kind })")
        check("alertas: título de swap con el porcentaje", all.first?.title == "Swap al 95%")
        check("alertas: sin temperatura no rompe ni avisa", SystemStatsSpec.alerts(shot(), gate: &multi, now: t0.addingTimeInterval(1)).isEmpty)
        let again = SystemStatsSpec.alerts(shot(swap: 95), gate: &multi, now: t0.addingTimeInterval(10 * 60))
        check("alertas: dentro de 30 min no repite aunque siga crítico", again.isEmpty)
    }

    // MARK: Altura del panel

    private static func panelHeight() {
        _ = NSApplication.shared
        let (shot, history) = SystemStatsCLI.fixture()
        let ui = SystemPanelUI(testing: true)
        ui.update(snapshot: shot, history: history, animated: false)
        let height = ui.fittingHeight
        check("altura: panel completo cabe en pantalla de laptop (<= 760 pt)", height <= 760, "\(height) pt")
        let tight = SystemPanelUI(testing: true)
        tight.availableHeight = height - 20
        tight.update(snapshot: shot, history: history, animated: false)
        check("altura: sin espacio baja a 3 filas de proceso", tight.fittingHeight < height, "\(tight.fittingHeight) vs \(height)")
    }
}
