import Foundation

/// Contenedor Docker con puertos publicados en el host.
struct DockerContainer: Codable, Equatable {
    var id: String
    var name: String
    var image: String
    var ports: [UInt16]
    var composeProject: String?
    var composeService: String?
    /// Directorio desde el que se hizo `docker compose up`.
    var composeWorkingDir: String?
}

/// Un snapshot más el contexto que la lógica pura necesita; es el formato de los fixtures.
struct PortFixture: Codable {
    var home: String
    var now: TimeInterval
    /// Rutas que "existen" para la búsqueda de marcadores de proyecto y plists de brew.
    var existingPaths: [String]
    /// Contenido de archivos que la lógica lee (el `package.json` de un runner), por ruta.
    var files: [String: String]?
    var containers: [DockerContainer]
    var snapshot: PortSnapshot

    static func load(_ url: URL) throws -> PortFixture {
        try JSONDecoder().decode(PortFixture.self, from: Data(contentsOf: url))
    }
}

/// Lee un fixture JSON como si fuera una máquina.
struct FixturePortSource: PortSource {
    let url: URL

    func snapshot() throws -> PortSnapshot {
        try PortFixture.load(url).snapshot
    }
}

/// Lo que la lógica necesita saber de la máquina, inyectable para los fixtures.
struct PortEnvironment {
    var home: String
    var now: TimeInterval
    var exists: (String) -> Bool
    var read: (String) -> Data? = { _ in nil }

    static func live() -> PortEnvironment {
        PortEnvironment(
            home: FileManager.default.homeDirectoryForCurrentUser.path,
            now: Date().timeIntervalSince1970,
            exists: { FileManager.default.fileExists(atPath: $0) },
            read: { FileManager.default.contents(atPath: $0) }
        )
    }

    init(home: String, now: TimeInterval, exists: @escaping (String) -> Bool, read: @escaping (String) -> Data? = { _ in nil }) {
        self.home = home
        self.now = now
        self.exists = exists
        self.read = read
    }

    init(fixture: PortFixture) {
        let paths = Set(fixture.existingPaths)
        let files = fixture.files ?? [:]
        self.init(home: fixture.home, now: fixture.now, exists: { paths.contains($0) }, read: { files[$0].map { Data($0.utf8) } })
    }
}

enum PortCategory: String, Codable, CaseIterable {
    case dev, service, app, system
}

enum PortExposure: String, Codable {
    case local, lan
}

struct PortProject: Codable, Equatable {
    var name: String
    var root: String
    /// Archivo que marcó la raíz (`package.json`, `.git`…) o `docker compose`.
    var marker: String
}

/// Una fila del menú: uno o varios puertos que pertenecen a lo mismo.
struct PortRow {
    /// Estable entre escaneos mientras el proceso o el contenedor sigan vivos.
    var id: String
    var ports: [UInt16]
    /// Dueños del puerto: más de uno si son workers que comparten el socket.
    var identities: [ProcIdentity]
    var category: PortCategory
    var exposure: PortExposure
    /// Direcciones de bind sin duplicar IPv4/IPv6.
    var addresses: [String]
    /// Proceso que representa la fila: el de menor pid de los dueños.
    var process: PortProcess?
    var launcher: PortProcess?
    var project: PortProject?
    var container: DockerContainer?
    /// Nombre de la formula si es un servicio de brew (`postgresql@16`).
    var brewFormula: String?
    /// Padre launchd y sin terminal: lo lanzó una terminal que ya murió.
    var isOrphan: Bool
    /// `npm run dev`, no `node …/npm-cli.js run dev`; del launcher si existe.
    var commandLine: String
    var cwd: String?
    var startedAt: TimeInterval?

    /// El «×N» de la fila: puertos de un contenedor o workers de un mismo puerto.
    var multiplicity: Int {
        container != nil ? ports.count : identities.count
    }

    var primaryPort: UInt16 {
        ports.first ?? 0
    }

    var processName: String {
        process?.name ?? container?.name ?? "?"
    }
}

/// Convierte un argv crudo en el comando que Nico escribiría.
enum PortCommandNormalizer {
    private static let runners: [String: String] = [
        "npm": "npm", "npm-cli": "npm", "npx": "npx", "npx-cli": "npx", "pnpm": "pnpm",
        "pnpx": "pnpx", "yarn": "yarn", "bun": "bun", "bunx": "bunx"
    ]
    private static let runtimes: Set<String> = ["node", "nodejs", "bun", "deno"]

    static func normalize(argv: [String]) -> String {
        guard var first = argv.first else {
            return ""
        }
        var rest = Array(argv.dropFirst())
        let firstName = baseName(first)
        // `node …/npm-cli.js run dev` → `npm run dev`.
        if runtimes.contains(firstName.lowercased()), let script = rest.first,
           let runner = runners[stripExtension(baseName(script)).lowercased()] {
            first = runner
            rest.removeFirst()
        } else if first.hasSuffix("/Resources/Python.app/Contents/MacOS/Python") {
            // `python3` reaparece como el binario de Python.app tras un re-exec; así se escribe y se relanza.
            first = "python3"
        } else if first.hasPrefix("/"), !first.contains(".app/") {
            first = firstName
        } else if first.hasPrefix("-") {
            first.removeFirst()
        }
        return PortRedaction.redact(([first] + rest).map(quote).joined(separator: " "))
    }

    private static func baseName(_ path: String) -> String {
        (path as NSString).lastPathComponent
    }

    private static func stripExtension(_ name: String) -> String {
        (name as NSString).deletingPathExtension
    }

    /// Quoting POSIX mínimo: comillas simples solo si el token lo necesita.
    static func quote(_ token: String) -> String {
        if token.isEmpty {
            return "''"
        }
        let safe = CharacterSet(
            charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-+=.,:/@%~"
        )
        if token.unicodeScalars.allSatisfy({ safe.contains($0) }) {
            return token
        }
        return "'" + token.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Reglas puras del diseño: launcher, proyecto, categoría, dedup y agrupación.
enum PortModel {
    private static let shells: Set<String> = [
        "zsh", "bash", "sh", "fish", "dash", "ksh", "tcsh", "csh", "nu", "login", "tmux",
        "screen"
    ]
    private static let terminals: Set<String> = [
        "terminal", "iterm2", "ghostty", "wezterm-gui", "alacritty", "kitty", "warp", "hyper",
        "cursor", "windsurf", "zed", "code",
        // Agentes de código: lo que lanzan sus herramientas es suyo, no un proyecto que se pueda matar a lo grande.
        "claude", "codex", "gemini", "opencode", "aider",
        // La propia app: lo que lanza queda en sesión propia y su launcher es el proceso lanzado.
        "cuotaia"
    ]
    private static let runtimes: Set<String> = [
        "node", "nodejs", "bun", "deno", "ruby", "go", "php", "java", "cargo", "uvicorn",
        "gunicorn", "flask", "rails", "puma", "next-server", "vite"
    ]
    private static let databases: [String] = [
        "postgres", "mysqld", "mariadbd", "redis-server", "mongod", "memcached"
    ]
    private static let systemPrefixes = ["/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/"]
    private static let systemNames: Set<String> = ["ControlCenter", "rapportd"]
    private static let dockerOwners = ["com.docker.backend", "vpnkit", "orbstack"]
    private static let markers = [
        ".git", "package.json", "pyproject.toml", "Cargo.toml", "go.mod", "Gemfile",
        "compose.yaml", "Procfile"
    ]
    private static let tempRoots = ["/tmp/", "/private/tmp/", "/private/var/folders/"]

    // MARK: Launcher

    /// Nombres con los que un proceso puede presentarse: su nombre, el de su argv[0] y el de su binario.
    private static func names(of process: PortProcess) -> [String] {
        let argv0 = process.argv.first.map { ($0 as NSString).lastPathComponent } ?? ""
        let binary = process.path.map { ($0 as NSString).lastPathComponent } ?? ""
        return [process.name, argv0, binary].map { $0.hasPrefix("-") ? String($0.dropFirst()) : $0 }
    }

    /// Envoltorios conocidos por los que se sube hacia el launcher: runners de paquetes, `make` y los
    /// gestores de Procfile (bench corre honcho; foreman es su equivalente). `overmind` queda fuera: sus
    /// procesos cuelgan de tmux, no del suyo. Lo que no está aquí no se atraviesa nunca.
    private static let wrapperRunners: Set<String> = [
        "npm", "npx", "pnpm", "pnpx", "yarn", "bun", "bunx", "make", "bench", "honcho", "foreman"
    ]
    /// Los de paquetes solo cuentan con un `package.json` en su cwd que respalde lo que corren.
    private static let packageRunners: Set<String> = ["npm", "npx", "pnpm", "pnpx", "yarn", "bun", "bunx"]
    private static let scriptInterpreters: Set<String> = ["node", "nodejs", "deno", "ruby", "python", "python3"]

    private static func stem(_ path: String) -> String {
        var name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
        if name.hasSuffix("-cli") {
            name = String(name.dropLast(4))
        }
        return name
    }

    /// Scripts que define el `package.json` de una carpeta, o nil si no existe o no se lee.
    private static func packageScripts(in cwd: String?, env: PortEnvironment) -> Set<String>? {
        guard let cwd = cwd, let data = env.read(cwd + "/package.json"),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        return Set(((json["scripts"] as? [String: Any]) ?? [:]).keys)
    }

    /// `run <script>` con el script definido, `x`/`exec` o `npx`/`bunx` con un package.json, o el atajo
    /// `yarn dev` / `pnpm dev` / `bun dev` / `npm start` de un script definido. `bun run agent.ts` no.
    private static func runsProjectScript(_ name: String, args: [String], cwd: String?, env: PortEnvironment) -> Bool {
        let words = args.filter { !$0.hasPrefix("-") }
        let hasPackage = env.exists((cwd ?? "") + "/package.json")
        if ["npx", "pnpx", "bunx"].contains(name) {
            return hasPackage
        }
        guard let sub = words.first else {
            return false
        }
        if sub == "x" || sub == "exec" {
            return hasPackage
        }
        let scripts = packageScripts(in: cwd, env: env) ?? []
        if sub == "run" || sub == "run-script" {
            return words.dropFirst().first.map(scripts.contains) ?? false
        }
        return scripts.contains(sub)
    }

    /// Nombre del runner si el proceso es uno: por su argv[0] o por el script que corre un intérprete
    /// (`node …/npm-cli.js`, `python3 …/bin/bench`).
    static func wrapperRunner(_ process: PortProcess, env: PortEnvironment) -> String? {
        guard let first = process.argv.first else {
            return nil
        }
        let head = stem(first.hasPrefix("-") ? String(first.dropFirst()) : first)
        var name: String
        var args: [String]
        if wrapperRunners.contains(head) {
            name = head
            args = Array(process.argv.dropFirst())
        } else {
            let interpreter = head.hasPrefix("python") ? "python" : head
            guard scriptInterpreters.contains(interpreter),
                  let index = process.argv.indices.dropFirst().first(where: { !process.argv[$0].hasPrefix("-") }) else {
                return nil
            }
            name = stem(process.argv[index])
            args = Array(process.argv[(index + 1)...])
            guard wrapperRunners.contains(name) else {
                return nil
            }
        }
        if packageRunners.contains(name), !runsProjectScript(name, args: args, cwd: process.cwd, env: env) {
            return nil
        }
        return name
    }

    /// El `sh -c vite` que un runner interpone entre él y su hijo.
    static func isRunnerShell(_ process: PortProcess, parent: PortProcess?, env: PortEnvironment) -> Bool {
        guard let parent = parent, wrapperRunner(parent, env: env) != nil, process.argv.contains("-c") else {
            return false
        }
        return names(of: process).contains { shells.contains($0.lowercased()) }
    }

    /// Shell, multiplexor, terminal, editor o agente: nunca se mata su grupo.
    static func isBoundary(_ process: PortProcess) -> Bool {
        names(of: process).map { $0.lowercased() }.contains { shells.contains($0) || terminals.contains($0) }
            || process.name.hasPrefix("Code Helper")
    }

    /// Una shell de una terminal: sin `-c` y con TTY.
    static func isInteractiveShell(_ process: PortProcess) -> Bool {
        process.hasTTY && !process.argv.contains("-c") && names(of: process).contains { shells.contains($0.lowercased()) }
    }

    /// Sube solo por envoltorios conocidos (runners y su `sh -c`); cualquier otro padre, sea un IDE, un
    /// agente, un script o launchd, detiene la subida y deja como launcher al último envoltorio.
    static func launcher(of listener: PortProcess, byPid: [Int32: PortProcess], env: PortEnvironment) -> PortProcess {
        var current = listener
        var visited = Set<Int32>([listener.identity.pid])
        while let parent = byPid[current.ppid], current.ppid > 1, !visited.contains(parent.identity.pid),
              wrapperRunner(parent, env: env) != nil || isRunnerShell(parent, parent: byPid[parent.ppid], env: env) {
            visited.insert(parent.identity.pid)
            current = parent
        }
        return current
    }

    // MARK: Proyecto

    /// Marcador más cercano subiendo desde `cwd` hasta `$HOME` (sin incluirlo).
    static func project(cwd: String?, env: PortEnvironment) -> PortProject? {
        guard var directory = cwd, directory.hasPrefix(env.home + "/") else {
            return nil
        }
        while directory.count > env.home.count, directory != "/" {
            for marker in markers where env.exists(directory + "/" + marker) {
                return PortProject(
                    name: (directory as NSString).lastPathComponent,
                    root: directory,
                    marker: marker
                )
            }
            directory = (directory as NSString).deletingLastPathComponent
        }
        return nil
    }

    // MARK: Categoría

    static func isRuntime(_ process: PortProcess) -> Bool {
        let names = [process.name, process.path.map { ($0 as NSString).lastPathComponent } ?? ""]
        return names.contains {
            let lower = $0.lowercased()
            return lower.hasPrefix("python") || runtimes.contains(lower)
        }
    }

    static func isDockerOwner(_ process: PortProcess) -> Bool {
        let haystack = (process.name + " " + (process.path ?? "")).lowercased()
        return dockerOwners.contains { haystack.contains($0) }
    }

    /// Formula de brew si el binario está en `Cellar` y existe su plist `homebrew.mxcl.*`.
    static func brewFormula(of process: PortProcess, env: PortEnvironment) -> String? {
        guard process.ppid == 1, let path = process.path,
              let range = path.range(of: "/Cellar/") else {
            return nil
        }
        let formula = String(path[range.upperBound...].split(separator: "/").first ?? "")
        guard !formula.isEmpty else {
            return nil
        }
        let plist = "homebrew.mxcl.\(formula).plist"
        let candidates = [
            env.home + "/Library/LaunchAgents/" + plist, "/Library/LaunchDaemons/" + plist
        ]
        return candidates.contains(where: env.exists) ? formula : nil
    }

    static func category(
        of process: PortProcess,
        project: PortProject?,
        brewFormula: String?,
        env: PortEnvironment
    ) -> PortCategory {
        let path = process.path ?? ""
        if systemPrefixes.contains(where: { path.hasPrefix($0) }) || systemNames.contains(process.name) {
            return .system
        }
        if brewFormula != nil || isDockerOwner(process) {
            return .service
        }
        if databases.contains(where: { process.name.lowercased().hasPrefix($0) }) {
            return .service
        }
        // Code Helper y las apps de editor viven dentro de un .app y van a Apps aunque su cwd
        // caiga dentro de un proyecto.
        // Excepción: el Python.app de Python.framework es el intérprete de un `http.server`.
        if path.contains(".app/"), !(isRuntime(process) && path.contains("/Python.framework/")) {
            return .app
        }
        let cwd = process.cwd ?? ""
        let underHome = cwd.hasPrefix(env.home + "/")
        let underTemp = tempRoots.contains { cwd.hasPrefix($0) }
        if project != nil || (isRuntime(process) && (underHome || underTemp)) {
            return .dev
        }
        return .app
    }

    // MARK: Exposición

    static func isLoopback(_ address: String) -> Bool {
        address.hasPrefix("127.") || address == "::1" || address == "localhost"
    }

    // MARK: Snapshot a filas

    /// Dedup IPv4/IPv6 por (pid, puerto), agrupa workers y contenedores, y clasifica cada fila.
    static func rows(
        snapshot: PortSnapshot,
        containers: [DockerContainer],
        env: PortEnvironment
    ) -> [PortRow] {
        let byIdentity = Dictionary(
            snapshot.processes.map { ($0.identity, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let byPid = Dictionary(
            snapshot.processes.map { ($0.identity.pid, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        // (identidad, puerto) → direcciones de bind; es el dedup IPv4/IPv6.
        struct Key: Hashable {
            var identity: ProcIdentity
            var port: UInt16
        }
        var addresses: [Key: [String]] = [:]
        for listener in snapshot.listeners {
            addresses[Key(identity: listener.identity, port: listener.port), default: []]
                .append(listener.address)
        }

        // Un puerto con varios dueños es un grupo de workers; uno con dueño Docker se agrupa luego.
        var owners: [UInt16: [ProcIdentity]] = [:]
        for key in addresses.keys {
            owners[key.port, default: []].append(key.identity)
        }

        var rows: [PortRow] = []
        var containerPorts: [String: (container: DockerContainer, ports: [UInt16], owner: PortProcess)] = [:]

        for (port, identities) in owners.sorted(by: { $0.key < $1.key }) {
            let sorted = identities.sorted { $0.pid < $1.pid }
            guard let first = sorted.first, let process = byIdentity[first] else {
                continue
            }
            if isDockerOwner(process),
               let container = containers.first(where: { $0.ports.contains(port) }) {
                var entry = containerPorts[container.id] ?? (container, [], process)
                entry.ports.append(port)
                containerPorts[container.id] = entry
                continue
            }
            let bind = Array(Set(sorted.flatMap { addresses[Key(identity: $0, port: port)] ?? [] })).sorted()
            rows.append(
                row(
                    ports: [port], identities: sorted, process: process, addresses: bind,
                    container: nil, byPid: byPid, env: env
                )
            )
        }

        for (_, entry) in containerPorts {
            let bind = Array(
                Set(entry.ports.flatMap { port in
                    owners[port]?.flatMap { addresses[Key(identity: $0, port: port)] ?? [] } ?? []
                })
            ).sorted()
            var grouped = row(
                ports: entry.ports.sorted(), identities: [entry.owner.identity], process: entry.owner,
                addresses: bind, container: entry.container, byPid: byPid, env: env
            )
            grouped.id = "docker:" + entry.container.id
            rows.append(grouped)
        }

        let order: [PortCategory: Int] = [.dev: 0, .service: 1, .app: 2, .system: 3]
        rows.sort {
            (order[$0.category]!, $0.primaryPort, $0.id) < (order[$1.category]!, $1.primaryPort, $1.id)
        }
        return rows
    }

    private static func row(
        ports: [UInt16],
        identities: [ProcIdentity],
        process: PortProcess,
        addresses: [String],
        container: DockerContainer?,
        byPid: [Int32: PortProcess],
        env: PortEnvironment
    ) -> PortRow {
        let launcher = container == nil ? launcher(of: process, byPid: byPid, env: env) : process
        var project = container == nil
            ? (self.project(cwd: launcher.cwd, env: env) ?? self.project(cwd: process.cwd, env: env))
            : nil
        // El cwd de un contenedor es el de su `docker compose`; el del backend no dice nada.
        var cwd = container == nil ? (launcher.cwd ?? process.cwd) : nil
        if let container = container, let directory = container.composeWorkingDir {
            cwd = directory
            project = PortProject(
                name: container.composeProject ?? (directory as NSString).lastPathComponent,
                root: directory,
                marker: "docker compose"
            )
        }
        let formula = brewFormula(of: process, env: env)
        let category = category(of: process, project: project, brewFormula: formula, env: env)
        let command = container == nil ? PortCommandNormalizer.normalize(argv: launcher.argv) : ""
        return PortRow(
            id: "\(process.identity.pid):\(process.identity.startMicros):\(ports.first ?? 0)",
            ports: ports,
            identities: identities,
            category: category,
            exposure: addresses.contains(where: { !isLoopback($0) }) ? .lan : .local,
            addresses: addresses,
            process: process,
            launcher: launcher,
            project: project,
            container: container,
            brewFormula: formula,
            isOrphan: category == .dev && process.ppid == 1 && !process.hasTTY,
            commandLine: command,
            cwd: cwd,
            startedAt: TimeInterval(process.identity.startMicros) / 1_000_000
        )
    }
}

/// Textos compartidos por el menú y la salida de verificación.
enum PortFormat {
    /// `6 d 20 h`, `2 h 5 min`, `35 s`.
    static func uptime(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds))
        let days = total / 86_400
        let hours = (total % 86_400) / 3_600
        let minutes = (total % 3_600) / 60
        if days > 0 {
            return "\(days) d \(hours) h"
        }
        if hours > 0 {
            return "\(hours) h \(minutes) min"
        }
        if minutes > 0 {
            return "\(minutes) min"
        }
        return "\(total) s"
    }

    /// Reemplaza `$HOME` por `~` para que las rutas quepan en el menú.
    static func shortPath(_ path: String, home: String) -> String {
        path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    /// Recorta un texto largo con «…» al final para que el menú no crezca sin límite.
    static func truncate(_ text: String, to limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit - 1)) + "…"
    }
}


extension PortRow {
    /// Una fila para un proceso que la app acaba de lanzar y aún no pasó por un escaneo.
    static func synthetic(process: PortProcess, ports: [UInt16], addresses: [String]) -> PortRow {
        PortRow(
            id: "\(process.identity.pid):\(process.identity.startMicros):\(ports.first ?? 0)", ports: ports,
            identities: [process.identity], category: .dev, exposure: .local, addresses: addresses, process: process,
            launcher: process, project: nil, container: nil, brewFormula: nil, isOrphan: false,
            commandLine: PortCommandNormalizer.normalize(argv: process.argv), cwd: process.cwd,
            startedAt: TimeInterval(process.identity.startMicros) / 1_000_000
        )
    }
}
