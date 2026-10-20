import Foundation

enum ShellMode: String, Codable {
    /// `-l`: carga `.zprofile`.
    case login
    /// `-il`: carga también `.zshrc`.
    case interactive
}

enum RecordSource: String, Codable {
    case inferred, pinned, wrapper
}

/// Un proyecto Dev recordado: lo que hace falta para reconocerlo y, más adelante, relanzarlo.
struct ProjectRecord: Codable, Equatable {
    var id: UUID
    var name: String
    var cwd: String
    /// Quoting POSIX, tal como lo normaliza `PortCommandNormalizer`.
    var commandLine: String
    var shellMode: ShellMode
    /// Ya filtrado: lista blanca y lista negra que siempre gana.
    var env: [String: String]
    var expectedPorts: [UInt16]
    var openURL: String?
    var source: RecordSource
    var pinned: Bool
    var lastSeen: Date
    var lastLaunch: Date?
    var managed: ProcIdentity?
    /// Cómo ve el escaneo este comando cuando `commandLine` se editó a mano; sigue siendo la llave de coincidencia.
    var observedCommand: String?
    /// Opt-in: relanzar solo si cae. Solo vale para procesos que lanzó la app.
    var autoRestart: Bool?

    /// Llave para reconocer la fila viva: lo que vio el escaneo, no lo que se edite para lanzar.
    var matchCommand: String {
        observedCommand ?? commandLine
    }
}

/// Validación de lo que el usuario escribe en «Editar comando…» y «Editar URL…».
struct PortEditError: Error, Equatable {
    var message: String
    init(_ message: String) {
        self.message = message
    }
}

enum PortEditing {
    static func command(_ text: String) -> Result<String, PortEditError> {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            return .failure(PortEditError("El comando no puede estar vacío."))
        }
        if trimmed.contains("\n") || trimmed.contains("\r") || trimmed.contains("\0") {
            return .failure(PortEditError("El comando debe ser una sola línea."))
        }
        return .success(trimmed)
    }

    /// Vacío borra el override; si no, debe ser http o https con host.
    static func url(_ text: String) -> Result<String?, PortEditError> {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            return .success(nil)
        }
        guard let components = URLComponents(string: trimmed), let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = components.host, !host.isEmpty else {
            return .failure(PortEditError("La URL debe empezar con http:// o https:// e incluir un host."))
        }
        return .success(trimmed)
    }
}

/// Datos mínimos para fijar una fila; el menú los lleva en la acción.
struct PinRequest: Codable, Equatable {
    var name: String
    var cwd: String
    var commandLine: String
    var ports: [UInt16]
    var env: [String: String]
}

private struct RegistryFile: Codable {
    var schemaVersion: Int
    var projects: [ProjectRecord]
}

/// `proyectos.json`: captura inferida de cada escaneo y Fijar, con escritura atómica y permisos 0600.
final class PortRegistry {
    static let schemaVersion = 1
    static let expiry: TimeInterval = 30 * 86_400
    /// `lastSeen` se refresca en memoria en cada escaneo, pero a disco solo cada tanto.
    static let saveInterval: TimeInterval = 600

    static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CuotaIA/proyectos.json")
    }

    let url: URL
    private let now: () -> Date
    private let lock = NSLock()
    private var projects: [ProjectRecord] = []
    private var lastSave = Date.distantPast
    private var dirty = false
    private var stamp: FileStamp?
    private var lockDescriptor: Int32 = -1

    /// Identifica una versión del archivo: cada escritura atómica cambia el inodo.
    struct FileStamp: Equatable {
        var inode: UInt64
        var seconds: Int
        var nanos: Int
        var size: Int64
    }

    init(url: URL = PortRegistry.defaultURL, now: @escaping () -> Date = Date.init) {
        self.url = url
        self.now = now
        load()
    }

    var records: [ProjectRecord] {
        enter(exclusive: false)
        defer { leave(exclusive: false) }
        return projects
    }

    // MARK: Varios escritores

    private func fileStamp() -> FileStamp? {
        var info = stat()
        guard stat(url.path, &info) == 0 else {
            return nil
        }
        return FileStamp(
            inode: UInt64(info.st_ino), seconds: Int(info.st_mtimespec.tv_sec), nanos: Int(info.st_mtimespec.tv_nsec),
            size: Int64(info.st_size)
        )
    }

    /// Toma el lock del proceso y, para escribir, el del archivo (otro proceso, p. ej. `prun`), y
    /// fusiona lo que otro escribió desde la última vez antes de que el llamador cambie nada.
    private func enter(exclusive: Bool = true) {
        lock.lock()
        if exclusive {
            if lockDescriptor < 0 {
                try? FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
                )
                lockDescriptor = open(url.path + ".lock", O_CREAT | O_RDWR, 0o600)
            }
            if lockDescriptor >= 0 {
                flock(lockDescriptor, LOCK_EX)
            }
        }
        syncLocked()
    }

    private func leave(exclusive: Bool = true) {
        if exclusive, lockDescriptor >= 0 {
            flock(lockDescriptor, LOCK_UN)
        }
        lock.unlock()
    }

    /// Si el archivo cambió desde nuestra última lectura o escritura, lo relee y lo fusiona: lo que
    /// está en disco manda en lo persistido; de nuestra copia quedan lastSeen y los puertos esperados
    /// más recientes y los registros que aún no se escribieron.
    private func syncLocked() {
        let current = fileStamp()
        guard current != stamp else {
            return
        }
        stamp = current
        guard current != nil, let data = try? Data(contentsOf: url) else {
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let file = try? decoder.decode(RegistryFile.self, from: data),
              file.schemaVersion <= PortRegistry.schemaVersion else {
            return
        }
        for theirs in file.projects {
            if let index = projects.firstIndex(where: { $0.id == theirs.id }) {
                var merged = theirs
                merged.lastSeen = max(theirs.lastSeen, projects[index].lastSeen)
                merged.expectedPorts = Array(Set(theirs.expectedPorts + projects[index].expectedPorts)).sorted()
                projects[index] = merged
            } else if let index = projects.firstIndex(where: { $0.cwd == theirs.cwd && $0.matchCommand == theirs.matchCommand }) {
                if theirs.source == .wrapper, projects[index].source == .inferred {
                    projects[index].source = .wrapper
                }
                if projects[index].env.isEmpty {
                    projects[index].env = theirs.env
                }
                projects[index].pinned = projects[index].pinned || theirs.pinned
            } else {
                projects.append(theirs)
            }
        }
    }

    // MARK: Lectura y escritura

    private func load() {
        lock.lock()
        defer { lock.unlock() }
        stamp = fileStamp()
        guard let data = try? Data(contentsOf: url) else {
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let file = try? decoder.decode(RegistryFile.self, from: data),
              file.schemaVersion <= PortRegistry.schemaVersion else {
            // Ilegible o de una versión más nueva: se aparta en vez de pisarlo.
            let aside = url.deletingLastPathComponent()
                .appendingPathComponent("proyectos.json.ilegible-\(Int(now().timeIntervalSince1970))-\(UUID().uuidString.prefix(6))")
            try? FileManager.default.moveItem(at: url, to: aside)
            return
        }
        projects = file.projects
        if dropExpired() {
            writeLocked()
        }
    }

    /// tmp + rename con permisos 0600, para no dejar un JSON a medias si el proceso muere.
    private func writeLocked() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(RegistryFile(schemaVersion: PortRegistry.schemaVersion, projects: projects)) else {
            return
        }
        let directory = url.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(".proyectos.json.tmp-\(getpid())")
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            guard FileManager.default.createFile(
                atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]
            ) else {
                return
            }
            if rename(temporary.path, url.path) != 0 {
                try? FileManager.default.removeItem(at: temporary)
                return
            }
            lastSave = now()
            dirty = false
            stamp = fileStamp()
        } catch {
            try? FileManager.default.removeItem(at: temporary)
        }
    }

    /// Quita los inferidos sin fijar que no se ven hace 30 días.
    @discardableResult
    private func dropExpired() -> Bool {
        let limit = now().addingTimeInterval(-PortRegistry.expiry)
        let before = projects.count
        projects.removeAll { !$0.pinned && $0.lastSeen < limit }
        return projects.count != before
    }

    // MARK: Captura inferida

    /// El registro de un escaneo: cada fila Dev actualiza o crea su proyecto, por cwd + comando.
    func observe(rows: [PortRow]) {
        enter()
        defer { leave() }
        var structural = dropExpired()
        let current = now()
        for row in rows where row.category == .dev {
            guard let cwd = row.cwd, !row.commandLine.isEmpty else {
                continue
            }
            let env = PortEnvFilter.filter(row.launcher?.env ?? row.process?.env ?? [:])
            // Lo que lanzó la app se reconoce por su identidad: el argv que ve el escaneo puede diferir
            // del comando registrado (python3 reaparece como Python.app/…/Python).
            let launcherIdentity = row.launcher?.identity
            let index = projects.firstIndex(where: { $0.managed != nil && $0.managed == launcherIdentity })
                ?? projects.firstIndex(where: { $0.cwd == cwd && $0.matchCommand == row.commandLine })
            if let index = index {
                projects[index].lastSeen = current
                let ports = Array(Set(projects[index].expectedPorts + row.ports)).sorted()
                if ports != projects[index].expectedPorts {
                    projects[index].expectedPorts = ports
                    structural = true
                }
                if env != projects[index].env, !env.isEmpty {
                    projects[index].env = env
                    structural = true
                }
                dirty = true
            } else {
                projects.append(
                    ProjectRecord(
                        id: UUID(),
                        name: row.project?.name ?? row.processName,
                        cwd: cwd,
                        commandLine: row.commandLine,
                        shellMode: .login,
                        env: env,
                        expectedPorts: row.ports.sorted(),
                        openURL: nil,
                        source: .inferred,
                        pinned: false,
                        lastSeen: current,
                        lastLaunch: nil,
                        managed: nil
                    )
                )
                structural = true
            }
        }
        if structural || (dirty && current.timeIntervalSince(lastSave) >= PortRegistry.saveInterval) {
            writeLocked()
        }
    }

    // MARK: Fijar

    /// Fija el proyecto de una fila: lo busca por cwd + comando o lo crea ya fijado.
    func pin(_ request: PinRequest) {
        enter()
        defer { leave() }
        let env = PortEnvFilter.filter(request.env)
        if let index = projects.firstIndex(where: { $0.cwd == request.cwd && $0.matchCommand == request.commandLine }) {
            projects[index].pinned = true
            projects[index].source = projects[index].source == .wrapper ? .wrapper : .pinned
            projects[index].expectedPorts = Array(Set(projects[index].expectedPorts + request.ports)).sorted()
        } else {
            projects.append(
                ProjectRecord(
                    id: UUID(), name: request.name, cwd: request.cwd, commandLine: request.commandLine,
                    shellMode: .login, env: env, expectedPorts: request.ports.sorted(), openURL: nil,
                    source: .pinned, pinned: true, lastSeen: now(), lastLaunch: nil, managed: nil
                )
            )
        }
        writeLocked()
    }

    /// Busca por cwd + comando o crea el registro (sin fijar): lo que hace falta para lanzar algo nuevo.
    @discardableResult
    func register(_ request: PinRequest, source: RecordSource) -> ProjectRecord {
        enter()
        defer { leave() }
        if let index = projects.firstIndex(where: { $0.cwd == request.cwd && $0.matchCommand == request.commandLine }) {
            // Lo capturado a propósito pesa más que lo inferido, y el env que llega ya filtrado se completa.
            var dirty = false
            if source == .wrapper, projects[index].source == .inferred {
                projects[index].source = .wrapper
                dirty = true
            }
            let env = PortEnvFilter.filter(request.env)
            if projects[index].env.isEmpty, !env.isEmpty {
                projects[index].env = env
                dirty = true
            }
            if dirty {
                writeLocked()
            }
            return projects[index]
        }
        let record = ProjectRecord(
            id: UUID(), name: request.name, cwd: request.cwd, commandLine: request.commandLine,
            shellMode: .login, env: PortEnvFilter.filter(request.env), expectedPorts: request.ports.sorted(),
            openURL: nil, source: source, pinned: false, lastSeen: now(), lastLaunch: nil, managed: nil
        )
        projects.append(record)
        writeLocked()
        return record
    }

    func record(id: UUID) -> ProjectRecord? {
        enter(exclusive: false)
        defer { leave(exclusive: false) }
        return projects.first { $0.id == id }
    }

    /// Anota que la app lanzó el proceso: desde ahí la fila se reconoce como lanzada por la app.
    func markLaunched(id: UUID, identity: ProcIdentity) {
        enter()
        defer { leave() }
        guard let index = projects.firstIndex(where: { $0.id == id }) else {
            return
        }
        projects[index].managed = identity
        projects[index].lastLaunch = now()
        projects[index].lastSeen = now()
        writeLocked()
    }

    /// Suelta la adopción; un cierre manual la usa para cancelar el auto-relanzado.
    func clearManaged(id: UUID) {
        enter()
        defer { leave() }
        guard let index = projects.firstIndex(where: { $0.id == id }), projects[index].managed != nil else {
            return
        }
        projects[index].managed = nil
        writeLocked()
    }

    /// Cambia el comando con el que se lanza; la fila viva se sigue reconociendo por lo que vio el escaneo.
    @discardableResult
    func setCommand(id: UUID, to text: String) -> Result<ProjectRecord, PortEditError> {
        enter()
        defer { leave() }
        guard let index = projects.firstIndex(where: { $0.id == id }) else {
            return .failure(PortEditError("El proyecto ya no está en el registro."))
        }
        switch PortEditing.command(text) {
        case .failure(let error):
            return .failure(error)
        case .success(let command):
            if projects[index].observedCommand == nil, command != projects[index].commandLine {
                projects[index].observedCommand = projects[index].commandLine
            }
            if command == projects[index].observedCommand {
                projects[index].observedCommand = nil
            }
            projects[index].commandLine = command
            writeLocked()
            return .success(projects[index])
        }
    }

    func setAutoRestart(id: UUID, to enabled: Bool) {
        enter()
        defer { leave() }
        guard let index = projects.firstIndex(where: { $0.id == id }) else {
            return
        }
        projects[index].autoRestart = enabled ? true : nil
        writeLocked()
    }

    /// Fija o borra (texto vacío) el override de la URL que abre «Abrir».
    @discardableResult
    func setURL(id: UUID, to text: String) -> Result<ProjectRecord, PortEditError> {
        enter()
        defer { leave() }
        guard let index = projects.firstIndex(where: { $0.id == id }) else {
            return .failure(PortEditError("El proyecto ya no está en el registro."))
        }
        switch PortEditing.url(text) {
        case .failure(let error):
            return .failure(error)
        case .success(let url):
            projects[index].openURL = url
            writeLocked()
            return .success(projects[index])
        }
    }

    /// Desfija; el registro queda como inferido y vuelve a expirar a los 30 días.
    func unpin(id: UUID) {
        enter()
        defer { leave() }
        guard let index = projects.firstIndex(where: { $0.id == id }) else {
            return
        }
        projects[index].pinned = false
        projects[index].source = .inferred
        writeLocked()
    }
}

extension PortRow {
    /// Datos para fijar esta fila, o nil si no es un Dev con comando y carpeta.
    var pinRequest: PinRequest? {
        guard category == .dev, let cwd = cwd, !commandLine.isEmpty else {
            return nil
        }
        return PinRequest(
            name: project?.name ?? processName,
            cwd: cwd,
            commandLine: commandLine,
            ports: ports,
            env: launcher?.env ?? process?.env ?? [:]
        )
    }

    /// La app lanzó el proceso que esta fila tiene por launcher.
    func isManaged(by record: ProjectRecord?) -> Bool {
        guard let managed = record?.managed, let launcher = launcher else {
            return false
        }
        return launcher.identity == managed
    }

    /// El registro que corresponde a esta fila, por cwd + comando.
    func record(in records: [ProjectRecord]) -> ProjectRecord? {
        if let identity = launcher?.identity, let managed = records.first(where: { $0.managed == identity }) {
            return managed
        }
        return records.first { $0.cwd == cwd && $0.matchCommand == commandLine }
    }
}
