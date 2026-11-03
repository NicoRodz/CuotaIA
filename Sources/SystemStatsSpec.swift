import Foundation

/// Nivel de una métrica. El orden permite tomar el peor con `max`.
enum StatLevel: Int, Comparable {
    case ok = 0
    case warn = 1
    case crit = 2

    static func < (lhs: StatLevel, rhs: StatLevel) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Umbrales aprobados (3-nov-2026). Todos son "mayor que", no "mayor o igual".
enum SystemThresholds {
    static let swapWarn = 80.0
    static let swapCrit = 90.0
    static let swapRearm = 75.0
    /// Swap absoluto desde el que el nivel sube a warn aunque el porcentaje sea bajo (nunca a crit).
    static let swapWarnBytes: UInt64 = 10 * 1_073_741_824
    static let ramWarn = 85.0
    static let ramCrit = 95.0
    /// `kern.memorystatus_vm_pressure_level`: 2 = advertencia, 4 = crítica.
    static let pressureWarn = 2
    static let pressureCrit = 4
    static let tempWarn = 90.0
    static let tempCrit = 100.0
    static let tempRearm = 85.0
    /// Mínimo entre dos notificaciones del mismo tipo.
    static let alertInterval: TimeInterval = 30 * 60
}

/// Capa pura: de snapshot a texto, niveles y filas del panel. Sin AppKit.
enum SystemStatsSpec {
    static func level(percent: Double, warn: Double, crit: Double) -> StatLevel {
        if percent > crit { return .crit }
        if percent > warn { return .warn }
        return .ok
    }

    static func ramLevel(_ snapshot: SystemSnapshot) -> StatLevel {
        level(percent: snapshot.memory.usedPercent, warn: SystemThresholds.ramWarn, crit: SystemThresholds.ramCrit)
    }

    /// Manda el porcentaje (80/90). Un swap absoluto de 10 GB o más escala a warn, nunca a crit:
    /// la alerta y el crítico siguen siendo solo por porcentaje.
    static func swapLevel(_ snapshot: SystemSnapshot) -> StatLevel {
        let byPercent = level(percent: snapshot.swap.percent, warn: SystemThresholds.swapWarn, crit: SystemThresholds.swapCrit)
        let byBytes: StatLevel = snapshot.swap.used >= SystemThresholds.swapWarnBytes ? .warn : .ok
        return max(byPercent, byBytes)
    }

    static func pressureLevel(_ snapshot: SystemSnapshot) -> StatLevel {
        if snapshot.pressureLevel >= SystemThresholds.pressureCrit { return .crit }
        if snapshot.pressureLevel >= SystemThresholds.pressureWarn { return .warn }
        return .ok
    }

    /// Solo el SoC tiene umbrales: la batería nunca llega a 90 °C y avisar por ella no tendría sentido.
    static func temperatureLevel(_ snapshot: SystemSnapshot) -> StatLevel {
        guard let reading = snapshot.temperature, reading.source == .soc else { return .ok }
        return level(percent: reading.celsius, warn: SystemThresholds.tempWarn, crit: SystemThresholds.tempCrit)
    }

    /// Peor nivel entre RAM, swap y presión.
    static func worstLevel(_ snapshot: SystemSnapshot) -> StatLevel {
        max(ramLevel(snapshot), swapLevel(snapshot), pressureLevel(snapshot))
    }

    /// Un tramo del texto de la barra, con el nivel que decide su color.
    struct BarSegment: Equatable {
        enum Kind: String { case ram, swap, temperature }
        var kind: Kind
        var text: String
        var level: StatLevel
    }

    /// `RAM 78%`, `SW 86%` y, solo si el SoC está en warn o peor, `92°`. La presión de memoria
    /// tiñe el segmento de RAM (es la señal real de la memoria); el swap y la temperatura, el suyo.
    static func barSegments(_ snapshot: SystemSnapshot) -> [BarSegment] {
        var result = [
            BarSegment(kind: .ram, text: "RAM \(Int(snapshot.memory.usedPercent.rounded()))%",
                       level: max(ramLevel(snapshot), pressureLevel(snapshot))),
            BarSegment(kind: .swap, text: "SW \(Int(snapshot.swap.percent.rounded()))%", level: swapLevel(snapshot))
        ]
        let temperature = temperatureLevel(snapshot)
        if temperature >= .warn, let reading = snapshot.temperature {
            result.append(BarSegment(kind: .temperature, text: "\(Int(reading.celsius.rounded()))°", level: temperature))
        }
        return result
    }

    /// `RAM 78% · SW 86%` (+ ` · 92°` con el SoC caliente)
    static func barText(_ snapshot: SystemSnapshot) -> String {
        barSegments(snapshot).map { $0.text }.joined(separator: " · ")
    }

    /// Tooltip de la barra: siempre absoluto y relativo.
    static func barTooltip(_ snapshot: SystemSnapshot) -> String {
        var lines = [
            "RAM: \(gigabytes(snapshot.memory.used)) de \(gigabytes(snapshot.memory.total, trimWhole: true)) GB · \(percentText(snapshot.memory.usedPercent))",
            "Swap: \(swapText(snapshot.swap))"
        ]
        if let reading = snapshot.temperature {
            lines.append("\(reading.source == .soc ? "SoC" : "Batería"): \(temperatureText(reading.celsius))")
        }
        return lines.joined(separator: "\n")
    }

    /// `9,1 de 10 GB · 91%`
    static func swapText(_ swap: SwapUsage) -> String {
        "\(gigabytes(swap.used)) de \(gigabytes(swap.total, trimWhole: true)) GB · \(percentText(swap.percent))"
    }

    // MARK: Formato

    /// GB binarios (2^30), con coma decimal. `trimWhole` quita el ",0" de las cifras redondas ("24").
    static func gigabytes(_ bytes: UInt64, trimWhole: Bool = false) -> String {
        let value = Double(bytes) / 1_073_741_824
        if trimWhole, abs(value - value.rounded()) < 0.05 { return String(Int(value.rounded())) }
        return String(format: "%.1f", value).replacingOccurrences(of: ".", with: ",")
    }

    static func percentText(_ value: Double) -> String { "\(Int(value.rounded()))%" }

    // MARK: Filas del panel

    struct Segment: Equatable {
        enum Kind: String { case app, wired, compressed, free }
        var kind: Kind
        var fraction: Double
        var title: String
        var value: String
    }

    struct Panel: Equatable {
        var memoryHeadline: String
        var memoryTotal: String
        var memoryPercent: String
        var segments: [Segment]
        var pressureText: String
        var pressureLevel: StatLevel
        var ramLevel: StatLevel
        var swapText: String
        var swapFraction: Double
        var swapLevel: StatLevel
        var cpuHeadline: String
        var cpuCores: [CoreSpec]
        var performanceCount: Int
        var efficiencyCount: Int
        var gpuHeadline: String
        var gpuMemory: String
        var temperatureHeadline: String
        var temperatureCaption: String
        var temperatureFraction: Double
        var temperatureLevel: StatLevel
    }

    /// Orden de la lista de procesos.
    enum ProcessSort: String { case memory, cpu }

    struct ProcessRow: Equatable {
        var name: String
        var value: String
        /// Relativo al primero de la lista (el primero es 1).
        var fraction: Double
    }

    /// Escala de la barra de temperatura: 0…110 °C, para que 90 y 100 caigan hacia el final.
    static let temperatureScale = 110.0

    static func temperatureText(_ celsius: Double) -> String { "\(Int(celsius.rounded())) °C" }

    static func megabytes(_ bytes: UInt64) -> String {
        bytes >= 1_073_741_824 ? "\(gigabytes(bytes)) GB" : "\(bytes / 1_048_576) MB"
    }

    static func cpuText(_ percent: Double) -> String {
        percent >= 10 ? "\(Int(percent.rounded()))%" : String(format: "%.1f%%", percent).replacingOccurrences(of: ".", with: ",")
    }

    /// Top N por memoria (huella física) o por CPU (solo procesos con delta). Empates por pid.
    static func topProcesses(_ list: [ProcessUsage], sort: ProcessSort, limit: Int = 5) -> [ProcessRow] {
        let ranked: [(ProcessUsage, Double)]
        switch sort {
        case .memory: ranked = list.map { ($0, Double($0.footprint)) }
        case .cpu: ranked = list.compactMap { process in process.cpuPercent.map { (process, $0) } }
        }
        let top = ranked.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.pid < $1.0.pid }.prefix(limit)
        let peak = top.first?.1 ?? 0
        return top.map {
            ProcessRow(
                name: $0.0.name,
                value: sort == .memory ? megabytes($0.0.footprint) : cpuText($0.1),
                fraction: peak > 0 ? $0.1 / peak : 0
            )
        }
    }

    struct CoreSpec: Equatable {
        var fraction: Double
        var kind: CoreKind
    }

    static func temperatureCaption(_ reading: TemperatureReading?) -> String {
        guard let reading = reading else { return "Sin lectura" }
        switch reading.source {
        case .soc: return "SoC · máx. de \(reading.sensorCount) sensores"
        case .battery: return "Batería"
        }
    }

    static func panel(_ snapshot: SystemSnapshot) -> Panel {
        let memory = snapshot.memory
        let total = Double(max(memory.total, 1))
        func segment(_ kind: Segment.Kind, _ title: String, _ bytes: UInt64) -> Segment {
            Segment(kind: kind, fraction: Double(bytes) / total, title: title, value: gigabytes(bytes))
        }
        let pressure: String
        switch pressureLevel(snapshot) {
        case .ok: pressure = "Presión normal"
        case .warn: pressure = "Presión alta"
        case .crit: pressure = "Presión crítica"
        }
        // Se muestran P primero (los que importan en carga), E después; dentro de cada grupo, orden de id.
        let paired = zip(snapshot.cores, snapshot.coreKinds).map { CoreSpec(fraction: $0, kind: $1) }
        let performance = paired.filter { $0.kind == .performance }
        let efficiency = paired.filter { $0.kind == .efficiency }
        return Panel(
            memoryHeadline: "\(gigabytes(memory.used)) GB",
            memoryTotal: "de \(gigabytes(memory.total, trimWhole: true)) GB",
            memoryPercent: percentText(memory.usedPercent),
            segments: [
                segment(.app, "App", memory.app),
                segment(.wired, "Wired", memory.wired),
                segment(.compressed, "Comprimida", memory.compressed),
                segment(.free, "Libre", memory.free)
            ],
            pressureText: pressure,
            pressureLevel: pressureLevel(snapshot),
            ramLevel: ramLevel(snapshot),
            swapText: swapText(snapshot.swap),
            swapFraction: min(1, snapshot.swap.percent / 100),
            swapLevel: swapLevel(snapshot),
            cpuHeadline: snapshot.cpuPercent.map(percentText) ?? "—",
            cpuCores: performance + efficiency,
            performanceCount: performance.count,
            efficiencyCount: efficiency.count,
            gpuHeadline: snapshot.gpu.map { percentText($0.devicePercent) } ?? "—",
            gpuMemory: snapshot.gpu?.memoryInUse.map { "\(gigabytes($0)) GB" } ?? "—",
            temperatureHeadline: snapshot.temperature.map { temperatureText($0.celsius) } ?? "—",
            temperatureCaption: temperatureCaption(snapshot.temperature),
            temperatureFraction: min(1, max(0, (snapshot.temperature?.celsius ?? 0) / temperatureScale)),
            temperatureLevel: temperatureLevel(snapshot)
        )
    }
}

/// Tipos de alerta con histéresis. La lógica es pura; el envío lo hace el controlador.
enum SystemAlertKind: String, CaseIterable {
    case swap
    case pressure
    case temperature
}

/// Dispara al entrar en crítico, se rearma bajo un umbral más bajo y respeta el intervalo mínimo.
struct SystemAlertGate {
    private struct State {
        var armed = true
        var lastSent: Date?
    }

    private var states: [SystemAlertKind: State] = [:]

    /// `value` es el porcentaje (swap), el nivel (presión) o los °C (temperatura).
    /// Devuelve true si corresponde notificar ahora.
    mutating func evaluate(_ kind: SystemAlertKind, value: Double, now: Date) -> Bool {
        let (enter, rearm) = SystemAlertGate.limits(kind)
        var state = states[kind] ?? State()
        defer { states[kind] = state }
        if value < rearm {
            state.armed = true
            return false
        }
        guard value > enter, state.armed else { return false }
        // El armado se gasta solo al notificar: una entrada silenciada por el intervalo mínimo
        // queda pendiente y avisa en el primer tick pasados los 30 min si sigue en crítico.
        if let last = state.lastSent, now.timeIntervalSince(last) < SystemThresholds.alertInterval {
            return false
        }
        state.armed = false
        state.lastSent = now
        return true
    }

    /// (entra por encima de, se rearma por debajo de)
    static func limits(_ kind: SystemAlertKind) -> (Double, Double) {
        switch kind {
        case .swap: return (SystemThresholds.swapCrit, SystemThresholds.swapRearm)
        // Niveles discretos 1/2/4: entra en 4 (> 3) y se rearma al bajar de 4.
        case .pressure: return (Double(SystemThresholds.pressureCrit) - 1, Double(SystemThresholds.pressureCrit))
        case .temperature: return (SystemThresholds.tempCrit, SystemThresholds.tempRearm)
        }
    }
}

/// Aviso listo para el Notifier.
struct SystemAlert: Equatable {
    var kind: SystemAlertKind
    var title: String
    var body: String
}

extension SystemStatsSpec {
    /// Evalúa swap, presión y temperatura de SoC contra sus compuertas y devuelve los avisos a enviar.
    /// Sin lectura de SoC (o solo batería) no se evalúa la temperatura y su compuerta no cambia.
    static func alerts(_ snapshot: SystemSnapshot, gate: inout SystemAlertGate, now: Date) -> [SystemAlert] {
        var result: [SystemAlert] = []
        if gate.evaluate(.swap, value: snapshot.swap.percent, now: now) {
            result.append(SystemAlert(
                kind: .swap,
                title: "Swap al \(Int(snapshot.swap.percent.rounded()))%",
                body: "Superó el \(Int(SystemThresholds.swapCrit))%. Cierra apps con mucha memoria para evitar lentitud."
            ))
        }
        if gate.evaluate(.pressure, value: Double(snapshot.pressureLevel), now: now) {
            result.append(SystemAlert(
                kind: .pressure,
                title: "Presión de memoria crítica",
                body: "macOS se quedó sin margen y está comprimiendo y paginando. Cierra apps pesadas."
            ))
        }
        if let reading = snapshot.temperature, reading.source == .soc,
           gate.evaluate(.temperature, value: reading.celsius, now: now) {
            result.append(SystemAlert(
                kind: .temperature,
                title: "Mac a \(Int(reading.celsius.rounded())) °C",
                body: "El SoC superó los \(Int(SystemThresholds.tempCrit)) °C. Baja la carga o ventila el equipo."
            ))
        }
        return result
    }
}
