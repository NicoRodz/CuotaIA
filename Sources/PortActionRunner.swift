import Foundation

/// Las acciones largas del menú (lanzar, matar, forzar) fuera del hilo principal, con sus esperas.
final class PortActionRunner {
    /// Cola serial de las acciones: lo que debe ejecutarse en orden.
    let control = DispatchQueue(label: "cuotaia.ports.actions", qos: .userInitiated)
    /// Esperas largas (el puerto de un lanzamiento hasta 20 s, el cierre de uno que se mata): en paralelo y
    /// fuera de `control`, para que Forzar y las demás acciones respondan al tiro.
    let waits = DispatchQueue(label: "cuotaia.ports.waits", qos: .utility, attributes: .concurrent)

    private let spawn: (ProjectRecord, String) throws -> PortLauncher.Launched
    private let awaitStart: (PortLauncher.Launched, [UInt16]) -> PortLauncher.Outcome
    private let adopt: (UUID, ProcIdentity) -> Void
    private let notify: (String, String, String?) -> Void

    init(
        spawn: @escaping (ProjectRecord, String) throws -> PortLauncher.Launched = { try PortLauncher.spawn(record: $0, logsDirectory: $1) },
        awaitStart: @escaping (PortLauncher.Launched, [UInt16]) -> PortLauncher.Outcome = { PortLauncher.awaitStart($0, expectedPorts: $1) },
        adopt: @escaping (UUID, ProcIdentity) -> Void,
        notify: @escaping (String, String, String?) -> Void
    ) {
        self.spawn = spawn
        self.awaitStart = awaitStart
        self.adopt = adopt
        self.notify = notify
    }

    /// Spawn y adopción, y la espera del puerto; el aviso de fallo lleva la acción «Ver log».
    func launch(_ record: ProjectRecord, logsDirectory: String, completion: @escaping () -> Void) {
        control.async { [self] in
            do {
                let launched = try spawn(record, logsDirectory)
                adopt(record.id, launched.identity)
                waits.async { [self] in
                    watch(launched, record: record)
                    completion()
                }
            } catch {
                notify("No se pudo lanzar \(record.name)", "\(error)", nil)
                completion()
            }
        }
    }

    /// Espera el primer puerto esperado del grupo lanzado y avisa si no llegó.
    func watch(_ launched: PortLauncher.Launched, record: ProjectRecord) {
        let outcome = awaitStart(launched, record.expectedPorts)
        if outcome == .exited || outcome == .timeout {
            notify("\(record.name) no arrancó", PortLauncher.describe(outcome, record: record), launched.log)
        }
    }

    /// SIGKILL a los mismos miembros del plan, con la identidad reverificada, y espera 2 s a que cierre.
    func forceKill(plan: KillPlan, table: ProcessTable, completion: @escaping (SignalReport, Bool) -> Void) {
        control.async { [self] in
            let report = PortKill.signal(SIGKILL, plan: plan, table: table)
            waits.async {
                completion(report, PortKill.waitForClose(plan: plan, table: table, timeout: 2))
            }
        }
    }

    enum KillResult {
        case closed(KillPlan)
        case stillOpen(KillPlan)
        case refused(String)
        case failed(String)
    }

    /// Mata con el plan de Matar, espera a que cierre y lanza de nuevo desde el registro (sin forzar).
    func restart(
        key: String,
        row: PortRow,
        record: ProjectRecord,
        logsDirectory: String,
        table: ProcessTable = LiveProcessTable(),
        managed: @escaping () -> Set<ProcIdentity>,
        completion: @escaping (PortLauncher.RestartResult) -> Void
    ) {
        waits.async { [self] in
            let plan = PortKill.plan(row: row, table: table, managed: managed())
            guard plan.mode != .refused else {
                completion(.refused(plan.reason))
                return
            }
            let report = PortKill.signal(SIGTERM, plan: plan, table: table)
            guard report.failed.isEmpty else {
                completion(.failed(report.failed.joined(separator: "\n")))
                return
            }
            guard PortKill.waitForClose(plan: plan, table: table) else {
                completion(.stillOpen(plan))
                return
            }
            do {
                let launched = try spawn(record, logsDirectory)
                adopt(record.id, launched.identity)
                completion(.restarted(launched))
            } catch {
                completion(.failed("\(error)"))
            }
        }
    }

    /// SIGTERM al grupo del launcher y espera a que el puerto cierre.
    func kill(
        key: String,
        row: PortRow,
        table: ProcessTable = LiveProcessTable(),
        managed: @escaping () -> Set<ProcIdentity>,
        completion: @escaping (KillResult) -> Void
    ) {
        waits.async {
            let plan = PortKill.plan(row: row, table: table, managed: managed())
            guard plan.mode != .refused else {
                completion(.refused(plan.reason))
                return
            }
            let report = PortKill.signal(SIGTERM, plan: plan, table: table)
            guard report.failed.isEmpty else {
                completion(.failed(report.failed.joined(separator: "\n")))
                return
            }
            completion(PortKill.waitForClose(plan: plan, table: table) ? .closed(plan) : .stillOpen(plan))
        }
    }
}
