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

    static func swapLevel(_ snapshot: SystemSnapshot) -> StatLevel {
        level(percent: snapshot.swap.percent, warn: SystemThresholds.swapWarn, crit: SystemThresholds.swapCrit)
    }

    static func pressureLevel(_ snapshot: SystemSnapshot) -> StatLevel {
        if snapshot.pressureLevel >= SystemThresholds.pressureCrit { return .crit }
        if snapshot.pressureLevel >= SystemThresholds.pressureWarn { return .warn }
        return .ok
    }

    /// Peor nivel entre RAM, swap y presión: es el que pinta el texto de la barra.
    static func worstLevel(_ snapshot: SystemSnapshot) -> StatLevel {
        max(ramLevel(snapshot), swapLevel(snapshot), pressureLevel(snapshot))
    }

    /// `RAM 78% · SW 86%`
    static func barText(_ snapshot: SystemSnapshot) -> String {
        "RAM \(Int(snapshot.memory.usedPercent.rounded()))% · SW \(Int(snapshot.swap.percent.rounded()))%"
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
    }

    struct CoreSpec: Equatable {
        var fraction: Double
        var kind: CoreKind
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
            swapText: "\(gigabytes(snapshot.swap.used)) de \(gigabytes(snapshot.swap.total, trimWhole: true)) GB",
            swapFraction: min(1, snapshot.swap.percent / 100),
            swapLevel: swapLevel(snapshot),
            cpuHeadline: snapshot.cpuPercent.map(percentText) ?? "—",
            cpuCores: performance + efficiency,
            performanceCount: performance.count,
            efficiencyCount: efficiency.count,
            gpuHeadline: snapshot.gpu.map { percentText($0.devicePercent) } ?? "—",
            gpuMemory: snapshot.gpu?.memoryInUse.map { "\(gigabytes($0)) GB" } ?? "—"
        )
    }
}

/// Tipos de alerta con histéresis. Solo la lógica: el envío lo hace el controlador (fase 4).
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
        // Entrar en crítico gasta el armado aunque el intervalo mínimo silencie este aviso.
        state.armed = false
        if let last = state.lastSent, now.timeIntervalSince(last) < SystemThresholds.alertInterval {
            return false
        }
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
