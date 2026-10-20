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

    private static func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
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
                    let text = PortMenuBuilder.text(of: PortMenuBuilder.build(rows: rows, env: env)) + "\n"
                    check("menú \(base)", text == golden, "\n--- obtuvo\n\(text)--- esperaba\n\(golden)")
                }
            } catch {
                check("fixture \(base)", false, "\(error)")
            }
        }
    }
}
