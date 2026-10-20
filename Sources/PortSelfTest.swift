import Foundation

/// Resumen estable de una fila: lo que los fixtures `*.expected.json` fijan.
struct PortRowSummary: Codable, Equatable {
    var ports: [UInt16]
    var pids: [Int32]
    var name: String
    var category: PortCategory
    var exposure: PortExposure
    var project: String?
    var command: String
    var multiplicity: Int
    var orphan: Bool
    var brew: String?
    var container: String?
    var uptime: String

    init(row: PortRow, now: TimeInterval) {
        ports = row.ports
        pids = row.identities.map { $0.pid }
        name = row.container?.name ?? row.processName
        category = row.category
        exposure = row.exposure
        project = row.project?.name
        command = row.commandLine
        multiplicity = row.multiplicity
        orphan = row.isOrphan
        brew = row.brewFormula
        container = row.container?.name
        uptime = PortFormat.uptime(now - (row.startedAt ?? now))
    }
}

/// `--ports-selftest`: normalizador, filtro de env y fixtures de `fixtures/ports/`.
enum PortSelfTest {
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

    private static func encode<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "?"
    }

    static func run(directory: String) -> Int32 {
        passed = 0
        failed = 0
        normalizer()
        envFilter()
        formats()
        fixtures(directory: directory)
        probeFixtures(directory: directory + "/probe")
        probeInMenu(directory: directory)
        registry(directory: directory)
        dockerParsing(directory: directory + "/docker")
        killing(directory: directory)
        print("selftest: \(passed) ok, \(failed) fallas")
        return failed == 0 ? 0 : 1
    }

    private static func normalizer() {
        let cases: [(argv: [String], expected: String)] = [
            (["node", "/opt/homebrew/lib/node_modules/npm/bin/npm-cli.js", "run", "dev"], "npm run dev"),
            (["node", "/usr/local/lib/node_modules/pnpm/bin/pnpm.cjs", "dev"], "pnpm dev"),
            (["node", "/x/yarn/bin/yarn.js", "start"], "yarn start"),
            (["node", "/x/npm/bin/npx-cli.js", "vite"], "npx vite"),
            (["bun", "/x/bunx", "next", "dev"], "bunx next dev"),
            (["node", "server.js"], "node server.js"),
            (["/opt/homebrew/bin/python3", "-m", "http.server", "8765"], "python3 -m http.server 8765"),
            (["/opt/homebrew/Cellar/python@3.14/3.14.7/Frameworks/Python.framework/Versions/3.14/Resources/Python.app/Contents/MacOS/Python", "-m", "http.server", "8765"], "python3 -m http.server 8765"),
            (["-zsh"], "zsh"),
            (["node", "render.mjs", "a b", "it's"], "node render.mjs 'a b' 'it'\\''s'"),
            ([], "")
        ]
        for item in cases {
            let got = PortCommandNormalizer.normalize(argv: item.argv)
            check("normalizador \(item.expected)", got == item.expected, "obtuvo '\(got)'")
        }
    }

    private static func envFilter() {
        let env = [
            "PORT": "3000", "NODE_ENV": "development", "VIRTUAL_ENV": "/x/.venv",
            "API_TOKEN": "s", "PORT_SECRET": "s", "NODE_ENV_KEY": "s", "Cookie": "s",
            "HOME": "/Users/t", "PATH": "/bin", "AUTH_PORT": "9"
        ]
        let filtered = PortEnvFilter.filter(env)
        check("env conserva la lista blanca", filtered == ["PORT": "3000", "NODE_ENV": "development", "VIRTUAL_ENV": "/x/.venv"], "\(filtered)")
        check("env la lista negra gana", PortEnvFilter.isDenied("RAILS_PASSWORD") && !PortEnvFilter.isDenied("PORT"))
        // Una lista blanca ampliada con un nombre sensible no lo deja pasar.
        let widened = PortEnvFilter.filter(
            ["API_KEY": "s", "PORT": "1", "DB_PASSWORD": "s"],
            allowed: PortEnvFilter.allowed.union(["API_KEY", "DB_PASSWORD"])
        )
        check("env blanca ampliada no filtra secretos", widened == ["PORT": "1"], "\(widened)")
        check("env descarta lo que no está en la blanca", filtered["HOME"] == nil && filtered["PATH"] == nil)
    }

    private static func formats() {
        check("uptime días", PortFormat.uptime(6 * 86_400 + 20 * 3_600) == "6 d 20 h")
        check("uptime horas", PortFormat.uptime(7_500) == "2 h 5 min")
        check("uptime segundos", PortFormat.uptime(35) == "35 s")
        check("loopback", PortModel.isLoopback("127.0.0.1") && PortModel.isLoopback("::1"))
        check("lan", !PortModel.isLoopback("0.0.0.0") && !PortModel.isLoopback("::") && !PortModel.isLoopback("192.168.1.5"))
    }

    /// `probe/<caso>.http` es la respuesta cruda; `<caso>.expected.json`, lo que `ProbeParser` debe sacar.
    private static func probeFixtures(directory: String) {
        let url = URL(fileURLWithPath: directory)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [])
            .filter { $0.hasSuffix(".http") }
            .sorted()
        check("fixtures de sonda en \(directory)", !names.isEmpty)
        for name in names {
            let base = String(name.dropLast(".http".count))
            do {
                let raw = try Data(contentsOf: url.appendingPathComponent(name))
                let expected = try JSONDecoder().decode(
                    ProbeResult.self,
                    from: Data(contentsOf: url.appendingPathComponent(base + ".expected.json"))
                )
                let got = ProbeParser.parse(raw)
                check("sonda \(base)", got == expected, "\n--- obtuvo\n\(encode(got))\n--- esperaba\n\(encode(expected))")
            } catch {
                check("sonda \(base)", false, "\(error)")
            }
        }
    }

    /// Lo que la sonda cambia en el menú: título, framework, esquema y qué se ofrece abrir.
    private static func probeInMenu(directory: String) {
        let base = URL(fileURLWithPath: directory)
        guard let web = try? PortFixture.load(base.appendingPathComponent("npm-worker.json")),
              let kinds = try? PortFixture.load(base.appendingPathComponent("orphan-and-kinds.json")) else {
            check("fixtures para la sonda en el menú", false)
            return
        }
        let webEnv = PortEnvironment(fixture: web)
        let webRows = PortModel.rows(snapshot: web.snapshot, containers: [], env: webEnv)
        func text(_ result: ProbeResult) -> String {
            PortMenuBuilder.text(of: PortMenuBuilder.build(rows: webRows, probes: [webRows[0].id: result], env: webEnv))
        }
        let vite = text(ProbeResult(kind: .http, status: 200, statusText: "OK", title: "CuotaIA web", framework: "Vite"))
        check("menú con sonda http: título y framework", vite.contains("app · Vite ×2 «CuotaIA web»") && vite.contains("Framework: Vite"), vite)
        check("menú con sonda http: Abrir http", vite.contains("> Abrir  http://localhost:5173"))
        let tls = text(ProbeResult(kind: .tls))
        check("menú con sonda tls: Abrir https", tls.contains("> Abrir  https://localhost:5173"), tls)
        let ssh = text(ProbeResult(kind: .banner, banner: "SSH-2.0-OpenSSH_9.8"))
        check("menú con banner: sin Abrir, con Copiar dirección", !ssh.contains("Abrir") && ssh.contains("Copiar dirección") && ssh.contains("Banner: SSH-2.0"), ssh)
        let silent = text(ProbeResult(kind: .silent))
        check("menú con sonda muda: sin Abrir", !silent.contains("Abrir"), silent)

        let kindRows = PortModel.rows(snapshot: kinds.snapshot, containers: [], env: PortEnvironment(fixture: kinds))
        let postgres = kindRows.first { $0.brewFormula != nil }
        check("la DB por nombre no se sondea", postgres.map { PortProbe.probe(row: $0).kind == .skipped } ?? false)
        let helper = kindRows.first { $0.category == .app }
        check("Apps no entran a la sonda", helper.map { !PortProbe.shouldProbe($0) } ?? false)
    }

    private final class Clock {
        var date = Date(timeIntervalSince1970: 1_800_000_000)
    }

    /// Registro: merge por cwd + comando, expiración, Fijar, filtro de env, escritura y archivo ilegible.
    private static func registry(directory: String) {
        let base = URL(fileURLWithPath: directory)
        guard let fixture = try? PortFixture.load(base.appendingPathComponent("npm-worker.json")) else {
            check("fixture para el registro", false)
            return
        }
        let env = PortEnvironment(fixture: fixture)
        let rows = PortModel.rows(snapshot: fixture.snapshot, containers: [], env: env)
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ports-selftest-\(getpid())")
        try? FileManager.default.removeItem(at: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("proyectos.json")
        let clock = Clock()
        let registry = PortRegistry(url: file, now: { clock.date })

        registry.observe(rows: rows)
        check("registro: un escaneo crea un inferido", registry.records.count == 1
              && registry.records[0].source == .inferred && !registry.records[0].pinned
              && registry.records[0].commandLine == "npm run dev" && registry.records[0].expectedPorts == [5173],
              "\(registry.records)")

        var second = rows[0]
        second.ports = [5174]
        registry.observe(rows: [second])
        check("registro: mismo cwd + comando suma puertos sin duplicar", registry.records.count == 1
              && registry.records[0].expectedPorts == [5173, 5174], "\(registry.records)")

        var other = rows[0]
        other.commandLine = "npm run storybook"
        registry.observe(rows: [other])
        check("registro: otro comando es otro registro", registry.records.count == 2)

        var dirtyEnv = rows[0]
        dirtyEnv.commandLine = "npm run secrets"
        dirtyEnv.launcher?.env = ["PORT": "4000", "API_TOKEN": "hunter2", "HOME": "/Users/t"]
        registry.observe(rows: [dirtyEnv])
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        let saved = registry.records.first { $0.commandLine == "npm run secrets" }
        check("registro: el env guardado pasa por el filtro", saved?.env == ["PORT": "4000"]
              && !text.contains("hunter2") && !text.contains("API_TOKEN"), "\(saved?.env ?? [:])")

        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        check("registro: archivo con permisos 0600", (attributes?[.posixPermissions] as? Int) == 0o600, "\(String(describing: attributes?[.posixPermissions]))")
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.filter { $0 != "proyectos.json" && $0 != "proyectos.json.lock" } ?? ["?"]
        check("registro: la escritura atómica no deja temporales", leftovers.isEmpty, "\(leftovers)")
        check("registro: schemaVersion 1", text.contains("\"schemaVersion\" : 1"))
        check("registro: recarga lo guardado", PortRegistry(url: file, now: { clock.date }).records == registry.records)

        let before = (try? Data(contentsOf: file)) ?? Data()
        clock.date.addTimeInterval(300)
        registry.observe(rows: rows)
        check("registro: no reescribe el disco en cada escaneo", ((try? Data(contentsOf: file)) ?? Data()) == before)

        registry.pin(rows[0].pinRequest!)
        let pinned = registry.records.first { $0.commandLine == "npm run dev" }
        check("registro: Fijar marca el existente", pinned?.pinned == true && pinned?.source == .pinned && registry.records.count == 3, "\(registry.records.count)")

        let spec = PortMenuBuilder.build(rows: rows, records: registry.records, env: env)
        let live = PortMenuBuilder.text(of: spec)
        check("menú: fijado vivo muestra FIJADO y Desfijar, no Fijar", live.contains("[FIJADO]") && live.contains("Desfijar proyecto") && !live.contains("Fijar proyecto"), live)
        let unpinnedText = PortMenuBuilder.text(of: PortMenuBuilder.build(rows: rows, records: [], env: env))
        check("menú: Dev sin fijar ofrece Fijar proyecto", unpinnedText.contains("> Fijar proyecto") && !unpinnedText.contains("FIJADO"), unpinnedText)
        let down = PortMenuBuilder.build(rows: [], records: registry.records, env: env)
        let downText = PortMenuBuilder.text(of: down)
        check("menú: fijado caído se ve detenido con aviso y enciende el punto", downText.contains("○ app :5173 :5174 detenido [FIJADO]")
              && downText.contains("Fijado caído: esperaba :5173, 5174") && down.alert && down.devCount == 0, downText)
        check("menú: fijado caído no ofrece Lanzar ni acciones de proceso", !downText.contains("Lanzar") && !downText.contains("Matar") && !downText.contains("Reiniciar"))

        clock.date.addTimeInterval(31 * 86_400)
        registry.observe(rows: [])
        check("registro: a los 30 días caen los inferidos y el fijado se queda",
              registry.records.count == 1 && registry.records[0].pinned, "\(registry.records.map { $0.commandLine })")
        check("registro: expiración persistida", PortRegistry(url: file, now: { clock.date }).records.count == 1)

        if let remaining = registry.records.first {
            registry.unpin(id: remaining.id)
        }
        check("registro: Desfijar lo devuelve a inferido", registry.records.first.map { !$0.pinned && $0.source == .inferred } ?? false)

        try? Data("{no es json".utf8).write(to: file)
        let broken = PortRegistry(url: file, now: { clock.date })
        let aside = (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.filter { $0.hasPrefix("proyectos.json.ilegible") } ?? []
        check("registro: un archivo ilegible se aparta y se parte de vacío", broken.records.isEmpty && aside.count == 1, "\(aside)")

        let future = "{\"schemaVersion\": 99, \"projects\": []}"
        try? Data(future.utf8).write(to: file)
        _ = PortRegistry(url: file, now: { clock.date })
        let kept = (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.filter { $0.hasPrefix("proyectos.json.ilegible") } ?? []
        check("registro: una versión más nueva no se pisa", !FileManager.default.fileExists(atPath: file.path) && kept.count == 2, "\(kept)")
    }

    /// `/containers/json` real a contenedores, por Content-Length, por chunked y con error del daemon.
    private static func dockerParsing(directory: String) {
        let base = URL(fileURLWithPath: directory)
        func load(_ name: String) -> Data? {
            try? Data(contentsOf: base.appendingPathComponent(name))
        }
        guard let json = load("containers.json"), let expectedData = load("containers.expected.json"),
              let expected = try? JSONDecoder().decode([DockerContainer].self, from: expectedData) else {
            check("fixtures de Docker en \(directory)", false)
            return
        }
        let parsed = DockerPorts.parseContainers(json)
        check("docker: parsea contenedores, puertos tcp publicados y labels de compose", parsed == expected, "\(String(describing: parsed))")
        let plain = load("response-content-length.http").flatMap(DockerPorts.httpBody).flatMap(DockerPorts.parseContainers)
        check("docker: respuesta con Content-Length", plain == expected)
        let chunked = load("response-chunked.http").flatMap(DockerPorts.httpBody).flatMap(DockerPorts.parseContainers)
        check("docker: respuesta chunked", chunked == expected)
        check("docker: un 500 del daemon no es una lista vacía", load("response-500.http").flatMap(DockerPorts.httpBody) == nil)
        check("docker: JSON que no es una lista se rechaza", DockerPorts.parseContainers(Data("{\"message\":\"x\"}".utf8)) == nil)
    }

    private static func fixtures(directory: String) {
        let url = URL(fileURLWithPath: directory)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [])
            .filter { $0.hasSuffix(".json") && !$0.hasSuffix(".expected.json") }
            .sorted()
        check("fixtures encontrados en \(directory)", !names.isEmpty)
        for name in names {
            let base = String(name.dropLast(".json".count))
            do {
                let fixture = try PortFixture.load(url.appendingPathComponent(name))
                let rows = PortModel.rows(
                    snapshot: fixture.snapshot,
                    containers: fixture.containers,
                    env: PortEnvironment(fixture: fixture)
                )
                let got = rows.map { PortRowSummary(row: $0, now: fixture.now) }
                let expectedURL = url.appendingPathComponent(base + ".expected.json")
                let expected = try JSONDecoder().decode(
                    [PortRowSummary].self, from: Data(contentsOf: expectedURL)
                )
                check("fixture \(base)", got == expected, "\n--- obtuvo\n\(encode(got))\n--- esperaba\n\(encode(expected))")

                let renderURL = url.appendingPathComponent(base + ".render.txt")
                if let golden = try? String(contentsOf: renderURL, encoding: .utf8) {
                    let env = PortEnvironment(fixture: fixture)
                    let text = PortMenuBuilder.text(of: PortMenuBuilder.build(rows: rows, env: env, context: PortActionContext(myUID: 501))) + "\n"
                    check("menú \(base)", text == golden, "\n--- obtuvo\n\(text)--- esperaba\n\(golden)")
                }
            } catch {
                check("fixture \(base)", false, "\(error)")
            }
        }
    }
}
