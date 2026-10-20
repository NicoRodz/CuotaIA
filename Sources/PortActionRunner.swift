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

    // MARK: Un candado por proyecto

    private let gate = NSLock()
    private var pending: [String: [(@escaping () -> Void) -> Void]] = [:]
    private var latest: [String: ProcIdentity] = [:]
    /// Instancia reemplazada por una acción → la que la sustituyó.
    private var replaced: [ProcIdentity: ProcIdentity] = [:]

    /// Hay una acción en curso sobre este proyecto: la siguiente se encola y espera su turno.
    func isBusy(_ key: String) -> Bool {
        gate.lock()
        defer { gate.unlock() }
        return pending[key] != nil
    }

    private func enqueue(_ key: String, _ operation: @escaping (@escaping () -> Void) -> Void) {
        gate.lock()
        if pending[key] != nil {
            pending[key]?.append(operation)
            gate.unlock()
            return
        }
        pending[key] = []
        gate.unlock()
        run(key, operation)
    }

    private func run(_ key: String, _ operation: (@escaping () -> Void) -> Void) {
        operation { [self] in
            gate.lock()
            guard let next = pending[key]?.first else {
                pending[key] = nil
                gate.unlock()
                return
            }
            pending[key]?.removeFirst()
            gate.unlock()
            run(key, next)
        }
    }

    /// La fila de un escaneo viejo se redirige a la instancia nueva solo si es justo la que una acción previa
    /// reemplazó (mismo pid y hora de inicio) o si su dueño ya murió. Cualquier otra fila, por ejemplo otra
    /// instancia del mismo proyecto en otro puerto, se queda como está.
    private func target(_ row: PortRow, key: String, table: ProcessTable) -> PortRow {
        gate.lock()
        let successor = row.identities.compactMap { replaced[$0] }.first
        let newest = latest[key]
        gate.unlock()
        func alive(_ identity: ProcIdentity) -> PortProcess? {
            table.process(pid: identity.pid).flatMap { $0.identity == identity ? $0 : nil }
        }
        let ownersGone = row.identities.allSatisfy { alive($0) == nil }
        guard let identity = successor ?? (ownersGone ? newest : nil), let process = alive(identity) else {
            return row
        }
        return PortRow.synthetic(process: process, ports: row.ports, addresses: row.addresses)
    }

    /// Mata con el plan de Matar, espera a que cierre y lanza de nuevo desde el registro (sin forzar).
    /// Las señales y el spawn van por `control`, las esperas por `waits`; un proyecto, una acción a la vez.
    func restart(
        key: String,
        row: PortRow,
        record: ProjectRecord,
        logsDirectory: String,
        table: ProcessTable = LiveProcessTable(),
        managed: @escaping () -> Set<ProcIdentity>,
        completion: @escaping (PortLauncher.RestartResult) -> Void
    ) {
        enqueue(key) { [self] done in
            control.async { [self] in
                let chosen = target(row, key: key, table: table)
                let plan = PortKill.plan(row: chosen, table: table, managed: managed())
                if plan.mode == .refused, !plan.gone {
                    completion(.refused(plan.reason))
                    done()
                    return
                }
                if plan.mode != .refused {
                    let report = PortKill.signal(SIGTERM, plan: plan, table: table)
                    guard report.failed.isEmpty else {
                        completion(.failed(report.failed.joined(separator: "\n")))
                        done()
                        return
                    }
                }
                waits.async { [self] in
                    let closed = plan.mode == .refused || PortKill.waitForClose(plan: plan, table: table)
                    guard closed else {
                        completion(.stillOpen(plan))
                        done()
                        return
                    }
                    control.async { [self] in
                        do {
                            let launched = try spawn(record, logsDirectory)
                            adopt(record.id, launched.identity)
                            gate.lock()
                            latest[key] = launched.identity
                            for identity in chosen.identities {
                                replaced[identity] = launched.identity
                            }
                            gate.unlock()
                            completion(.restarted(launched))
                        } catch {
                            completion(.failed("\(error)"))
                        }
                        done()
                    }
                }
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
        enqueue(key) { [self] done in
            control.async { [self] in
                let plan = PortKill.plan(row: target(row, key: key, table: table), table: table, managed: managed())
                guard plan.mode != .refused else {
                    completion(.refused(plan.reason))
                    done()
                    return
                }
                let report = PortKill.signal(SIGTERM, plan: plan, table: table)
                guard report.failed.isEmpty else {
                    completion(.failed(report.failed.joined(separator: "\n")))
                    done()
                    return
                }
                waits.async {
                    completion(PortKill.waitForClose(plan: plan, table: table) ? .closed(plan) : .stillOpen(plan))
                    done()
                }
            }
        }
    }
}
