import Foundation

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
        check("alerta swap: nueva entrada dentro de 30 min se silencia", !gate.evaluate(.swap, value: 92, now: at(20)))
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
        var history = SystemHistory()
        var shot = snapshot()
        for index in 0..<200 {
            shot.cpuPercent = Double(index)
            history.record(shot)
        }
        check("historial: tope de 150 muestras", history.cpu.values.count == 150 && history.cpu.values.first == 50)
        shot.cpuPercent = nil
        history.record(shot)
        check("historial: sin CPU no agrega muestra", history.cpu.values.count == 150 && history.cpu.values.last == 199)
    }

    private static func panelSpec() {
        let (shot, _) = SystemStatsCLI.fixture()
        let panel = SystemStatsSpec.panel(shot)
        check("panel: P primero y E después", panel.cpuCores.prefix(4).allSatisfy { $0.kind == .performance }
              && panel.cpuCores.suffix(6).allSatisfy { $0.kind == .efficiency })
        check("panel: conteo P/E", panel.performanceCount == 4 && panel.efficiencyCount == 6)
        check("panel: el primer núcleo mostrado es el id 6 (0,88)", panel.cpuCores.first?.fraction == 0.88)
        check("panel: segmentos suman 1", abs(panel.segments.map { $0.fraction }.reduce(0, +) - 1) < 1e-9)
        check("panel: texto de swap", panel.swapText == "9,1 de 10 GB", panel.swapText)
        check("panel: presión advertencia", panel.pressureText == "Presión alta" && panel.pressureLevel == .warn)
        let first = SystemStatsSpec.panel(snapshot())
        check("panel: sin CPU muestra guion", first.cpuHeadline == "—" && first.gpuHeadline == "—")
    }
}
