import Foundation

/// Un `ProcessTable` sobre un fixture: registra las señales en vez de enviarlas.
final class FakeProcessTable: ProcessTable {
    var processes: [Int32: PortProcess]
    var startOverrides: [Int32: UInt64] = [:]
    var dead: Set<Int32> = []
    var signals: [String] = []
    var portOpenPolls = Int.max
    private(set) var polls = 0

    init(snapshot: PortSnapshot) {
        processes = Dictionary(snapshot.processes.map { ($0.identity.pid, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func current(_ pid: Int32) -> PortProcess? {
        guard dead.contains(pid) == false, var process = processes[pid] else {
            return nil
        }
        if let start = startOverrides[pid] {
            process.identity = ProcIdentity(pid: pid, startMicros: start)
        }
        return process
    }

    func identity(pid: Int32) -> ProcIdentity? { current(pid)?.identity }
    func process(pid: Int32) -> PortProcess? { current(pid) }
    func groupMembers(pgid: Int32) -> [PortProcess] {
        processes.keys.compactMap { current($0) }.filter { $0.pgid == pgid }
    }
    func descendants(of pid: Int32) -> [PortProcess] {
        var result: [PortProcess] = []
        var queue = [pid]
        while let parent = queue.first {
            queue.removeFirst()
            for child in processes.keys.sorted().compactMap({ current($0) }) where child.ppid == parent {
                result.append(child)
                queue.append(child.identity.pid)
            }
        }
        return result
    }
    func send(_ signal: Int32, to pid: Int32) -> Int32 {
        signals.append("\(PortKill.signalName(signal)) pid \(pid)")
        return 0
    }
    func sendGroup(_ signal: Int32, to pgid: Int32) -> Int32 {
        signals.append("\(PortKill.signalName(signal)) pgrp \(pgid)")
        return 0
    }
    func isPortOpen(_ port: UInt16, hosts: [String]) -> Bool {
        polls += 1
        return polls <= portOpenPolls
    }
}

private struct KillFixture: Codable {
    struct Expect: Codable {
        var mode: String
        var sent: [String]
        var skipped: Int
    }
    var fixture: String
    var port: UInt16
    var overrides: [String: UInt64]
    var expect: Expect
}

extension PortSelfTest {
    static func killing(directory: String) {
        let base = URL(fileURLWithPath: directory)
        let killDirectory = directory + "/kill"
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: killDirectory)) ?? [])
            .filter { $0.hasSuffix(".json") }.sorted()
        check("fixtures de kill en \(killDirectory)", names.count >= 5)
        for name in names {
            let label = String(name.dropLast(".json".count))
            do {
                let spec = try JSONDecoder().decode(
                    KillFixture.self, from: Data(contentsOf: URL(fileURLWithPath: killDirectory + "/" + name))
                )
                let fixture = try PortFixture.load(base.appendingPathComponent(spec.fixture))
                let rows = PortModel.rows(snapshot: fixture.snapshot, containers: fixture.containers, env: PortEnvironment(fixture: fixture))
                guard let row = rows.first(where: { $0.ports.contains(spec.port) }) else {
                    check("kill \(label)", false, "sin fila en :\(spec.port)")
                    continue
                }
                let table = FakeProcessTable(snapshot: fixture.snapshot)
                for (pid, start) in spec.overrides {
                    table.startOverrides[Int32(pid)!] = start
                }
                let plan = PortKill.plan(row: row, table: table, selfPid: 99_999, selfPgid: 99_999, myUID: 501)
                let report = PortKill.signal(SIGTERM, plan: plan, table: table)
                let ok = plan.mode.rawValue == spec.expect.mode && report.sent == spec.expect.sent
                    && report.skipped.count == spec.expect.skipped
                check("kill \(label)", ok, "\nmodo \(plan.mode.rawValue) (\(plan.reason))\nenviado \(report.sent)\nomitido \(report.skipped)\nseñales \(table.signals)")
            } catch {
                check("kill \(label)", false, "\(error)")
            }
        }
        killNeverHitsAncestors(base)
        killReuseBetweenPlanAndSignal(base)
        killWaitAndForce(base)
        killPolicy(base)
        killMenu(base)
        brewCommands()
    }

    private static func npmWorker(_ base: URL) -> (PortFixture, PortRow)? {
        guard let fixture = try? PortFixture.load(base.appendingPathComponent("npm-worker.json")),
              let row = PortModel.rows(snapshot: fixture.snapshot, containers: [], env: PortEnvironment(fixture: fixture)).first else {
            check("fixture npm-worker para kill", false)
            return nil
        }
        return (fixture, row)
    }

    /// Regresión: un listener lanzado por la herramienta de un agente no arrastra al grupo del agente.
    private static func killNeverHitsAncestors(_ base: URL) {
        guard let fixture = try? PortFixture.load(base.appendingPathComponent("agent-tool-shell.json")) else {
            check("fixture agent-tool-shell", false)
            return
        }
        let rows = PortModel.rows(snapshot: fixture.snapshot, containers: [], env: PortEnvironment(fixture: fixture))
        guard var row = rows.first else { return }
        check("kill: el launcher de un listener bajo `zsh -c` de un agente es el listener", row.launcher?.identity.pid == 320,
              "launcher \(String(describing: row.launcher?.identity.pid))")
        // Aunque algo declare al agente como launcher, sus ancestros y su grupo quedan protegidos.
        row.launcher = fixture.snapshot.processes.first { $0.identity.pid == 300 }
        let table = FakeProcessTable(snapshot: fixture.snapshot)
        let plan = PortKill.plan(row: row, table: table, selfPid: 330, selfPgid: 300, myUID: 501)
        let report = PortKill.signal(SIGTERM, plan: plan, table: table)
        check("kill: nunca se manda señal al grupo ni a los ancestros de quien mata", plan.mode == .subtree
              && table.signals == ["SIGTERM pid 320"] && !plan.members.contains { [300, 90, 80, 330].contains($0.identity.pid) },
              "\(plan.mode) \(plan.reason) \(table.signals) \(report.sent)")
        row.launcher = fixture.snapshot.processes.first { $0.identity.pid == 300 }
        let other = PortKill.plan(row: row, table: table, selfPid: 99_999, selfPgid: 99_999, myUID: 501)
        check("kill: un launcher cuyo grupo incluye a otros procesos de la herramienta se cae al subárbol", other.mode == .group || other.mode == .subtree)
    }

    /// El pid se reusa después de armar el plan: la reverificación justo antes de enviar lo frena.
    private static func killReuseBetweenPlanAndSignal(_ base: URL) {
        guard let (fixture, row) = npmWorker(base) else { return }
        let table = FakeProcessTable(snapshot: fixture.snapshot)
        let plan = PortKill.plan(row: row, table: table, selfPid: 99_999, selfPgid: 99_999, myUID: 501)
        table.startOverrides[202] = 1_799_999_000_000_000
        table.dead.insert(203)
        let report = PortKill.signal(SIGTERM, plan: plan, table: table)
        check("kill: pid reusado tras el plan no recibe señal, el líder del grupo sí", !table.signals.contains("SIGTERM pid 202")
              && table.signals.contains("SIGTERM pgrp 200") && report.skipped.count == 2, "\(table.signals) \(report.skipped)")
        table.startOverrides[200] = 1_799_999_000_000_000
        table.signals = []
        let again = PortKill.signal(SIGTERM, plan: plan, table: table)
        check("kill: líder reusado: ni killpg ni señal al pid", table.signals.isEmpty && again.skipped.count >= 2, "\(table.signals) \(again.skipped)")
    }

    private static func killWaitAndForce(_ base: URL) {
        guard let (fixture, row) = npmWorker(base) else { return }
        let table = FakeProcessTable(snapshot: fixture.snapshot)
        let plan = PortKill.plan(row: row, table: table, selfPid: 99_999, selfPgid: 99_999, myUID: 501)
        var slept: TimeInterval = 0
        table.portOpenPolls = 3
        let closed = PortKill.waitForClose(plan: plan, table: table, timeout: 5, interval: 0.2, sleep: { slept += $0 })
        check("kill: el puerto que se cierra a tiempo no pide Forzar", closed && table.polls == 4, "polls \(table.polls)")
        let stuck = FakeProcessTable(snapshot: fixture.snapshot)
        slept = 0
        let stillOpen = PortKill.waitForClose(plan: plan, table: stuck, timeout: 5, interval: 0.2, sleep: { slept += $0 })
        check("kill: puerto abierto a los 5 s devuelve false (ofrece Forzar)", !stillOpen && abs(slept - 5.0) < 0.01, "\(slept)")
        stuck.startOverrides[203] = 1_799_999_000_000_000
        let force = PortKill.signal(SIGKILL, plan: plan, table: stuck)
        check("kill: Forzar manda SIGKILL con la identidad reverificada", stuck.signals == ["SIGKILL pgrp 200", "SIGKILL pid 202"]
              && force.skipped.count == 1, "\(stuck.signals) \(force.skipped)")
    }

    private static func killPolicy(_ base: URL) {
        guard let kinds = try? PortFixture.load(base.appendingPathComponent("orphan-and-kinds.json")) else {
            check("fixture orphan-and-kinds para la política", false)
            return
        }
        let rows = PortModel.rows(snapshot: kinds.snapshot, containers: [], env: PortEnvironment(fixture: kinds))
        func reasons(_ pick: (PortRow) -> Bool, uid: UInt32 = 501, keepAlive: Set<String> = []) -> [String] {
            guard let row = rows.first(where: pick) else { return ["sin fila"] }
            return PortKillPolicy.confirmation(for: row, myUID: uid, keepAlivePaths: keepAlive)
        }
        check("política: Dev propio y local no pide confirmación", reasons { $0.ports == [3000] }.filter { !$0.contains("LAN") }.isEmpty
              && reasons { $0.ports == [8765] } == [], "\(reasons { $0.ports == [8765] })")
        check("política: servicio pide confirmación", reasons { $0.brewFormula != nil } == ["es un servicio"])
        check("política: app pide confirmación", reasons { $0.category == .app } == ["es una app"])
        check("política: UID ajeno pide confirmación", reasons({ $0.ports == [8765] }, uid: 502) == ["es de otro usuario (uid 501)"])
        check("política: LAN pide confirmación", reasons { $0.ports == [3000] } == ["está expuesto en la LAN"])
        check("política: launchd con KeepAlive pide confirmación",
              reasons({ $0.ports == [8765] }, keepAlive: ["/opt/homebrew/Cellar/python@3.14/3.14.7/Frameworks/Python.framework/Versions/3.14/Resources/Python.app/Contents/MacOS/Python"]) == ["launchd lo relanza (KeepAlive)"],
              "\(reasons({ $0.ports == [8765] }, keepAlive: ["/opt/homebrew/Cellar/python@3.14/3.14.7/Frameworks/Python.framework/Versions/3.14/Resources/Python.app/Contents/MacOS/Python"]))")
        guard var system = rows.first(where: { $0.ports == [8765] }) else { return }
        system.category = .system
        system.process?.uid = 0
        let rootReasons = PortKillPolicy.confirmation(for: system, myUID: 501, keepAlivePaths: [])
        check("política: Sistema y root piden confirmación", rootReasons == ["es un proceso del sistema", "corre como root"], "\(rootReasons)")
    }

    /// El menú: Matar con o sin confirmación, Forzar solo en filas tercas, brew sin señales.
    private static func killMenu(_ base: URL) {
        guard let kinds = try? PortFixture.load(base.appendingPathComponent("orphan-and-kinds.json")) else { return }
        let env = PortEnvironment(fixture: kinds)
        let rows = PortModel.rows(snapshot: kinds.snapshot, containers: [], env: env)
        let plain = PortMenuBuilder.text(of: PortMenuBuilder.build(rows: rows, env: env, context: PortActionContext(myUID: 501)))
        check("menú: Dev local ofrece Matar sin confirmación", plain.contains("> Matar\n"), plain)
        check("menú: servicio de brew se detiene con brew, sin Matar", plain.contains("> Detener (brew services stop)  pide confirmación"), plain)
        check("menú: Forzar solo aparece en filas con SIGTERM sin efecto", !plain.contains("Forzar"))
        let stubborn = PortMenuBuilder.text(of: PortMenuBuilder.build(
            rows: rows, env: env, context: PortActionContext(stubborn: [rows.first { $0.ports == [8765] }!.id], myUID: 501)
        ))
        check("menú: fila terca ofrece Forzar (SIGKILL)", stubborn.contains("> Forzar (SIGKILL)  sigue abierto tras 5 s"), stubborn)
    }

    private static func brewCommands() {
        check("brew: stop con la fórmula", PortBrew.arguments("stop", formula: "postgresql@16") == ["services", "stop", "postgresql@16"])
        check("brew: ruta absoluta", PortBrew.executable(exists: { $0 == "/usr/local/bin/brew" }) == "/usr/local/bin/brew"
              && PortBrew.executable(exists: { _ in false }) == nil)
    }
}
