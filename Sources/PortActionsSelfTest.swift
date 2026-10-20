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
    var fixture: String?
    var inline: PortFixture?
    var port: UInt16
    var overrides: [String: UInt64]
    var managed: [Int32]?
    var expect: Expect
}

extension PortSelfTest {
    static func killing(directory: String) {
        let base = URL(fileURLWithPath: directory)
        let killDirectory = directory + "/kill"
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: killDirectory)) ?? [])
            .filter { $0.hasSuffix(".json") }.sorted()
        check("fixtures de kill en \(killDirectory)", names.count >= 14)
        for name in names {
            let label = String(name.dropLast(".json".count))
            do {
                let spec = try JSONDecoder().decode(
                    KillFixture.self, from: Data(contentsOf: URL(fileURLWithPath: killDirectory + "/" + name))
                )
                guard let fixture = try spec.inline ?? spec.fixture.map({ try PortFixture.load(base.appendingPathComponent($0)) }) else {
                    check("kill \(label)", false, "sin fixture")
                    continue
                }
                let rows = PortModel.rows(snapshot: fixture.snapshot, containers: fixture.containers, env: PortEnvironment(fixture: fixture))
                guard let row = rows.first(where: { $0.ports.contains(spec.port) }) else {
                    check("kill \(label)", false, "sin fila en :\(spec.port)")
                    continue
                }
                let table = FakeProcessTable(snapshot: fixture.snapshot)
                for (pid, start) in spec.overrides {
                    table.startOverrides[Int32(pid)!] = start
                }
                let managed = Set((spec.managed ?? []).compactMap { pid in fixture.snapshot.processes.first { $0.identity.pid == pid }?.identity })
                let plan = PortKill.plan(row: row, table: table, managed: managed, selfPid: 99_999, selfPgid: 99_999, myUID: 501)
                let report = PortKill.signal(SIGTERM, plan: plan, table: table)
                let ok = plan.mode.rawValue == spec.expect.mode && report.sent == spec.expect.sent
                    && report.skipped.count == spec.expect.skipped
                check("kill \(label)", ok, "\nmodo \(plan.mode.rawValue) (\(plan.reason))\nenviado \(report.sent)\nomitido \(report.skipped)\nseñales \(table.signals)")
            } catch {
                check("kill \(label)", false, "\(error)")
            }
        }
        launcherWhitelist(killDirectory)
        killNeverHitsAncestors(base)
        killReuseBetweenPlanAndSignal(base)
        killWaitAndForce(base)
        killPolicy(base)
        killMenu(base)
        brewCommands()
        launching(base)
        editing(base)
        wrapper(base)
        supervising(base)
        concurrentRegistry(base)
        redaction(base)
        responsiveness(base)
        logsAndZombies()
        serializedActions()
    }

    private static func npmWorker(_ base: URL) -> (PortFixture, PortRow)? {
        guard let fixture = try? PortFixture.load(base.appendingPathComponent("npm-worker.json")),
              let row = PortModel.rows(snapshot: fixture.snapshot, containers: [], env: PortEnvironment(fixture: fixture)).first else {
            check("fixture npm-worker para kill", false)
            return nil
        }
        return (fixture, row)
    }

    /// Se sube solo por envoltorios conocidos: un IDE, un agente o launchd detienen la subida.
    private static func launcherWhitelist(_ directory: String) {
        let cases: [(String, UInt16, Int32)] = [
            ("ide-vite-ide-leads-group", 47021, 800), ("ide-vite-npm-leads-group", 47022, 800),
            ("agent-aider-python-shebang", 47023, 320), ("agent-node-shebang", 47024, 320),
            ("agent-claude-listens", 47025, 300), ("app-launched-leads-group", 47026, 200),
            ("agent-bun-run", 47041, 320), ("bun-run-defined-script", 47041, 300)
        ]
        for (name, port, expected) in cases {
            guard let spec = try? JSONDecoder().decode(KillFixture.self, from: Data(contentsOf: URL(fileURLWithPath: directory + "/" + name + ".json"))),
                  let fixture = spec.inline,
                  let row = PortModel.rows(snapshot: fixture.snapshot, containers: [], env: PortEnvironment(fixture: fixture)).first(where: { $0.ports.contains(port) }) else {
                check("launcher \(name)", false, "sin fixture")
                continue
            }
            check("launcher \(name): sube solo por runners y su sh -c (\(expected))", row.launcher?.identity.pid == expected, "obtuvo \(String(describing: row.launcher?.identity.pid))")
        }
        let bench = PortProcess(
            identity: ProcIdentity(pid: 1, startMicros: 1), ppid: 1, pgid: 1, uid: 501, hasTTY: false, name: "python3",
            path: nil, argv: ["python3", "/Users/t/env/bin/bench", "start"], cwd: nil, env: [:]
        )
        var plain = bench
        plain.argv = ["python3", "/Users/t/.local/bin/aider"]
        var node = bench
        node.argv = ["node", "/opt/homebrew/lib/node_modules/npm/bin/npm-cli.js", "run", "dev"]
        var make = bench
        make.argv = ["make", "dev"]
        let pkg = "{\"scripts\":{\"dev\":\"vite\",\"start\":\"node s.js\"}}"
        let env = PortEnvironment(home: "/Users/t", now: 0, exists: { $0 == "/Users/t/p/package.json" },
                                  read: { $0 == "/Users/t/p/package.json" ? Data(pkg.utf8) : nil })
        func runner(_ argv: [String], cwd: String = "/Users/t/p") -> String? {
            var item = bench
            item.argv = argv
            item.cwd = cwd
            return PortModel.wrapperRunner(item, env: env)
        }
        node.cwd = "/Users/t/p"
        check("runners: bench, npm por node con script definido, make y un script cualquiera",
              PortModel.wrapperRunner(bench, env: env) == "bench" && PortModel.wrapperRunner(node, env: env) == "npm"
                && PortModel.wrapperRunner(make, env: env) == "make" && PortModel.wrapperRunner(plain, env: env) == nil)
        check("runners: bun, npm, pnpm y yarn solo con run <script> definido, x/exec o atajo de script",
              runner(["bun", "run", "dev"]) == "bun" && runner(["bun", "run", "agent.ts"]) == nil && runner(["bun", "agent.ts"]) == nil
                && runner(["bun", "dev"]) == "bun" && runner(["yarn", "dev"]) == "yarn" && runner(["pnpm", "start"]) == "pnpm"
                && runner(["npm", "run", "build"]) == nil && runner(["bun", "x", "vite"]) == "bun" && runner(["npm", "exec", "x"]) == "npm"
                && runner(["bunx", "vite"]) == "bunx" && runner(["yarn"]) == nil && runner(["bun", "run", "dev"], cwd: "/Users/t/otra") == nil
                && runner(["npx", "vite"], cwd: "/Users/t/otra") == nil, "")
        check("runners: overmind ya no es envoltorio", runner(["overmind", "start"]) == nil)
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
        let otherReport = PortKill.signal(SIGTERM, plan: other, table: table)
        check("kill: un agente declarado launcher, líder y con shell interactiva de padre, cae al subárbol (claude en terminals)",
              other.mode == .subtree && other.reason.contains("shell, terminal, editor o agente")
                && !otherReport.sent.contains { $0.contains("killpg") }, "\(other.mode) \(other.reason) \(otherReport.sent)")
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
        check("menú: Dev local de terminal ajena ofrece Cerrar sin confirmación", plain.contains("> Cerrar\n") && plain.contains("> Cerrar  pide confirmación"), plain)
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

extension PortSelfTest {
    private static func record(cwd: String = "/Users/t/dev/app", command: String = "npm run dev", name: String = "Mi App!") -> ProjectRecord {
        ProjectRecord(
            id: UUID(uuidString: "ABCDEF12-0000-0000-0000-000000000001")!, name: name, cwd: cwd, commandLine: command,
            shellMode: .login, env: ["PORT": "3000"], expectedPorts: [3000], openURL: nil, source: .pinned, pinned: true,
            lastSeen: Date(timeIntervalSince1970: 1_800_000_000), lastLaunch: nil, managed: nil
        )
    }

    private static func plain(_ text: String, section: String) -> String {
        guard let start = text.range(of: section) else { return "" }
        return String(text[start.lowerBound...])
    }

    static func launching(_ base: URL) {
        var item = record()
        check("lanzar: zsh -l -c con cd y exec", PortLauncher.shellArguments(for: item)
              == ["zsh", "-l", "-c", "cd /Users/t/dev/app && exec npm run dev"], "\(PortLauncher.shellArguments(for: item))")
        item.shellMode = .interactive
        item.cwd = "/Users/t/my app"
        check("lanzar: -il si el registro lo pide y la carpeta se entrecomilla", PortLauncher.shellArguments(for: item)
              == ["zsh", "-il", "-c", "cd '/Users/t/my app' && exec npm run dev"], "\(PortLauncher.shellArguments(for: item))")
        let env = PortLauncher.environment(for: record(), base: ["PATH": "/usr/bin", "PORT": "1"])
        check("lanzar: env del agente más el del registro, el registro gana", env == ["PATH=/usr/bin", "PORT=3000"], "\(env)")

        let slug = PortLogs.slug(record())
        check("logs: slug seguro y estable", slug == "mi-app-abcdef", slug)
        check("logs: ruta en Application Support/CuotaIA/logs", PortLogs.path(for: record(), directory: PortLogs.directory(home: "/Users/t"))
              == "/Users/t/Library/Application Support/CuotaIA/logs/mi-app-abcdef.log")
        let dir = NSTemporaryDirectory() + "ports-logs-\(getpid())"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let log = dir + "/x.log"
        FileManager.default.createFile(atPath: log, contents: Data(count: 1_000))
        check("logs: no rota por debajo del límite", !PortLogs.rotateIfNeeded(log, limit: 1_000))
        FileManager.default.createFile(atPath: log, contents: Data(count: 1_001))
        check("logs: rota al pasar el límite y conserva .log.1", PortLogs.rotateIfNeeded(log, limit: 1_000)
              && !FileManager.default.fileExists(atPath: log) && FileManager.default.fileExists(atPath: log + ".1"))
        check("logs: el límite real es de 5 MB", PortLogs.limit == 5 * 1024 * 1024)
        let plist = LoginItem.plistText(label: "com.nicorodz.cuotaia", executable: "/x/CuotaIA")
        check("LaunchAgent: AbandonProcessGroup en true", plist.contains("<key>AbandonProcessGroup</key><true/>"), plist)

        guard let kinds = try? PortFixture.load(base.appendingPathComponent("orphan-and-kinds.json")) else { return }
        let env2 = PortEnvironment(fixture: kinds)
        let rows = PortModel.rows(snapshot: kinds.snapshot, containers: [], env: env2)
        guard let row = rows.first(where: { $0.ports == [3000] }), let launcher = row.launcher else { return }
        var managed = record(cwd: row.cwd ?? "", command: row.commandLine, name: "kit")
        let foreign = PortMenuBuilder.text(of: PortMenuBuilder.build(rows: rows, records: [managed], env: env2, context: PortActionContext(myUID: 501)))
        check("menú: una fila que no lanzó la app conserva HUÉRFANO y no ofrece Reiniciar", foreign.contains("[HUÉRFANO]") && !foreign.contains("> Reiniciar  "), foreign)
        check("menú: terminal ajena ofrece Cerrar, Copiar comando y Relanzar en segundo plano con confirmación",
              foreign.contains("> Cerrar  pide confirmación") && foreign.contains("> Copiar comando")
                && foreign.contains("> Relanzar en segundo plano  pide confirmación"), foreign)
        check("menú: nada abre Terminal.app", !foreign.contains("Terminal"), foreign)
        managed.managed = launcher.identity
        let adopted = PortMenuBuilder.text(of: PortMenuBuilder.build(rows: rows, records: [managed], env: env2, context: PortActionContext(myUID: 501)))
        check("menú: una fila lanzada por la app ofrece Reiniciar y Ver log, sin HUÉRFANO",
              adopted.contains("> Reiniciar  pide confirmación") && adopted.contains("> Ver log") && !adopted.contains("[HUÉRFANO]")
                && adopted.contains("lanzado por CuotaIA"), adopted)
        let adoptedRow = adopted.components(separatedBy: "● 8765").first ?? ""
        check("menú: lo adoptado ofrece Matar y no Cerrar ni Relanzar en segundo plano",
              adoptedRow.contains("> Matar  pide confirmación") && !adoptedRow.contains("> Cerrar") && !adoptedRow.contains("Relanzar en segundo plano"), adoptedRow)
        check("menú: servicios y apps no ofrecen Relanzar en segundo plano ni Copiar comando",
              plain(adopted, section: "Servicios").isEmpty == false && !plain(adopted, section: "Servicios").contains("Relanzar"), adopted)
        managed.managed = ProcIdentity(pid: launcher.identity.pid, startMicros: launcher.identity.startMicros + 1)
        check("menú: pid reusado no cuenta como lanzado por la app", !row.isManaged(by: managed))

        guard let py = rows.first(where: { $0.ports == [8765] }), let pyLauncher = py.launcher else { return }
        var viaApp = record(cwd: py.cwd ?? "", command: "python3 -m http.server 8765", name: "site")
        viaApp.managed = pyLauncher.identity
        check("registro: lo lanzado por la app se reconoce por identidad aunque el argv difiera", py.record(in: [viaApp])?.id == viaApp.id
              && PortMenuBuilder.fallenPinned(rows: [py], records: [viaApp]).isEmpty, "\(py.commandLine)")
        let tmpFile = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ports-managed-\(getpid())/proyectos.json")
        defer { try? FileManager.default.removeItem(at: tmpFile.deletingLastPathComponent()) }
        let managedRegistry = PortRegistry(url: tmpFile)
        let created = managedRegistry.register(
            PinRequest(name: "site", cwd: py.cwd ?? "", commandLine: "python3 -m http.server 8765", ports: [8765], env: [:]), source: .wrapper
        )
        managedRegistry.markLaunched(id: created.id, identity: pyLauncher.identity)
        managedRegistry.observe(rows: [py])
        check("registro: observar una fila lanzada por la app no crea un duplicado inferido",
              managedRegistry.records.count == 1 && managedRegistry.records[0].lastLaunch != nil, "\(managedRegistry.records.map { $0.commandLine })")

        var fallen = record()
        let missing = PortMenuBuilder.text(of: PortMenuBuilder.build(rows: [], records: [fallen], env: env2))
        check("menú: fijado caído con la carpeta ausente no ofrece Lanzar", !missing.contains("> Lanzar") && missing.contains("La carpeta ya no existe"), missing)
        let present = PortEnvironment(home: env2.home, now: env2.now, exists: { $0 == "/Users/t/dev/app" })
        let down = PortMenuBuilder.text(of: PortMenuBuilder.build(rows: [], records: [fallen], env: present))
        check("menú: fijado caído con la carpeta presente ofrece Lanzar y no Ver log sin lanzamientos previos",
              down.contains("> Lanzar  zsh -l") && !down.contains("Ver log") && !down.contains("> Matar"), down)
        fallen.lastLaunch = Date(timeIntervalSince1970: 1_800_000_000)
        let launched = PortMenuBuilder.text(of: PortMenuBuilder.build(rows: [], records: [fallen], env: present))
        check("menú: tras un lanzamiento aparece Ver log y Carpeta de logs", launched.contains("> Ver log") && launched.contains("> Carpeta de logs"), launched)
    }
}

extension PortSelfTest {
    private static func failed<T>(_ result: Result<T, PortEditError>) -> Bool {
        if case .failure = result { return true }
        return false
    }

    static func editing(_ base: URL) {
        check("editar: comando vacío o de varias líneas se rechaza", failed(PortEditing.command("  ")) && failed(PortEditing.command("a\nb")))
        check("editar: el comando se recorta", (try? PortEditing.command(" npm run dev ").get()) == "npm run dev")
        check("editar: URL vacía borra el override", (try? PortEditing.url("").get()) == .some(nil))
        check("editar: URL sin esquema http(s) o sin host se rechaza",
              failed(PortEditing.url("localhost:3000")) && failed(PortEditing.url("ftp://x")) && failed(PortEditing.url("http://")))
        check("editar: URL con host de Frappe se acepta", (try? PortEditing.url("https://zecore.localhost:8000/app").get()) == .some("https://zecore.localhost:8000/app"))

        guard let fixture = try? PortFixture.load(base.appendingPathComponent("npm-worker.json")) else { return }
        let env = PortEnvironment(fixture: fixture)
        let rows = PortModel.rows(snapshot: fixture.snapshot, containers: [], env: env)
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ports-edit-\(getpid())")
        try? FileManager.default.removeItem(at: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("proyectos.json")
        let registry = PortRegistry(url: file)
        registry.observe(rows: rows)
        guard let original = registry.records.first else { return }

        _ = registry.setCommand(id: original.id, to: "pnpm dev --host")
        let edited = registry.records[0]
        check("editar: el comando de lanzamiento cambia y el observado conserva el original",
              edited.commandLine == "pnpm dev --host" && edited.observedCommand == "npm run dev" && edited.matchCommand == "npm run dev")
        registry.observe(rows: rows)
        check("editar: tras editar, el escaneo no crea un duplicado y la fila se sigue reconociendo",
              registry.records.count == 1 && rows[0].record(in: registry.records)?.id == original.id
                && PortMenuBuilder.fallenPinned(rows: rows, records: registry.records).isEmpty, "\(registry.records.map { $0.commandLine })")
        check("editar: lo editado persiste", PortRegistry(url: file).records.first?.commandLine == "pnpm dev --host")
        check("editar: lanzar usa el comando editado", PortLauncher.shellArguments(for: edited).last?.hasSuffix("exec pnpm dev --host") == true)
        _ = registry.setCommand(id: original.id, to: "npm run dev")
        check("editar: volver al comando original limpia el observado", registry.records[0].observedCommand == nil)
        check("editar: un comando inválido no cambia nada", failed(registry.setCommand(id: original.id, to: "")) && registry.records[0].commandLine == "npm run dev")

        _ = registry.setURL(id: original.id, to: "https://app.localhost:5173/")
        let withURL = PortMenuBuilder.text(of: PortMenuBuilder.build(rows: rows, records: registry.records, env: env, context: PortActionContext(myUID: 501)))
        check("editar URL: Abrir y Copiar URL usan el override y se ve en el menú",
              withURL.contains("> Abrir  https://app.localhost:5173/") && withURL.contains("> Editar URL…  https://app.localhost:5173/")
                && withURL.contains("> Editar comando…"), withURL)
        _ = registry.setURL(id: original.id, to: "")
        let without = PortMenuBuilder.text(of: PortMenuBuilder.build(rows: rows, records: registry.records, env: env, context: PortActionContext(myUID: 501)))
        check("editar URL: sin override vuelve a localhost", without.contains("> Abrir  http://localhost:5173") && without.contains("> Editar URL…\n"), without)
        check("editar: un proyecto desconocido se rechaza", failed(registry.setURL(id: UUID(), to: "")))
    }
}

extension PortSelfTest {
    static func wrapper(_ base: URL) {
        let env = PortEnvironment(home: "/Users/t", now: 0, exists: { $0 == "/Users/t/dev/app/package.json" })
        let request = PortRun.request(
            argv: ["npm", "run", "dev", "--", "--host", "my host"], cwd: "/Users/t/dev/app/web",
            env: ["PORT": "3000", "API_TOKEN": "hunter2", "NODE_ENV": "development", "HOME": "/Users/t"], environment: env
        )
        check("ports-run: el comando queda con quoting POSIX y el proyecto sale del marcador",
              request?.commandLine == "npm run dev -- --host 'my host'" && request?.name == "app" && request?.cwd == "/Users/t/dev/app/web",
              "\(String(describing: request))")
        check("ports-run: el env pasa por el filtro (sin secretos ni HOME)", request?.env == ["PORT": "3000", "NODE_ENV": "development"], "\(String(describing: request?.env))")
        check("ports-run: sin comando no hay petición", PortRun.request(argv: [], cwd: "/x", env: [:], environment: env) == nil
              && PortRun.request(argv: [""], cwd: "/x", env: [:], environment: env) == nil)
        check("ports-run: resuelve contra el PATH y no registra lo que no existe",
              PortRun.resolves("npm", path: "/x:/opt/bin", isExecutable: { $0 == "/opt/bin/npm" })
                && !PortRun.resolves("npm", path: "/x:/opt/bin", isExecutable: { _ in false })
                && PortRun.resolves("./run.sh", path: "", isExecutable: { $0 == "./run.sh" }))
        check("ports-run: la forma registrada coincide con la que verá el escaneo",
              request?.commandLine.hasPrefix(PortCommandNormalizer.normalize(argv: ["node", "/opt/homebrew/lib/node_modules/npm/bin/npm-cli.js", "run", "dev"])) == true)

        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ports-run-\(getpid())")
        try? FileManager.default.removeItem(at: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("proyectos.json")
        let registry = PortRegistry(url: file)
        guard let request = request else { return }
        let first = registry.register(request, source: .wrapper)
        let again = registry.register(request, source: .wrapper)
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        check("ports-run: registra una vez, source wrapper, sin secretos en disco",
              registry.records.count == 1 && first.id == again.id && first.source == .wrapper && !text.contains("hunter2"), text)
        let other = PortRegistry(url: dir.appendingPathComponent("otro.json"))
        var inferred = request
        inferred.env = [:]
        other.register(inferred, source: .inferred)
        other.register(request, source: .wrapper)
        check("ports-run: capturar sobre un inferido lo asciende a wrapper y completa el env",
              other.records.count == 1 && other.records[0].source == .wrapper && other.records[0].env == ["PORT": "3000", "NODE_ENV": "development"], "\(other.records)")
    }
}

private final class SupervisorBench {
    var date = Date(timeIntervalSince1970: 1_800_000_000)
    var alive = Set<ProcIdentity>()
    var launches: [Date] = []
    var notices: [String] = []
    var nextPid: Int32 = 9_000
    var failLaunch = false
    let registry: PortRegistry
    var supervisor: PortSupervisor!
    let directory: URL

    init(name: String) {
        directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ports-sup-\(name)-\(getpid())")
        try? FileManager.default.removeItem(at: directory)
        let clock = ClockBox()
        registry = PortRegistry(url: directory.appendingPathComponent("proyectos.json"), now: { clock.date })
        clockBox = clock
        supervisor = PortSupervisor(
            registry: registry,
            now: { [unowned self] in self.date },
            isAlive: { [unowned self] in self.alive.contains($0) },
            launch: { [unowned self] record in
                self.launches.append(self.date)
                if self.failLaunch { return false }
                self.nextPid += 1
                let identity = ProcIdentity(pid: self.nextPid, startMicros: UInt64(self.date.timeIntervalSince1970 * 1_000_000))
                self.alive.insert(identity)
                self.registry.markLaunched(id: record.id, identity: identity)
                return true
            },
            notify: { [unowned self] title, _, _ in self.notices.append(title) }
        )
    }

    var clockBox: ClockBox

    final class ClockBox {
        var date = Date(timeIntervalSince1970: 1_800_000_000)
    }

    func advance(_ seconds: TimeInterval, rows: [PortRow] = [], scannedAt: Date? = nil) {
        date.addTimeInterval(seconds)
        clockBox.date = date
        supervisor.tick(rows: rows, scannedAt: scannedAt ?? date)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Un fijado lanzado por la app, vivo, con auto-relanzado opcional.
    func makeManaged(autoRestart: Bool) -> ProjectRecord {
        let record = registry.register(
            PinRequest(name: "api", cwd: "/Users/t/dev/api", commandLine: "npm run dev", ports: [3000], env: [:]), source: .wrapper
        )
        registry.pin(PinRequest(name: "api", cwd: "/Users/t/dev/api", commandLine: "npm run dev", ports: [3000], env: [:]))
        let identity = ProcIdentity(pid: 8_000, startMicros: 1)
        alive.insert(identity)
        registry.markLaunched(id: record.id, identity: identity)
        if autoRestart {
            registry.setAutoRestart(id: record.id, to: true)
        }
        return registry.record(id: record.id)!
    }

    func killManaged() {
        if let identity = registry.records.first?.managed {
            alive.remove(identity)
        }
    }
}

extension PortSelfTest {
    static func supervising(_ base: URL) {
        check("supervisor: backoff 1, 2, 4, 8, 16 s con tope de 30 s y 5 intentos",
              (0..<5).map { PortSupervisor.delay(forAttempt: $0) } == [1, 2, 4, 8, 16]
                && PortSupervisor.delayCap == 30 && PortSupervisor.maxAttempts == 5 && PortSupervisor.stableAfter == 30)

        // 1. Por defecto solo avisa: una vez, estado caído y sin relanzar.
        do {
            let bench = SupervisorBench(name: "default")
            defer { bench.cleanup() }
            _ = bench.makeManaged(autoRestart: false)
            bench.advance(1)
            bench.advance(1)
            check("supervisor: un fijado vivo no avisa", bench.notices.isEmpty)
            bench.alive.removeAll()
            bench.advance(1)
            bench.advance(1)
            bench.advance(5)
            check("supervisor: por defecto solo avisa una vez y no relanza", bench.notices == ["api se cayó"] && bench.launches.isEmpty, "\(bench.notices) \(bench.launches.count)")
            check("supervisor: el estado es caído", bench.supervisor.statuses().values.first == .fallen)
        }
        do {
            let bench = SupervisorBench(name: "coldstart")
            defer { bench.cleanup() }
            _ = bench.makeManaged(autoRestart: true)
            bench.alive.removeAll()
            bench.advance(1)
            bench.advance(30)
            check("supervisor: un fijado ya caído al iniciar la app no avisa ni relanza", bench.notices.isEmpty && bench.launches.isEmpty, "\(bench.notices)")
        }

        // 2. Auto-relanzado opt-in: backoff y Fallido tras 5 intentos que no se sostienen.
        do {
            let bench = SupervisorBench(name: "backoff")
            defer { bench.cleanup() }
            _ = bench.makeManaged(autoRestart: true)
            bench.advance(1)
            let start = bench.date
            bench.killManaged()
            var elapsed: [Int] = []
            var seen = 0
            for _ in 0..<80 {
                bench.advance(1)
                if bench.launches.count > seen {
                    seen = bench.launches.count
                    elapsed.append(Int(bench.date.timeIntervalSince(start)))
                    bench.killManaged()
                }
            }
            let gaps = zip(elapsed.dropFirst(), elapsed).map { $0 - $1 }
            check("supervisor: exactamente 5 relanzamientos", bench.launches.count == 5, "\(elapsed)")
            let expectedGaps: [Int] = [2, 4, 8, 16]
            let gapsMatch = gaps.count == 4 && (0..<4).allSatisfy { abs(gaps[$0] - expectedGaps[$0]) <= 1 }
            check("supervisor: los intervalos crecen 2, 4, 8, 16 (más el tick de 1 s)", gapsMatch, "\(gaps) desde \(elapsed)")
            check("supervisor: tras 5 intentos pasa a Fallido con una notificación y no relanza más",
                  bench.notices == ["api quedó fallido"] && bench.supervisor.statuses().values.first == .failed, "\(bench.notices)")
            bench.advance(60)
            check("supervisor: Fallido no reintenta", bench.launches.count == 5)
            if let id = bench.registry.records.first?.id {
                bench.supervisor.reset(id)
                check("supervisor: Lanzar manual limpia el Fallido", bench.supervisor.statuses().isEmpty)
            }
        }

        // 3. Estable tras 30 s: los intentos vuelven a cero.
        do {
            let bench = SupervisorBench(name: "stable")
            defer { bench.cleanup() }
            _ = bench.makeManaged(autoRestart: true)
            bench.advance(1)
            bench.killManaged()
            for _ in 0..<4 { bench.advance(1) }
            check("supervisor: relanza tras la primera caída", bench.launches.count == 1, "\(bench.launches.count)")
            bench.advance(10)
            bench.killManaged()
            bench.advance(1)
            bench.advance(1)
            bench.advance(1)
            check("supervisor: caer antes de 30 s sube el retraso a 2 s", bench.launches.count == 2 && (bench.supervisor.states.values.first?.attempts ?? 0) == 2, "\(bench.launches.count)")
            bench.advance(1)
            bench.advance(1)
            bench.advance(35)
            check("supervisor: tras 30 s de uptime los intentos vuelven a cero", bench.supervisor.states.values.first?.attempts == 0, "\(String(describing: bench.supervisor.states.values.first?.attempts))")
            bench.killManaged()
            bench.advance(1)
            bench.advance(1)
            check("supervisor: después de estable el retraso vuelve a 1 s", bench.launches.count == 3, "\(bench.launches.count)")
        }

        // 4. Cierre manual y procesos ajenos.
        do {
            let bench = SupervisorBench(name: "manual")
            defer { bench.cleanup() }
            let record = bench.makeManaged(autoRestart: true)
            bench.advance(1)
            bench.supervisor.manualStop(record.id)
            bench.killManaged()
            for _ in 0..<10 { bench.advance(1) }
            check("supervisor: un cierre manual cancela el auto-relanzado, no avisa y suelta la adopción",
                  bench.launches.isEmpty && bench.notices.isEmpty && bench.registry.record(id: record.id)?.managed == nil, "\(bench.launches.count) \(bench.notices)")
        }
        do {
            let bench = SupervisorBench(name: "foreign")
            defer { bench.cleanup() }
            let record = bench.makeManaged(autoRestart: true)
            bench.registry.clearManaged(id: record.id)
            guard let fixture = try? PortFixture.load(base.appendingPathComponent("npm-worker.json")) else { return }
            var row = PortModel.rows(snapshot: fixture.snapshot, containers: [], env: PortEnvironment(fixture: fixture))[0]
            row.cwd = "/Users/t/dev/api"
            row.commandLine = "npm run dev"
            bench.advance(1, rows: [row])
            bench.advance(1)
            for _ in 0..<10 { bench.advance(1) }
            check("supervisor: auto-relanzado solo para lo que lanzó la app: un fijado ajeno solo avisa",
                  bench.launches.isEmpty && bench.notices == ["api se cayó"], "\(bench.launches.count) \(bench.notices)")
        }

        // 4b. Tras «Cerrar», las filas de un escaneo anterior no cuentan y el cierre no produce un aviso falso.
        for autoRestart in [false, true] {
            let bench = SupervisorBench(name: "stale\(autoRestart)")
            defer { bench.cleanup() }
            let record = bench.makeManaged(autoRestart: autoRestart)
            guard let fixture = try? PortFixture.load(base.appendingPathComponent("npm-worker.json")) else { return }
            var row = PortModel.rows(snapshot: fixture.snapshot, containers: [], env: PortEnvironment(fixture: fixture))[0]
            row.cwd = "/Users/t/dev/api"
            row.commandLine = "npm run dev"
            bench.advance(1, rows: [row])
            let scanBeforeStop = bench.date
            bench.advance(1, rows: [row])
            bench.supervisor.manualStop(record.id)
            bench.alive.removeAll()
            bench.advance(1, rows: [row], scannedAt: scanBeforeStop)
            bench.advance(1, rows: [row], scannedAt: scanBeforeStop)
            bench.advance(1, rows: [row])
            bench.advance(1, rows: [])
            for _ in 0..<12 { bench.advance(1, rows: []) }
            check("supervisor: tras Cerrar, filas de escaneos anteriores no producen «se cayó» ni relanzan (autoRestart \(autoRestart))",
                  bench.notices.isEmpty && bench.launches.isEmpty && bench.supervisor.statuses().values.first != .failed,
                  "\(bench.notices) \(bench.launches.count)")
        }

        // 5. El menú.
        let down = ProjectRecord(
            id: UUID(), name: "api", cwd: "/Users/t/dev/api", commandLine: "npm run dev", shellMode: .login, env: [:],
            expectedPorts: [3000], openURL: nil, source: .pinned, pinned: true, lastSeen: Date(timeIntervalSince1970: 1_800_000_000),
            lastLaunch: nil, managed: nil
        )
        let env = PortEnvironment(home: "/Users/t", now: 1_800_000_000, exists: { _ in true })
        func menu(_ status: SupervisorStatus?, record: ProjectRecord = down) -> String {
            var context = PortActionContext(myUID: 501)
            if let status = status { context.supervisor[record.id] = status }
            return PortMenuBuilder.text(of: PortMenuBuilder.build(rows: [], records: [record], env: env, context: context))
        }
        check("menú: estados detenido, caído, relanzando y fallido",
              menu(nil).contains("○ api :3000 detenido") && menu(.fallen).contains("○ api :3000 caído")
                && menu(.retrying(attempt: 2, seconds: 4)).contains("relanzando 2/5 en 4 s") && menu(.failed).contains("○ api :3000 fallido"))
        check("menú: Lanzar sigue disponible en caído y fallido", menu(.fallen).contains("> Lanzar") && menu(.failed).contains("> Lanzar"))
        var optIn = down
        optIn.autoRestart = true
        check("menú: el opt-in por proyecto se ve y se alterna", menu(nil).contains("> Auto-relanzar si cae  desactivado")
              && menu(nil, record: optIn).contains("> Auto-relanzar si cae  activado · solo si lo lanzó la app"))
    }
}

extension PortSelfTest {
    /// Dos procesos (la app y `prun`) escriben el mismo proyectos.json: ninguno pisa al otro.
    static func concurrentRegistry(_ base: URL) {
        guard let fixture = try? PortFixture.load(base.appendingPathComponent("npm-worker.json")) else { return }
        let env = PortEnvironment(fixture: fixture)
        let rows = PortModel.rows(snapshot: fixture.snapshot, containers: [], env: env)
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ports-concurrent-\(getpid())")
        try? FileManager.default.removeItem(at: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("proyectos.json")
        let app = PortRegistry(url: file)
        app.observe(rows: rows)
        let prun = PortRegistry(url: file)
        let wrapped = prun.register(
            PinRequest(name: "api", cwd: "/Users/t/dev/api", commandLine: "node server.js", ports: [], env: ["PORT": "4000"]), source: .wrapper
        )
        prun.register(
            PinRequest(name: "app", cwd: "/Users/t/dev/app", commandLine: "npm run dev", ports: [5173], env: ["NODE_ENV": "development"]), source: .wrapper
        )
        app.observe(rows: rows)
        app.pin(rows[0].pinRequest!)
        let onDisk = PortRegistry(url: file).records
        check("registro: lo que escribió prun sobrevive a la escritura de la app", onDisk.contains { $0.id == wrapped.id }
              && onDisk.count == 2, "\(onDisk.map { $0.name + ":" + $0.commandLine })")
        let upgraded = onDisk.first { $0.commandLine == "npm run dev" }
        check("registro: el wrapper sobre un inferido de la app queda wrapper y fijado por la app", upgraded?.source == .wrapper && upgraded?.pinned == true
              && upgraded?.env == ["NODE_ENV": "development"], "\(String(describing: upgraded))")
        check("registro: la app también ve en memoria lo que escribió prun", app.records.contains { $0.id == wrapped.id })
        prun.register(PinRequest(name: "web", cwd: "/Users/t/dev/web", commandLine: "vite", ports: [], env: [:]), source: .wrapper)
        app.unpin(id: upgraded!.id)
        let final = PortRegistry(url: file).records
        check("registro: tres escritores alternados conservan los tres proyectos y el desfijado",
              final.count == 3 && final.first { $0.id == upgraded!.id }?.pinned == false, "\(final.map { $0.name })")
    }
}

extension PortSelfTest {
    private static func allEntries(_ entries: [PortMenuEntry]) -> [PortMenuEntry] {
        entries.flatMap { entry -> [PortMenuEntry] in
            switch entry {
            case .row(_, let children), .group(_, _, let children):
                return [entry] + allEntries(children)
            default:
                return [entry]
            }
        }
    }

    static func redaction(_ base: URL) {
        let secret = "hunter2"
        let cases: [(argv: [String], expected: String)] = [
            (["node", "server.js", "--token", secret, "--port", "3000"], "node server.js --token *** --port 3000"),
            (["node", "server.js", "--api-key=" + secret], "node server.js --api-key=***"),
            (["env", "DB_PASSWORD=" + secret, "PORT=3000", "node", "x.js"], "env DB_PASSWORD=*** PORT=3000 node x.js"),
            (["curl", "https://user:" + secret + "@host/x"], "curl https://user:***@host/x"),
            (["curl", "-H", "Authorization: Bearer " + secret], "curl -H 'Authorization: Bearer ***'"),
            (["python3", "app.py", "--client-secret", secret + " x"], "python3 app.py --client-secret ***"),
            (["python3", "-m", "http.server", "8000", "--directory", "/x"], "python3 -m http.server 8000 --directory /x"),
            (["node", "a.js", "--secret", "--verbose"], "node a.js --secret --verbose")
        ]
        for item in cases {
            let got = PortCommandNormalizer.normalize(argv: item.argv)
            check("redacción: \(item.expected)", got == item.expected && !got.contains(secret), "obtuvo '\(got)'")
        }
        redactionFixtures(directory: base.path + "/redaction")
        check("redacción: un comando ya normalizado se redacta igual desde el texto",
              PortRedaction.redact("npm run dev --token " + secret + " DB_PASS=" + secret) == "npm run dev --token *** DB_PASS=***")
        check("redacción: el marcador se reconoce", PortRedaction.hasMarker("npm run dev --token ***") && !PortRedaction.hasMarker("npm run dev"))

        guard let fixture = try? PortFixture.load(base.appendingPathComponent("npm-worker.json")) else { return }
        var snapshot = fixture.snapshot
        if let index = snapshot.processes.firstIndex(where: { $0.identity.pid == 200 }) {
            snapshot.processes[index].argv = ["node", "/opt/homebrew/lib/node_modules/npm/bin/npm-cli.js", "run", "dev", "--", "--token", secret]
        }
        let env = PortEnvironment(fixture: fixture)
        let rows = PortModel.rows(snapshot: snapshot, containers: [], env: env)
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ports-redact-\(getpid())")
        try? FileManager.default.removeItem(at: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("proyectos.json")
        let registry = PortRegistry(url: file)
        registry.observe(rows: rows)
        registry.pin(rows[0].pinRequest!)
        let onDisk = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        check("redacción: el registro en disco no contiene el secreto del argv", !onDisk.contains(secret) && onDisk.contains("--token ***"), onDisk)

        let spec = PortMenuBuilder.build(rows: rows, records: registry.records, env: env, context: PortActionContext(myUID: 501))
        let copied = allEntries(spec.entries).compactMap { entry -> String? in
            if case .action(_, _, .copy(let text)) = entry, text.contains("npm") { return text }
            return nil
        }
        check("redacción: Copiar comando entrega el comando sin el secreto", copied.count == 1 && !copied[0].contains(secret), "\(copied)")
        let shown = PortMenuBuilder.text(of: spec)
        check("redacción: el menú no muestra el secreto", !shown.contains(secret), shown)

        var typed = ProjectRecord(
            id: UUID(), name: "api", cwd: "/Users/t/dev/api", commandLine: "node server.js --token " + secret, shellMode: .login, env: [:],
            expectedPorts: [3000], openURL: nil, source: .pinned, pinned: true, lastSeen: Date(timeIntervalSince1970: 1_800_000_000),
            lastLaunch: nil, managed: nil
        )
        let header = PortLauncher.logHeader(for: typed)
        check("redacción: el log no escribe el secreto del comando", !header.contains(secret) && header.contains("--token ***"), header)
        let fallen = PortMenuBuilder.text(of: PortMenuBuilder.build(rows: [], records: [typed], env: PortEnvironment(home: "/Users/t", now: 1_800_000_000, exists: { _ in true }), context: PortActionContext(myUID: 501)))
        check("redacción: el fijado caído no muestra el secreto", !fallen.contains(secret), fallen)
        typed.commandLine = "node server.js --token ***"
        let redacted = PortMenuBuilder.text(of: PortMenuBuilder.build(rows: [], records: [typed], env: PortEnvironment(home: "/Users/t", now: 1_800_000_000, exists: { _ in true }), context: PortActionContext(myUID: 501)))
        check("redacción: un comando guardado sin su secreto no ofrece Lanzar y manda a editarlo",
              !redacted.contains("> Lanzar") && redacted.contains("se guardó sin su secreto") && redacted.contains("> Editar comando…"), redacted)
    }
}

extension PortSelfTest {
    /// Mientras un lanzamiento espera su puerto (hasta 20 s), Forzar responde al tiro.
    static func responsiveness(_ base: URL) {
        guard let fixture = try? PortFixture.load(base.appendingPathComponent("npm-worker.json")),
              let row = PortModel.rows(snapshot: fixture.snapshot, containers: [], env: PortEnvironment(fixture: fixture)).first else { return }
        let record = ProjectRecord(
            id: UUID(), name: "slow", cwd: "/Users/t/dev/slow", commandLine: "npm run dev", shellMode: .login, env: [:],
            expectedPorts: [3000], openURL: nil, source: .pinned, pinned: true, lastSeen: Date(), lastLaunch: nil, managed: nil
        )
        let waiting = DispatchSemaphore(value: 0)
        let notices = NSMutableArray()
        let runner = PortActionRunner(
            spawn: { _, _ in PortLauncher.Launched(identity: ProcIdentity(pid: 4242, startMicros: 1), log: "/dev/null") },
            awaitStart: { _, _ in
                waiting.signal()
                Thread.sleep(forTimeInterval: 1.5)
                return .timeout
            },
            adopt: { _, _ in },
            notify: { title, _, _ in notices.add(title) }
        )
        let launchDone = DispatchSemaphore(value: 0)
        runner.launch(record, logsDirectory: "/tmp") { launchDone.signal() }
        _ = waiting.wait(timeout: .now() + 2)

        let table = FakeProcessTable(snapshot: fixture.snapshot)
        table.portOpenPolls = 0
        let plan = PortKill.plan(row: row, table: table, selfPid: 99_999, selfPgid: 99_999, myUID: 501)
        let forced = DispatchSemaphore(value: 0)
        let started = Date()
        var report = SignalReport()
        runner.forceKill(plan: plan, table: table) { signalReport, _ in
            report = signalReport
            forced.signal()
        }
        let answered = forced.wait(timeout: .now() + 3) == .success
        let elapsed = Date().timeIntervalSince(started)
        check("Forzar responde al tiro mientras otro lanzamiento espera su puerto", answered && elapsed < 0.6 && !report.sent.isEmpty,
              String(format: "respondió en %.2f s", elapsed))
        check("el aviso del lanzamiento lento llega después, con su espera completa", launchDone.wait(timeout: .now() + 3) == .success && notices.contains("slow no arrancó"), "\(notices)")
    }
}

extension PortSelfTest {
    static func logsAndZombies() {
        let dir = NSTemporaryDirectory() + "ports-nits-\(getpid())"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        // Un log que el proceso sigue escribiendo se rota por tamaño sin cerrarle el descriptor.
        let log = dir + "/run.log"
        FileManager.default.createFile(atPath: log, contents: Data(repeating: 65, count: 2_000))
        let fd = open(log, O_WRONLY | O_APPEND)
        check("logs: por debajo del límite no rota mientras corre", !PortLogs.rotateWhileRunning(log, limit: 5_000))
        let rotated = PortLogs.rotateWhileRunning(log, limit: 1_000)
        let old = (try? Data(contentsOf: URL(fileURLWithPath: log + ".1")))?.count ?? -1
        let current = ((try? FileManager.default.attributesOfItem(atPath: log))?[.size] as? UInt64) ?? 99
        check("logs: rota mientras corre: copia al .1 y trunca el original", rotated && old == 2_000 && current == 0, "rotó \(rotated), .1 \(old) B, log \(current) B")
        _ = "después\n".withCString { write(fd, $0, strlen($0)) }
        close(fd)
        let after = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        check("logs: el proceso sigue escribiendo en el mismo archivo, desde el principio", after == "después\n", after)

        // Un hijo que termina no queda zombi.
        let record = ProjectRecord(
            id: UUID(), name: "corto", cwd: dir, commandLine: "true", shellMode: .login, env: [:], expectedPorts: [],
            openURL: nil, source: .wrapper, pinned: false, lastSeen: Date(), lastLaunch: nil, managed: nil
        )
        guard let launched = try? PortLauncher.spawn(record: record, logsDirectory: dir + "/logs") else {
            check("zombis: se pudo lanzar el hijo corto", false)
            return
        }
        let pid = launched.identity.pid
        var gone = false
        for _ in 0..<40 {
            if kill(pid, 0) != 0 && errno == ESRCH {
                gone = true
                break
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        if !gone {
            var status: Int32 = 0
            waitpid(pid, &status, WNOHANG)
        }
        check("zombis: un hijo lanzado que termina se recoge con waitpid y desaparece", gone, "pid \(pid) sigue como zombi")
    }
}

extension PortSelfTest {
    /// `redaction/cases.json`: lo que se oculta y lo que no (`*file`, `*path` y valores .pem/.key/.crt).
    static func redactionFixtures(directory: String) {
        struct Case: Codable {
            var text: String
            var expected: String
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: directory + "/cases.json")),
              let cases = try? JSONDecoder().decode([Case].self, from: data) else {
            check("fixtures de redacción en \(directory)", false)
            return
        }
        for item in cases {
            let got = PortRedaction.redact(item.text)
            check("redacción fixture: \(item.text)", got == item.expected, "obtuvo '\(got)'")
        }
    }
}

/// Un mundo mínimo para las acciones sobre un mismo proyecto: instancias que se lanzan y se matan.
private final class WorldTable: ProcessTable {
    private let lock = NSLock()
    private var alive: [Int32: PortProcess] = [:]
    private var next: Int32 = 40_000
    private(set) var spawned = 0
    private var ports: [Int32: UInt16] = [:]
    /// Lo que tarda una señal en hacer efecto: abre la ventana donde dos acciones se pisan.
    var signalDelay: TimeInterval = 0

    var instances: Int {
        lock.lock()
        defer { lock.unlock() }
        return alive.count
    }

    @discardableResult
    func spawnInstance(port: UInt16 = 47_100) -> PortProcess {
        lock.lock()
        defer { lock.unlock() }
        next += 1
        spawned += 1
        let process = PortProcess(
            identity: ProcIdentity(pid: next, startMicros: UInt64(1_000 + next)), ppid: 1, pgid: next, uid: getuid(), hasTTY: false,
            name: "node", path: "/opt/homebrew/bin/node", argv: ["node", "server.js"], cwd: "/Users/t/dev/x", env: [:]
        )
        alive[next] = process
        ports[next] = port
        return process
    }

    func identity(pid: Int32) -> ProcIdentity? { process(pid: pid)?.identity }
    func process(pid: Int32) -> PortProcess? {
        lock.lock()
        defer { lock.unlock() }
        return alive[pid]
    }
    func groupMembers(pgid: Int32) -> [PortProcess] {
        lock.lock()
        defer { lock.unlock() }
        return alive.values.filter { $0.pgid == pgid }
    }
    func descendants(of pid: Int32) -> [PortProcess] { [] }
    func send(_ signal: Int32, to pid: Int32) -> Int32 {
        Thread.sleep(forTimeInterval: signalDelay)
        lock.lock()
        defer { lock.unlock() }
        alive[pid] = nil
        return 0
    }
    func sendGroup(_ signal: Int32, to pgid: Int32) -> Int32 {
        Thread.sleep(forTimeInterval: signalDelay)
        lock.lock()
        defer { lock.unlock() }
        alive = alive.filter { $0.value.pgid != pgid }
        return 0
    }
    func isPortOpen(_ port: UInt16, hosts: [String]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return alive.keys.contains { ports[$0] == port }
    }
}

extension PortSelfTest {
    private static func serializedBench() -> (WorldTable, PortActionRunner, PortRow, ProjectRecord, () -> Set<ProcIdentity>, NSLock, NSMutableSet) {
        let world = WorldTable()
        let first = world.spawnInstance()
        let adopted = NSMutableSet()
        let lock = NSLock()
        let runner = PortActionRunner(
            spawn: { _, _ in
                let process = world.spawnInstance()
                return PortLauncher.Launched(identity: process.identity, log: "/dev/null")
            },
            awaitStart: { _, _ in .listening(47_100) },
            adopt: { _, identity in
                lock.lock()
                adopted.add(identity.pid)
                lock.unlock()
            },
            notify: { _, _, _ in }
        )
        let snapshot = PortSnapshot(
            takenAt: 0, listeners: [RawListener(identity: first.identity, port: 47_100, address: "127.0.0.1")], processes: [first]
        )
        let env = PortEnvironment(home: "/Users/t", now: 0, exists: { _ in false })
        let row = PortModel.rows(snapshot: snapshot, containers: [], env: env)[0]
        let record = ProjectRecord(
            id: UUID(), name: "x", cwd: "/Users/t/dev/x", commandLine: "node server.js", shellMode: .login, env: [:],
            expectedPorts: [47_100], openURL: nil, source: .pinned, pinned: true, lastSeen: Date(), lastLaunch: nil, managed: nil
        )
        let managed: () -> Set<ProcIdentity> = {
            lock.lock()
            defer { lock.unlock() }
            return Set((adopted.allObjects as? [Int32] ?? []).compactMap { world.process(pid: $0)?.identity })
        }
        return (world, runner, row, record, managed, lock, adopted)
    }

    static func serializedActions() {
        // Dos Reiniciar seguidos del mismo proyecto: una sola instancia al final.
        do {
            let (world, runner, row, record, managed, _, _) = serializedBench()
            world.signalDelay = 0.3
            let group = DispatchGroup()
            for _ in 0..<2 {
                group.enter()
                runner.restart(key: record.id.uuidString, row: row, record: record, logsDirectory: "/tmp", table: world, managed: managed) { _ in group.leave() }
            }
            let finished = group.wait(timeout: .now() + 10) == .success
            check("acciones: dos Reiniciar seguidos dejan 1 instancia", finished && world.instances == 1, "instancias \(world.instances), lanzadas \(world.spawned)")
        }
        // Matar justo después de Reiniciar: 0 instancias.
        do {
            let (world, runner, row, record, managed, _, _) = serializedBench()
            let group = DispatchGroup()
            group.enter()
            runner.restart(key: record.id.uuidString, row: row, record: record, logsDirectory: "/tmp", table: world, managed: managed) { _ in group.leave() }
            group.enter()
            runner.kill(key: record.id.uuidString, row: row, table: world, managed: managed) { _ in group.leave() }
            let finished = group.wait(timeout: .now() + 10) == .success
            check("acciones: Matar justo después de Reiniciar deja 0 instancias", finished && world.instances == 0, "instancias \(world.instances), lanzadas \(world.spawned)")
        }
        // Dos instancias del mismo proyecto: Cerrar en la segunda no toca a la que reinició la app.
        do {
            let (world, runner, row, record, managed, _, _) = serializedBench()
            let group = DispatchGroup()
            var reborn: ProcIdentity?
            group.enter()
            runner.restart(key: record.id.uuidString, row: row, record: record, logsDirectory: "/tmp", table: world, managed: managed) { result in
                if case .restarted(let launched) = result { reborn = launched.identity }
                group.leave()
            }
            _ = group.wait(timeout: .now() + 10)
            let second = world.spawnInstance(port: 47_101)
            let secondRow = PortModel.rows(
                snapshot: PortSnapshot(takenAt: 0, listeners: [RawListener(identity: second.identity, port: 47_101, address: "127.0.0.1")], processes: [second]),
                containers: [], env: PortEnvironment(home: "/Users/t", now: 0, exists: { _ in false })
            )[0]
            group.enter()
            runner.kill(key: record.id.uuidString, row: secondRow, table: world, managed: managed) { _ in group.leave() }
            let finished = group.wait(timeout: .now() + 10) == .success
            check("acciones: Cerrar en la segunda instancia mata a esa y deja viva a la que reinició la app",
                  finished && world.process(pid: second.identity.pid) == nil && reborn.map { world.process(pid: $0.pid) != nil } == true,
                  "segunda viva: \(world.process(pid: second.identity.pid) != nil), reiniciada viva: \(reborn.map { world.process(pid: $0.pid) != nil } ?? false)")
        }
        // B murió desde su terminal: Cerrar en su fila vieja no toca a la instancia que reinició la app.
        do {
            let (world, runner, row, record, managed, _, _) = serializedBench()
            let group = DispatchGroup()
            var reborn: ProcIdentity?
            group.enter()
            runner.restart(key: record.id.uuidString, row: row, record: record, logsDirectory: "/tmp", table: world, managed: managed) { result in
                if case .restarted(let launched) = result { reborn = launched.identity }
                group.leave()
            }
            _ = group.wait(timeout: .now() + 10)
            let second = world.spawnInstance(port: 47_101)
            let secondRow = PortModel.rows(
                snapshot: PortSnapshot(takenAt: 0, listeners: [RawListener(identity: second.identity, port: 47_101, address: "127.0.0.1")], processes: [second]),
                containers: [], env: PortEnvironment(home: "/Users/t", now: 0, exists: { _ in false })
            )[0]
            _ = world.send(SIGTERM, to: second.identity.pid)
            var refused = false
            group.enter()
            runner.kill(key: record.id.uuidString, row: secondRow, table: world, managed: managed) { result in
                if case .refused = result { refused = true }
                group.leave()
            }
            _ = group.wait(timeout: .now() + 10)
            check("acciones: Cerrar en la fila vieja de una instancia que murió da «ya no corre» y no toca a la reiniciada",
                  refused && reborn.map { world.process(pid: $0.pid) != nil } == true,
                  "rechazado \(refused), reiniciada viva: \(reborn.map { world.process(pid: $0.pid) != nil } ?? false)")
        }
        // Cadena de reemplazos A→A'→A'': la fila vieja de A llega hasta la última instancia.
        do {
            let (world, runner, row, record, managed, _, _) = serializedBench()
            let group = DispatchGroup()
            for _ in 0..<2 {
                group.enter()
                runner.restart(key: record.id.uuidString, row: row, record: record, logsDirectory: "/tmp", table: world, managed: managed) { _ in group.leave() }
            }
            _ = group.wait(timeout: .now() + 10)
            let before = world.instances
            group.enter()
            runner.kill(key: record.id.uuidString, row: row, table: world, managed: managed) { _ in group.leave() }
            let finished = group.wait(timeout: .now() + 10) == .success
            check("acciones: la fila vieja sigue la cadena de dos reemplazos y mata a la última instancia",
                  finished && before == 1 && world.instances == 0, "antes \(before), después \(world.instances)")
        }
        // Matar y luego Reiniciar con la fila vieja: se respeta el orden y queda 1.
        do {
            let (world, runner, row, record, managed, _, _) = serializedBench()
            let group = DispatchGroup()
            group.enter()
            runner.kill(key: record.id.uuidString, row: row, table: world, managed: managed) { _ in group.leave() }
            group.enter()
            runner.restart(key: record.id.uuidString, row: row, record: record, logsDirectory: "/tmp", table: world, managed: managed) { _ in group.leave() }
            let finished = group.wait(timeout: .now() + 10) == .success
            check("acciones: Matar y luego Reiniciar del mismo proyecto terminan con la instancia nueva", finished && world.instances == 1, "instancias \(world.instances)")
        }
    }
}
