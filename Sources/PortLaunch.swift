import Darwin
import Foundation

/// Dónde vive el log de cada proyecto lanzado y cuándo rota.
enum PortLogs {
    static let limit: UInt64 = 5 * 1024 * 1024

    static func directory(home: String) -> String {
        home + "/Library/Application Support/CuotaIA/logs"
    }

    /// Nombre estable por registro: el nombre del proyecto más el comienzo de su id.
    static func slug(_ record: ProjectRecord) -> String {
        var name = ""
        for scalar in record.name.lowercased().unicodeScalars {
            let keep = (scalar.value >= 97 && scalar.value <= 122) || (scalar.value >= 48 && scalar.value <= 57)
            name += keep ? String(scalar) : "-"
        }
        let parts = name.split(separator: "-", omittingEmptySubsequences: true).joined(separator: "-")
        return String(parts.prefix(40)).appending("-").appending(String(record.id.uuidString.prefix(6)).lowercased())
    }

    /// Rota un log que un proceso sigue escribiendo (abierto con O_APPEND): copia a `.log.1` y trunca el original.
    @discardableResult
    static func rotateWhileRunning(_ path: String, limit: UInt64 = PortLogs.limit) -> Bool {
        let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? UInt64) ?? 0
        guard size > limit else {
            return false
        }
        let old = path + ".1"
        try? FileManager.default.removeItem(atPath: old)
        guard (try? FileManager.default.copyItem(atPath: path, toPath: old)) != nil else {
            return false
        }
        // El proceso tiene el log abierto con O_APPEND: tras truncar, su siguiente escritura cae al inicio.
        return truncate(path, 0) == 0
    }

    static func path(for record: ProjectRecord, directory: String) -> String {
        directory + "/" + slug(record) + ".log"
    }

    /// Pasa el log a `.log.1` cuando supera el límite; devuelve true si rotó.
    @discardableResult
    static func rotateIfNeeded(_ path: String, limit: UInt64 = PortLogs.limit) -> Bool {
        let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? UInt64) ?? 0
        guard size > limit else {
            return false
        }
        let old = path + ".1"
        try? FileManager.default.removeItem(atPath: old)
        return rename(path, old) == 0
    }
}

/// Recoge con waitpid a los hijos que la app lanzó: sin esto quedan como zombis hasta que la app muera.
enum PortReaper {
    private static let queue = DispatchQueue(label: "cuotaia.ports.reaper", qos: .utility)
    private static var sources: [Int32: DispatchSourceProcess] = [:]

    static func watch(pid: Int32) {
        queue.async {
            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
            source.setEventHandler {
                var status: Int32 = 0
                waitpid(pid, &status, 0)
                sources[pid]?.cancel()
                sources[pid] = nil
            }
            sources[pid] = source
            source.resume()
            // Si ya terminó antes de registrar la fuente, no habrá evento: se recoge ahora.
            var status: Int32 = 0
            if waitpid(pid, &status, WNOHANG) == pid {
                source.cancel()
                sources[pid] = nil
            }
        }
    }
}

enum PortLauncher {
    static let successTimeout: TimeInterval = 20

    enum Outcome: Equatable {
        case listening(UInt16)
        case alive
        case exited
        case timeout
    }

    struct Launched {
        var identity: ProcIdentity
        var log: String
    }

    struct LaunchError: Error, CustomStringConvertible {
        var description: String
    }

    /// Primera línea que la app escribe en el log de cada lanzamiento.
    static func logHeader(for record: ProjectRecord, date: Date = Date()) -> String {
        "--- CuotaIA lanzó \(PortRedaction.redact(record.commandLine)) en \(record.cwd) · \(date)\n"
    }

    /// `zsh -l -c 'cd <cwd> && exec <comando>'`, o `-il` si el registro pide el shell interactivo.
    static func shellArguments(for record: ProjectRecord) -> [String] {
        let flags = record.shellMode == .interactive ? "-il" : "-l"
        return ["zsh", flags, "-c", "cd \(PortCommandNormalizer.quote(record.cwd)) && exec \(record.commandLine)"]
    }

    static func environment(for record: ProjectRecord, base: [String: String]) -> [String] {
        var merged = base
        for (key, value) in record.env {
            merged[key] = value
        }
        return merged.map { "\($0.key)=\($0.value)" }.sorted()
    }

    /// Lanza en sesión propia, con stdin en /dev/null y la salida en append al log.
    /// SETSID separa al hijo de la app: sobrevive a que launchd reinicie el agente.
    static func spawn(
        record: ProjectRecord,
        logsDirectory: String,
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> Launched {
        guard !PortRedaction.hasMarker(record.commandLine) else {
            throw LaunchError(description: "el comando se guardó sin su secreto (***): edítalo para poder lanzarlo")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: record.cwd, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw LaunchError(description: "la carpeta \(record.cwd) ya no existe")
        }
        try FileManager.default.createDirectory(
            atPath: logsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let log = PortLogs.path(for: record, directory: logsDirectory)
        PortLogs.rotateIfNeeded(log)
        if !FileManager.default.fileExists(atPath: log) {
            FileManager.default.createFile(atPath: log, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        if let handle = FileHandle(forWritingAtPath: log) {
            handle.seekToEndOfFile()
            handle.write(Data(logHeader(for: record).utf8))
            try? handle.close()
        }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // POSIX_SPAWN_SETSID = 0x400 y POSIX_SPAWN_CLOEXEC_DEFAULT = 0x4000 en <spawn.h>.
        let flags = Int32(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK) | 0x0400 | 0x4000
        posix_spawnattr_setflags(&attributes, Int16(flags))
        var defaults = sigset_t()
        sigfillset(&defaults)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attributes, &mask)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, log, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        posix_spawn_file_actions_addopen(&actions, 2, log, O_WRONLY | O_CREAT | O_APPEND, 0o600)

        let arguments = shellArguments(for: record)
        let env = environment(for: record, base: baseEnvironment)
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup($0) } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, "/bin/zsh", &actions, &attributes, argv, envp)
        guard result == 0 else {
            throw LaunchError(description: "posix_spawn falló: \(String(cString: strerror(result)))")
        }
        PortReaper.watch(pid: pid)
        guard let identity = LiveProcessTable().identity(pid: pid) else {
            throw LaunchError(description: "el proceso \(pid) terminó al instante; mira el log")
        }
        return Launched(identity: identity, log: log)
    }

    /// Éxito si en `timeout` algún proceso del grupo lanzado escucha en un puerto esperado.
    static func awaitStart(
        _ launched: Launched,
        expectedPorts: [UInt16],
        timeout: TimeInterval = PortLauncher.successTimeout,
        interval: TimeInterval = 0.25
    ) -> Outcome {
        let pgid = launched.identity.pid
        var waited: TimeInterval = 0
        while waited <= timeout {
            let members = LivePortSource.allPids().filter {
                LivePortSource.bsdInfo(of: $0).map { Int32($0.pbi_pgid) == pgid } ?? false
            }
            if members.isEmpty {
                return .exited
            }
            if expectedPorts.isEmpty {
                if waited >= 1.5 {
                    return .alive
                }
            } else {
                for pid in members {
                    if let port = LivePortSource.listeners(of: pid).map({ $0.port }).first(where: { expectedPorts.contains($0) }) {
                        return .listening(port)
                    }
                }
            }
            Thread.sleep(forTimeInterval: interval)
            waited += interval
        }
        return .timeout
    }

    static func describe(_ outcome: Outcome, record: ProjectRecord) -> String {
        switch outcome {
        case .listening(let port):
            return "\(record.name) escucha en :\(port)"
        case .alive:
            return "\(record.name) está vivo (sin puerto esperado que comprobar)"
        case .exited:
            return "\(record.name) terminó antes de abrir su puerto"
        case .timeout:
            return "\(record.name) no abrió ningún puerto esperado en \(Int(successTimeout)) s"
        }
    }

    /// Mata con el mismo plan que Matar y lanza de nuevo desde el registro. No fuerza: si el
    /// puerto sigue abierto devuelve `.stillOpen` para que el usuario decida Forzar.
    enum RestartResult {
        case restarted(Launched)
        case refused(String)
        case stillOpen(KillPlan)
        case failed(String)
    }

    static func restart(
        row: PortRow,
        record: ProjectRecord,
        table: ProcessTable = LiveProcessTable(),
        managed: Set<ProcIdentity> = [],
        logsDirectory: String
    ) -> RestartResult {
        let plan = PortKill.plan(row: row, table: table, managed: managed)
        guard plan.mode != .refused else {
            return .refused(plan.reason)
        }
        let report = PortKill.signal(SIGTERM, plan: plan, table: table)
        if !report.failed.isEmpty {
            return .failed(report.failed.joined(separator: "\n"))
        }
        guard PortKill.waitForClose(plan: plan, table: table) else {
            return .stillOpen(plan)
        }
        do {
            return .restarted(try spawn(record: record, logsDirectory: logsDirectory))
        } catch {
            return .failed("\(error)")
        }
    }
}
