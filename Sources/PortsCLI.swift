import AppKit
import Foundation

/// Modos de línea de comandos del gestor de puertos (`--ports-*`), para verificar sin la UI.
enum PortsCLI {
    /// Despacha el modo pedido y devuelve el código de salida del proceso.
    static func run(_ args: [String]) -> Int32 {
        switch args.first {
        case "--ports-scan":
            return scan(Array(args.dropFirst()))
        case "--ports-lsof-diff":
            return lsofDiff()
        case "--ports-render":
            return render(Array(args.dropFirst()))
        case "--ports-menu-dump":
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            // El registro va a un archivo temporal: la verificación no escribe en el real.
            let registry = PortRegistry(
                url: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ports-menu-dump-\(getpid()).json")
            )
            defer { try? FileManager.default.removeItem(at: registry.url) }
            print(PortsMenuController(registry: registry).menuOutline(wait: 2))
            return 0
        case "--ports-probe":
            return probe(Array(args.dropFirst()))
        case "--ports-registry":
            return registry(Array(args.dropFirst()))
        case "--ports-docker":
            return docker(Array(args.dropFirst()))
        case "--ports-kill":
            return kill(Array(args.dropFirst()))
        case "--ports-supervise":
            return supervise(Array(args.dropFirst()))
        case "--ports-run":
            return PortRun.run(Array(args.dropFirst()))
        case "--ports-launch":
            return launch(Array(args.dropFirst()))
        case "--ports-restart":
            return restart(Array(args.dropFirst()))
        case "--ports-selftest":
            return PortSelfTest.run(directory: args.count > 1 ? args[1] : fixturesDirectory())
        default:
            fputs("modo desconocido: \(args.first ?? "")\n", stderr)
            return 2
        }
    }

    /// `fixtures/ports` junto al ejecutable (`CuotaIA.app/Contents/MacOS`) o bajo el directorio actual.
    private static func fixturesDirectory() -> String {
        let beside = URL(fileURLWithPath: CommandLine.arguments[0])
            .resolvingSymlinksInPath()
            .deletingLastPathComponent()
            .appendingPathComponent("../../../fixtures/ports")
            .standardized.path
        return FileManager.default.fileExists(atPath: beside) ? beside : "fixtures/ports"
    }

    /// Escanea la máquina real y lo imprime como tabla o como JSON del snapshot.
    private static func scan(_ flags: [String]) -> Int32 {
        let started = DispatchTime.now()
        let snapshot: PortSnapshot
        do {
            snapshot = try LivePortSource().snapshot()
        } catch {
            fputs("scan error: \(error)\n", stderr)
            return 1
        }
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e6

        if flags.contains("--json") {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(snapshot) {
                print(String(decoding: data, as: UTF8.self))
            }
        } else {
            let byIdentity = Dictionary(uniqueKeysWithValues: snapshot.processes.map { ($0.identity, $0) })
            for listener in snapshot.listeners {
                let process = byIdentity[listener.identity]
                let command = process.map { $0.argv.joined(separator: " ") } ?? "-"
                print(
                    "\(listener.port)\tpid \(listener.identity.pid)\t\(listener.address)\t" +
                        "\(process?.name ?? "-")\t\(command.prefix(80))"
                )
            }
        }
        if flags.contains("--timing") {
            fputs(
                String(
                    format: "timing: %.1f ms, %d sockets, %d procesos\n",
                    elapsedMs, snapshot.listeners.count, snapshot.processes.count
                ),
                stderr
            )
        }
        return 0
    }

    /// Sonda en vivo un puerto; si es de una DB por nombre, dice que no se sondea en vez de hablarle.
    private static func probe(_ args: [String]) -> Int32 {
        guard let text = args.first, let port = UInt16(text) else {
            fputs("uso: --ports-probe <puerto>\n", stderr)
            return 2
        }
        let env = PortEnvironment.live()
        let rows = (try? LivePorts.rows(env: env)) ?? []
        let result: ProbeResult
        if let row = rows.first(where: { $0.ports.contains(port) }) {
            result = PortProbe.probe(row: row)
            print("fila: \(PortMenuBuilder.plain(PortMenuBuilder.label(for: row)))")
        } else {
            result = PortProbe.probe(host: "127.0.0.1", port: port)
            print("fila: nada escucha en :\(port) según el escáner; se sondea de todos modos")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: (try? encoder.encode(result)) ?? Data(), as: UTF8.self))
        return result.kind == .unreachable ? 1 : 0
    }

    /// Lista un `proyectos.json`; con `--file` y `--observe` o `--pin` también escribe en ese archivo.
    private static func registry(_ args: [String]) -> Int32 {
        var url = PortRegistry.defaultURL
        if let index = args.firstIndex(of: "--file"), index + 1 < args.count {
            url = URL(fileURLWithPath: args[index + 1])
        }
        let writes = args.contains("--observe") || args.contains("--pin") || args.contains("--unpin")
            || args.contains("--set-command") || args.contains("--set-url") || args.contains("--auto-restart")
        if writes && !args.contains("--file") {
            fputs("--observe, --pin y --unpin exigen --file <ruta>: la CLI no escribe en el registro real\n", stderr)
            return 2
        }
        let registry = PortRegistry(url: url)
        for (flag, isCommand) in [("--set-command", true), ("--set-url", false)] {
            guard let index = args.firstIndex(of: flag), index + 2 < args.count else {
                continue
            }
            guard let record = registry.records.first(where: { $0.name == args[index + 1] }) else {
                fputs("sin proyecto llamado \(args[index + 1]) en \(url.path)\n", stderr)
                return 1
            }
            let result = isCommand ? registry.setCommand(id: record.id, to: args[index + 2]) : registry.setURL(id: record.id, to: args[index + 2])
            if case .failure(let error) = result {
                fputs("rechazado: \(error.message)\n", stderr)
                return 1
            }
        }
        if let index = args.firstIndex(of: "--auto-restart"), index + 2 < args.count {
            guard let record = registry.records.first(where: { $0.name == args[index + 1] }) else {
                fputs("sin proyecto llamado \(args[index + 1]) en \(url.path)\n", stderr)
                return 1
            }
            registry.setAutoRestart(id: record.id, to: args[index + 2] == "on")
        }
        if args.contains("--pin") || args.contains("--unpin") || args.contains("--observe") {
            let env = PortEnvironment.live()
            guard let rows = try? LivePorts.rows(env: env) else {
                return 1
            }
            if args.contains("--observe") {
                registry.observe(rows: rows)
            }
            for (flag, pin) in [("--pin", true), ("--unpin", false)] {
                guard let index = args.firstIndex(of: flag), index + 1 < args.count, let port = UInt16(args[index + 1]) else {
                    continue
                }
                guard let row = rows.first(where: { $0.ports.contains(port) }) else {
                    fputs("nada escucha en :\(port)\n", stderr)
                    return 1
                }
                if pin {
                    guard let request = row.pinRequest else {
                        fputs(":\(port) no es un Dev con comando y carpeta\n", stderr)
                        return 1
                    }
                    registry.pin(request)
                } else if let record = row.record(in: registry.records) {
                    registry.unpin(id: record.id)
                }
            }
        }
        print("archivo: \(url.path)")
        for record in registry.records {
            print(
                "\(record.pinned ? "FIJADO " : "       ")\(record.source.rawValue.padding(toLength: 9, withPad: " ", startingAt: 0))" +
                    "\(record.name) :\(record.expectedPorts.map(String.init).joined(separator: ",")) " +
                    "cmd=\(PortFormat.truncate(record.commandLine, to: 60)) cwd=\(record.cwd) env=\(record.env)" +
                    (record.observedCommand.map { " observado=\(PortFormat.truncate($0, to: 40))" } ?? "") +
                    (record.openURL.map { " url=\($0)" } ?? "")
            )
        }
        print("\(registry.records.count) registros")
        return 0
    }

    /// Contenedores con puertos publicados, leídos del socket de Docker; `--socket` apunta a otro.
    private static func docker(_ args: [String]) -> Int32 {
        var override: String?
        if let index = args.firstIndex(of: "--socket"), index + 1 < args.count {
            override = args[index + 1]
        }
        guard let path = DockerPorts.socketPath(override: override) else {
            print("docker: ningún socket en \(DockerPorts.socketCandidates.joined(separator: ", "))")
            return 1
        }
        guard let containers = DockerPorts.fetch(socket: path) else {
            print("docker: el socket \(path) no respondió /containers/json")
            return 1
        }
        print("docker: \(containers.count) contenedores vía \(path)")
        for container in containers {
            print(
                "\(container.id)  \(container.name)  \(container.image)  puertos=\(container.ports.map(String.init).joined(separator: ","))  " +
                    "compose=\(container.composeProject ?? "-")/\(container.composeService ?? "-")  dir=\(container.composeWorkingDir ?? "-")"
            )
        }
        return 0
    }

    /// `--ports-kill <puerto> [--dry-run] [--force] [--yes]`: lo mismo que Matar del menú, sin la UI.
    /// Sin Docker: no consulta su socket, y un dueño que pide confirmación exige `--yes`.
    private static func kill(_ args: [String]) -> Int32 {
        guard let text = args.first, let port = UInt16(text) else {
            fputs("uso: --ports-kill <puerto> [--dry-run] [--force] [--yes]\n", stderr)
            return 2
        }
        let dryRun = args.contains("--dry-run")
        let env = PortEnvironment.live()
        guard let snapshot = try? LivePortSource().snapshot() else {
            return 1
        }
        let rows = PortModel.rows(snapshot: snapshot, containers: [], env: env)
        guard let row = rows.first(where: { $0.ports.contains(port) }) else {
            print("nada escucha en :\(port)")
            return 1
        }
        print("fila: \(PortMenuBuilder.plain(PortMenuBuilder.label(for: row)))")
        let reasons = PortKillPolicy.confirmation(
            for: row, myUID: getuid(), keepAlivePaths: LaunchdKeepAlive.load(home: env.home)
        )
        if !reasons.isEmpty {
            print("pide confirmación: " + reasons.joined(separator: "; "))
        }
        let table = LiveProcessTable()
        let managedFile = value("--file", in: args).map { PortRegistry(url: URL(fileURLWithPath: $0)) }
        let plan = PortKill.plan(row: row, table: table, managed: Set((managedFile?.records ?? []).compactMap { $0.managed }))
        if dryRun {
            PortKill.describe(plan, table: table).forEach { print($0) }
            return plan.mode == .refused ? 4 : 0
        }
        if !reasons.isEmpty && !args.contains("--yes") {
            print("no se envió nada: repite con --yes para confirmar")
            return 3
        }
        print("modo: \(plan.mode.rawValue) · \(plan.reason)")
        // Con --file se imita al menú: un cierre manual suelta la adopción y cancela el auto-relanzado.
        if let file = value("--file", in: args) {
            let registry = PortRegistry(url: URL(fileURLWithPath: file))
            if let record = row.record(in: registry.records) {
                registry.clearManaged(id: record.id)
                print("cierre manual: \(record.name) deja de estar adoptado")
            }
        }
        let term = PortKill.signal(SIGTERM, plan: plan, table: table)
        (term.sent + term.skipped + term.failed).forEach { print($0) }
        if plan.mode == .refused || !term.failed.isEmpty {
            return 4
        }
        if PortKill.waitForClose(plan: plan, table: table) {
            print(":\(port) cerrado")
            return 0
        }
        print(":\(port) sigue abierto tras \(Int(PortKill.termGrace)) s: Forzar (SIGKILL) disponible")
        guard args.contains("--force") else {
            return 5
        }
        let force = PortKill.signal(SIGKILL, plan: plan, table: table)
        (force.sent + force.skipped + force.failed).forEach { print($0) }
        let closed = PortKill.waitForClose(plan: plan, table: table, timeout: 2)
        print(closed ? ":\(port) cerrado tras SIGKILL" : ":\(port) sigue abierto tras SIGKILL")
        return closed ? 0 : 5
    }

    private static func value(_ flag: String, in args: [String]) -> String? {
        args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
    }

    /// `--ports-supervise --file <registro> --seconds N [--logs <dir>]`: el supervisor de fijados sin la UI.
    /// Los avisos se imprimen en vez de ir al centro de notificaciones.
    private static func supervise(_ args: [String]) -> Int32 {
        guard let file = value("--file", in: args), let seconds = value("--seconds", in: args).flatMap(Double.init) else {
            fputs("uso: --ports-supervise --file <registro.json> --seconds N [--logs <dir>]\n", stderr)
            return 2
        }
        let registry = PortRegistry(url: URL(fileURLWithPath: file))
        let logs = value("--logs", in: args) ?? PortLogs.directory(home: PortEnvironment.live().home)
        let start = Date()
        func stamp() -> String {
            String(format: "t=+%04.1fs", Date().timeIntervalSince(start))
        }
        let supervisor = PortSupervisor(
            registry: registry,
            isAlive: { LiveProcessTable().identity(pid: $0.pid) == $0 },
            launch: { record in
                do {
                    let launched = try PortLauncher.spawn(record: record, logsDirectory: logs)
                    registry.markLaunched(id: record.id, identity: launched.identity)
                    print("\(stamp()) RELANZADO \(record.name) pid=\(launched.identity.pid)")
                    return true
                } catch {
                    print("\(stamp()) NO SE PUDO LANZAR \(record.name): \(error)")
                    return false
                }
            },
            notify: { print("\(stamp()) AVISO: \($0) | \($1)\($2 != nil ? " [Ver log]" : "")") },
            log: { print("\(stamp()) \($0)") }
        )
        let env = PortEnvironment.live()
        var rows: [PortRow] = []
        var lastScan = Date.distantPast
        while Date().timeIntervalSince(start) < seconds {
            if Date().timeIntervalSince(lastScan) >= 2, let snapshot = try? LivePortSource().snapshot() {
                rows = PortModel.rows(snapshot: snapshot, containers: [], env: env)
                lastScan = Date()
            }
            supervisor.tick(rows: rows, scannedAt: lastScan)
            fflush(stdout)
            Thread.sleep(forTimeInterval: 0.25)
        }
        for record in registry.records where record.pinned {
            print("estado final \(record.name): \(String(describing: supervisor.statuses()[record.id]))")
        }
        return 0
    }

    /// `--ports-launch --file <registro> --cwd <carpeta> --cmd <comando> [--port N] [--logs <dir>] [--hold S]`.
    /// Lanza como lo hace Lanzar del menú y espera el puerto; `--hold` mantiene vivo al lanzador.
    private static func launch(_ args: [String]) -> Int32 {
        guard let file = value("--file", in: args), let cwd = value("--cwd", in: args), let command = value("--cmd", in: args) else {
            fputs("uso: --ports-launch --file <registro.json> --cwd <carpeta> --cmd <comando> [--port N] [--name X] [--logs <dir>] [--hold S]\n", stderr)
            return 2
        }
        let ports = args.enumerated().compactMap { $0.element == "--port" && $0.offset + 1 < args.count ? UInt16(args[$0.offset + 1]) : nil }
        let registry = PortRegistry(url: URL(fileURLWithPath: file))
        var record = registry.register(
            PinRequest(name: value("--name", in: args) ?? (cwd as NSString).lastPathComponent, cwd: cwd, commandLine: command, ports: ports, env: [:]),
            source: .wrapper
        )
        if let mode = value("--shell-mode", in: args), mode == "interactive" {
            record.shellMode = .interactive
        }
        let logs = value("--logs", in: args) ?? PortLogs.directory(home: PortEnvironment.live().home)
        do {
            let launched = try PortLauncher.spawn(record: record, logsDirectory: logs)
            registry.markLaunched(id: record.id, identity: launched.identity)
            print("lanzado pid=\(launched.identity.pid) pgid=\(launched.identity.pid) inicio=\(launched.identity.startMicros) log=\(launched.log)")
            let outcome = PortLauncher.awaitStart(launched, expectedPorts: record.expectedPorts)
            print(PortLauncher.describe(outcome, record: record))
            if let hold = value("--hold", in: args).flatMap(Double.init) {
                print("manteniendo al lanzador vivo \(hold) s (pid \(getpid()))")
                fflush(stdout)
                Thread.sleep(forTimeInterval: hold)
            }
            return outcome == .exited || outcome == .timeout ? 1 : 0
        } catch {
            print("no se pudo lanzar: \(error)")
            return 1
        }
    }

    /// `--ports-restart <puerto> --file <registro> [--logs <dir>] [--yes] [--adopt]`: Reiniciar del menú, sin UI ni Docker.
    private static func restart(_ args: [String]) -> Int32 {
        guard let text = args.first, let port = UInt16(text), let file = value("--file", in: args) else {
            fputs("uso: --ports-restart <puerto> --file <registro.json> [--logs <dir>] [--yes] [--adopt]\n", stderr)
            return 2
        }
        let env = PortEnvironment.live()
        guard let snapshot = try? LivePortSource().snapshot() else {
            return 1
        }
        let rows = PortModel.rows(snapshot: snapshot, containers: [], env: env)
        let registry = PortRegistry(url: URL(fileURLWithPath: file))
        guard let row = rows.first(where: { $0.ports.contains(port) }) else {
            print("nada escucha en :\(port)")
            return 1
        }
        let adopt = args.contains("--adopt")
        var found = row.record(in: registry.records)
        if found == nil, adopt, let request = row.pinRequest {
            found = registry.register(request, source: .inferred)
        }
        guard var record = found else {
            print("la fila de :\(port) no está en el registro \(file)")
            return 3
        }
        if record.expectedPorts.isEmpty {
            record.expectedPorts = row.ports
        }
        let reasons = PortKillPolicy.confirmation(for: row, myUID: getuid(), keepAlivePaths: LaunchdKeepAlive.load(home: env.home))
        if !reasons.isEmpty && !args.contains("--yes") {
            print("pide confirmación: " + reasons.joined(separator: "; ") + ". Repite con --yes")
            return 3
        }
        guard row.isManaged(by: record) || adopt else {
            print("lo lanzó una terminal ajena, no la app: Relanzar en segundo plano es --adopt (confirma)")
            return 3
        }
        let logs = value("--logs", in: args) ?? PortLogs.directory(home: env.home)
        switch PortLauncher.restart(row: row, record: record, managed: Set(registry.records.compactMap { $0.managed }), logsDirectory: logs) {
        case .restarted(let launched):
            registry.markLaunched(id: record.id, identity: launched.identity)
            print("reiniciado pid=\(launched.identity.pid) log=\(launched.log)")
            let outcome = PortLauncher.awaitStart(launched, expectedPorts: record.expectedPorts)
            print(PortLauncher.describe(outcome, record: record))
            return outcome == .exited || outcome == .timeout ? 1 : 0
        case .stillOpen:
            print(":\(port) sigue abierto tras SIGTERM: Forzar (SIGKILL) disponible")
            return 5
        case .refused(let reason), .failed(let reason):
            print("no se reinició: \(reason)")
            return 4
        }
    }

    /// Dibuja el menú como texto desde un fixture JSON, o desde la máquina real con `--live`.
    private static func render(_ args: [String]) -> Int32 {
        do {
            let rows: [PortRow]
            let env: PortEnvironment
            if args.first == "--live" {
                env = PortEnvironment.live()
                rows = try LivePorts.rows(env: env)
            } else if let path = args.first {
                let fixture = try PortFixture.load(URL(fileURLWithPath: path))
                env = PortEnvironment(fixture: fixture)
                rows = PortModel.rows(snapshot: fixture.snapshot, containers: fixture.containers, env: env)
            } else {
                fputs("uso: --ports-render <fixture.json> | --live\n", stderr)
                return 2
            }
            let probes = args.contains("--probe") ? PortProbe.probeAll(rows, cache: ProbeCache()) : [:]
            print(PortMenuBuilder.text(of: PortMenuBuilder.build(rows: rows, probes: probes, env: env)))
            return 0
        } catch {
            fputs("render error: \(error)\n", stderr)
            return 1
        }
    }

    /// Pares (pid, puerto) únicos del snapshot, ya sin duplicados IPv4/IPv6.
    static func pairs(of snapshot: PortSnapshot) -> Set<String> {
        Set(snapshot.listeners.map { "\($0.identity.pid):\($0.port)" })
    }

    /// Pares (pid, puerto) que reporta `lsof -F pn`; `n` puede ser `*:3000` o `[::1]:3000`.
    static func lsofPairs() -> Set<String>? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-iTCP", "-sTCP:LISTEN", "-F", "pn"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        var pairs = Set<String>()
        var pid = ""
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            if line.hasPrefix("p") {
                pid = String(line.dropFirst())
            } else if line.hasPrefix("n"), let colon = line.lastIndex(of: ":") {
                pairs.insert("\(pid):\(line[line.index(after: colon)...])")
            }
        }
        return pairs
    }

    /// Compara el escáner con lsof; reintenta una vez porque un proceso puede nacer entre ambos.
    private static func lsofDiff() -> Int32 {
        var onlyScanner = Set<String>()
        var onlyLsof = Set<String>()
        var scannerCount = 0
        for attempt in 0..<2 {
            guard let snapshot = try? LivePortSource().snapshot(), let lsof = lsofPairs() else {
                fputs("no se pudo obtener uno de los dos lados\n", stderr)
                return 2
            }
            let scanner = pairs(of: snapshot)
            scannerCount = scanner.count
            onlyScanner = scanner.subtracting(lsof)
            onlyLsof = lsof.subtracting(scanner)
            if onlyScanner.isEmpty && onlyLsof.isEmpty {
                print("lsof-diff: 0 diferencias, \(scannerCount) pares (pid:puerto)")
                return 0
            }
            if attempt == 0 {
                usleep(300_000)
            }
        }
        print("lsof-diff: \(onlyScanner.count + onlyLsof.count) diferencias")
        for pair in onlyScanner.sorted() { print("  solo escáner: \(pair)") }
        for pair in onlyLsof.sorted() { print("  solo lsof:    \(pair)") }
        return 1
    }
}
