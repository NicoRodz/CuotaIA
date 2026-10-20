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
            print(PortsMenuController().menuOutline(wait: 2))
            return 0
        case "--ports-probe":
            return probe(Array(args.dropFirst()))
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
        let rows = (try? LivePortSource().snapshot()).map {
            PortModel.rows(snapshot: $0, containers: [], env: env)
        } ?? []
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

    /// Dibuja el menú como texto desde un fixture JSON, o desde la máquina real con `--live`.
    private static func render(_ args: [String]) -> Int32 {
        do {
            let rows: [PortRow]
            let env: PortEnvironment
            if args.first == "--live" {
                env = PortEnvironment.live()
                rows = PortModel.rows(snapshot: try LivePortSource().snapshot(), containers: [], env: env)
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
