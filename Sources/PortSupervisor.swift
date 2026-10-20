import Foundation

enum SupervisorStatus: Equatable {
    case fallen
    case retrying(attempt: Int, seconds: Int)
    case failed
}

/// Vigila los proyectos fijados. Por defecto, un fijado que cae solo avisa y queda «caído» con Lanzar.
/// El auto-relanzado es opt-in por proyecto y solo para procesos que lanzó la app, con backoff
/// 1, 2, 4, 8 y 16 s (tope de 30 s) y 5 intentos; estable tras 30 s de uptime; luego «Fallido».
/// Un cierre manual lo cancela.
final class PortSupervisor {
    static let delays: [TimeInterval] = [1, 2, 4, 8, 16]
    static let delayCap: TimeInterval = 30
    static let maxAttempts = 5
    static let stableAfter: TimeInterval = 30
    static let startWindow: TimeInterval = 20

    struct State {
        var wasUp = false
        var upSince: Date?
        var attempts = 0
        var nextAttemptAt: Date?
        var awaitingSince: Date?
        var cancelled = false
        /// Cuándo se cerró a mano: los escaneos anteriores no prueban que siga vivo.
        var stoppedAt: Date?
        var fallen = false
        var failed = false
    }

    private(set) var states: [UUID: State] = [:]
    private let registry: PortRegistry
    private let now: () -> Date
    private let isAlive: (ProcIdentity) -> Bool
    private let launch: (ProjectRecord) -> Bool
    private let notify: (String, String, String?) -> Void
    private let log: (String) -> Void

    init(
        registry: PortRegistry,
        now: @escaping () -> Date = Date.init,
        isAlive: @escaping (ProcIdentity) -> Bool,
        launch: @escaping (ProjectRecord) -> Bool,
        notify: @escaping (String, String, String?) -> Void,
        log: @escaping (String) -> Void = { _ in }
    ) {
        self.registry = registry
        self.now = now
        self.isAlive = isAlive
        self.launch = launch
        self.notify = notify
        self.log = log
    }

    static func delay(forAttempt index: Int) -> TimeInterval {
        min(delayCap, delays[min(max(index, 0), delays.count - 1)])
    }

    /// Un cierre manual cancela el auto-relanzado: suelta la adopción y no avisa de la caída.
    func manualStop(_ id: UUID, releaseManaged: Bool = true) {
        var state = states[id] ?? State()
        state.cancelled = true
        state.stoppedAt = now()
        state.nextAttemptAt = nil
        state.awaitingSince = nil
        states[id] = state
        if releaseManaged {
            registry.clearManaged(id: id)
        }
    }

    /// Un Lanzar manual empieza de cero: borra intentos, «fallido» y la cancelación.
    func reset(_ id: UUID) {
        states[id] = State()
    }

    func statuses() -> [UUID: SupervisorStatus] {
        var result: [UUID: SupervisorStatus] = [:]
        let current = now()
        for (id, state) in states {
            if state.failed {
                result[id] = .failed
            } else if let at = state.nextAttemptAt {
                result[id] = .retrying(attempt: state.attempts + 1, seconds: max(0, Int(at.timeIntervalSince(current).rounded(.up))))
            } else if state.fallen {
                result[id] = .fallen
            }
        }
        return result
    }

    func tick(rows: [PortRow], scannedAt: Date? = nil) {
        let current = now()
        let scanTime = scannedAt ?? current
        for record in registry.records where record.pinned {
            var state = states[record.id] ?? State()
            let rowUp = rows.contains { $0.category == .dev && $0.record(in: [record]) != nil }
            let managedAlive = record.managed.map(isAlive) ?? false
            if state.cancelled {
                // Cierre manual: nada avisa ni relanza hasta que un escaneo posterior al cierre confirme
                // que ya no está; una fila de un escaneo anterior (o un apagado lento) no cuenta como vivo.
                let fresh = state.stoppedAt.map { scanTime > $0 } ?? true
                if fresh, !rowUp, !managedAlive {
                    state = State()
                    state.fallen = true
                }
                states[record.id] = state
                continue
            }
            let up = rowUp || managedAlive
            if up {
                if state.upSince == nil {
                    state.upSince = current
                }
                state.wasUp = true
                state.awaitingSince = nil
                state.nextAttemptAt = nil
                state.fallen = false
                state.failed = false
                if current.timeIntervalSince(state.upSince ?? current) >= PortSupervisor.stableAfter {
                    state.attempts = 0
                }
            } else if state.wasUp {
                fall(record, &state, at: current)
            } else if let since = state.awaitingSince {
                let dead = record.managed.map { !isAlive($0) } ?? true
                if dead || current.timeIntervalSince(since) >= PortSupervisor.startWindow {
                    state.awaitingSince = nil
                    fall(record, &state, at: current)
                }
            } else if let at = state.nextAttemptAt, current >= at {
                relaunch(record, &state, at: current)
            }
            states[record.id] = state
        }
    }

    private func fall(_ record: ProjectRecord, _ state: inout State, at current: Date) {
        state.wasUp = false
        state.upSince = nil
        state.fallen = true
        guard record.autoRestart == true, record.managed != nil else {
            let ports = record.expectedPorts.map { ":\($0)" }.joined(separator: " ")
            notify("\(record.name) se cayó", "Esperaba \(ports). Lánzalo desde el menú Puertos.", logPath(record))
            log("caído \(record.name)")
            return
        }
        if state.attempts >= PortSupervisor.maxAttempts {
            state.failed = true
            state.nextAttemptAt = nil
            notify(
                "\(record.name) quedó fallido",
                "Se relanzó \(PortSupervisor.maxAttempts) veces y no se sostuvo \(Int(PortSupervisor.stableAfter)) s. Revisa el log y usa Lanzar.",
                logPath(record)
            )
            log("fallido \(record.name)")
            return
        }
        let wait = PortSupervisor.delay(forAttempt: state.attempts)
        state.nextAttemptAt = current.addingTimeInterval(wait)
        log("relanzar \(record.name): intento \(state.attempts + 1)/\(PortSupervisor.maxAttempts) en \(Int(wait)) s")
    }

    private func relaunch(_ record: ProjectRecord, _ state: inout State, at current: Date) {
        state.nextAttemptAt = nil
        state.attempts += 1
        log("relanzando \(record.name): intento \(state.attempts)/\(PortSupervisor.maxAttempts)")
        if launch(record) {
            state.awaitingSince = current
        } else {
            fall(record, &state, at: current)
        }
    }

    private func logPath(_ record: ProjectRecord) -> String? {
        record.lastLaunch == nil ? nil : PortLogs.path(for: record, directory: PortLogs.directory(home: PortEnvironment.live().home))
    }
}
