import Foundation

/// Acción de un ítem del menú; el controlador las ejecuta y `--ports-render` las imprime.
enum PortAction: Equatable {
    case openURL(String)
    case copy(String)
    case revealInFinder(String)
    case refresh
    case pin(PinRequest)
    case unpin(UUID)
    case kill(PortRowRef)
    case forceKill(PortRowRef)
    case brew(verb: String, formula: String, PortRowRef)
    case launch(UUID)
    case editCommand(UUID)
    case toggleAutoRestart(UUID)
    case editURL(UUID)
    case relaunchBackground(PortRowRef)
    case restart(PortRowRef, UUID)
    case viewLog(String)
    case openLogsFolder
}

/// A qué fila apunta una acción y por qué pide confirmación; la fila se busca por id al ejecutar.
struct PortRowRef: Equatable {
    var id: String
    var name: String
    var port: UInt16
    var confirm: [String]
}

/// Estado de la app que cambia qué acciones ofrece una fila.
struct PortActionContext {
    /// Filas a las que se mandó SIGTERM y su puerto seguía abierto a los 5 s: ofrecen Forzar.
    var stubborn: Set<String> = []
    var keepAlivePaths: Set<String> = []
    var myUID: UInt32 = getuid()
    var supervisor: [UUID: SupervisorStatus] = [:]
}

/// Texto de una fila del menú, separado en piezas para pintarlo con atributos.
struct PortRowLabel: Equatable {
    var running: Bool
    var port: String
    var text: String
    var dim: String?
    /// Título HTML que devolvió la sonda, entre «».
    var quote: String?
    var badges: [String]
}

indirect enum PortMenuEntry: Equatable {
    case header(String)
    case separator
    case title(PortRowLabel)
    case info(String, mono: Bool)
    case action(title: String, hint: String?, PortAction)
    case row(PortRowLabel, children: [PortMenuEntry])
    case group(title: String, detail: String, children: [PortMenuEntry])
}

/// Descripción pura del menú: el controlador la convierte en NSMenu y el render en texto.
struct PortMenuSpec: Equatable {
    var entries: [PortMenuEntry]
    /// Cantidad de puertos Dev para el ícono.
    var devCount: Int
    /// Hay un Dev expuesto en LAN: enciende el punto del ícono.
    var alert: Bool
}

enum PortMenuBuilder {
    private static let databasePorts: Set<UInt16> = [3306, 5432, 6379, 27017, 11211]
    private static let databaseHints = ["postgres", "mysql", "mariadb", "redis", "mongo", "memcached"]

    /// Bases de datos por nombre o imagen; no hablan HTTP, así que no se ofrece «Abrir».
    static func isDatabase(_ row: PortRow) -> Bool {
        let haystack = ((row.container?.image ?? "") + " " + row.processName).lowercased()
        if databaseHints.contains(where: { haystack.contains($0) }) {
            return true
        }
        return row.category == .service && row.ports.count == 1 && databasePorts.contains(row.primaryPort)
    }

    /// El override del registro manda: Frappe elige el sitio por Host y `localhost` no basta.
    static func url(for row: PortRow, probe: ProbeResult? = nil, record: ProjectRecord? = nil) -> String {
        record?.openURL ?? "\(probe?.scheme ?? "http")://localhost:\(row.primaryPort)"
    }

    /// Las líneas de «qué contiene»; sin sonda no se inventa nada.
    static func probeLines(_ probe: ProbeResult?) -> [PortMenuEntry] {
        guard let probe = probe else {
            return []
        }
        switch probe.kind {
        case .skipped:
            return [.info("Sonda: no se sondea (base de datos por nombre)", mono: false)]
        case .unreachable:
            return [.info("Sonda: sin respuesta en loopback", mono: false)]
        case .silent:
            return [.info("Sonda: conectó pero no respondió a GET /", mono: false)]
        case .unknown:
            return [.info("Sonda: respuesta que no es HTTP ni un banner conocido", mono: false)]
        case .banner:
            return [.info("Banner: " + (probe.banner ?? "?"), mono: false)]
        case .tls:
            return [.info("Protocolo: https (el puerto habló TLS)", mono: false)]
        case .http:
            var lines: [PortMenuEntry] = []
            if let title = probe.title {
                lines.append(.info("Título: " + PortFormat.truncate(title, to: 80), mono: false))
            }
            let status = probe.status.map { "\($0)" + (probe.statusText.map { " " + $0 } ?? "") } ?? "?"
            lines.append(.info("HTTP: \(status) · Server: \(probe.server ?? "sin cabecera")", mono: false))
            if let framework = probe.framework {
                lines.append(.info("Framework: " + framework, mono: false))
            }
            return lines
        }
    }

    static func build(
        rows: [PortRow],
        probes: [String: ProbeResult] = [:],
        records: [ProjectRecord] = [],
        env: PortEnvironment,
        context: PortActionContext = PortActionContext()
    ) -> PortMenuSpec {
        var entries: [PortMenuEntry] = []
        let dev = rows.filter { $0.category == .dev }
        let services = rows.filter { $0.category == .service }
        let apps = rows.filter { $0.category == .app }
        let system = rows.filter { $0.category == .system }

        let fallen = fallenPinned(rows: dev, records: records)
        if !dev.isEmpty || !fallen.isEmpty {
            entries.append(.header("Proyectos"))
            entries.append(contentsOf: dev.map { entry(for: $0, probe: probes[$0.id], records: records, env: env, context: context) })
            entries.append(contentsOf: fallen.map { fallenEntry($0, env: env, status: context.supervisor[$0.id]) })
        }
        if !services.isEmpty {
            if !entries.isEmpty {
                entries.append(.separator)
            }
            let hasDocker = services.contains { $0.container != nil }
            entries.append(.header(hasDocker ? "Servicios · Docker" : "Servicios"))
            entries.append(contentsOf: services.map { entry(for: $0, probe: probes[$0.id], records: records, env: env, context: context) })
        }
        if !apps.isEmpty || !system.isEmpty {
            if !entries.isEmpty {
                entries.append(.separator)
            }
            if !apps.isEmpty {
                entries.append(
                    .group(
                        title: "Apps",
                        detail: count(apps),
                        children: apps.map { entry(for: $0, probe: probes[$0.id], records: records, env: env, context: context) }
                    )
                )
            }
            if !system.isEmpty {
                entries.append(
                    .group(
                        title: "Sistema",
                        detail: count(system),
                        children: system.map { entry(for: $0, probe: probes[$0.id], records: records, env: env, context: context) }
                    )
                )
            }
        }
        if entries.isEmpty {
            entries.append(.info("Sin puertos en escucha", mono: false))
        }
        entries.append(.separator)
        entries.append(.action(title: "Refrescar", hint: nil, .refresh))
        entries.append(.action(title: "Carpeta de logs", hint: nil, .openLogsFolder))

        return PortMenuSpec(
            entries: entries,
            devCount: dev.count,
            alert: dev.contains { $0.exposure == .lan } || !fallen.isEmpty
        )
    }

    private static func count(_ rows: [PortRow]) -> String {
        let ports = rows.reduce(0) { $0 + $1.ports.count }
        return "\(ports) \(ports == 1 ? "puerto" : "puertos")"
    }

    static func label(for row: PortRow, probe: ProbeResult? = nil) -> PortRowLabel {
        var text: String
        var dim: String?
        if let container = row.container {
            if let project = container.composeProject {
                text = project + (container.composeService.map { " · " + $0 } ?? "")
                dim = "(\(container.name))"
            } else {
                text = container.image
                dim = "(\(container.name))"
            }
        } else if let formula = row.brewFormula {
            text = formula
            dim = "(brew)"
        } else if row.category == .dev {
            text = row.project?.name ?? row.processName
            if row.project != nil {
                dim = "· " + (probe?.framework ?? row.processName)
            }
        } else {
            text = row.processName
        }
        if row.multiplicity > 1 {
            dim = (dim.map { $0 + " " } ?? "") + "×\(row.multiplicity)"
        }
        var badges: [String] = []
        if row.exposure == .lan {
            badges.append("LAN")
        }
        if row.isOrphan {
            badges.append("HUÉRFANO")
        }
        return PortRowLabel(
            running: true,
            port: String(row.primaryPort),
            text: text,
            dim: dim,
            quote: probe?.title,
            badges: badges
        )
    }

    static func entry(
        for row: PortRow,
        probe: ProbeResult?,
        records: [ProjectRecord],
        env: PortEnvironment,
        context: PortActionContext = PortActionContext()
    ) -> PortMenuEntry {
        let record = row.record(in: records)
        var label = label(for: row, probe: probe)
        if row.isManaged(by: record) {
            label.badges.removeAll { $0 == "HUÉRFANO" }
        }
        if record?.pinned == true {
            label.badges.append("FIJADO")
        }
        return .row(label, children: details(for: row, label: label, probe: probe, record: record, env: env, context: context))
    }

    /// Submenú de solo lectura: datos deshabilitados y las acciones que no cambian nada.
    static func details(
        for row: PortRow,
        label: PortRowLabel,
        probe: ProbeResult?,
        record: ProjectRecord?,
        env: PortEnvironment,
        context: PortActionContext = PortActionContext()
    ) -> [PortMenuEntry] {
        var items: [PortMenuEntry] = [.title(label), .separator]
        items.append(contentsOf: probeLines(probe))

        if let container = row.container {
            items.append(.info("contenedor: \(container.name) · imagen \(container.image)", mono: false))
            items.append(.info("puertos: " + row.ports.map(String.init).joined(separator: ", "), mono: false))
        } else {
            let pids = row.identities.map { String($0.pid) }.joined(separator: ", ")
            let uptime = row.startedAt.map { " · uptime " + PortFormat.uptime(env.now - $0) } ?? ""
            items.append(.info("pid \(pids)\(row.identities.count > 1 ? " (×\(row.identities.count))" : "")\(uptime)", mono: false))
        }
        items.append(
            .info("bind: \(row.exposure == .lan ? "LAN" : "local") (\(row.addresses.joined(separator: ", ")))", mono: false)
        )
        let managed = row.isManaged(by: record)
        if managed {
            items.append(.info("lanzado por CuotaIA (sesión propia, con log)", mono: false))
        } else if row.isOrphan {
            items.append(.info("huérfano: su terminal ya no existe (ppid 1, sin tty)", mono: false))
        }
        if !row.commandLine.isEmpty {
            items.append(.info("cmd: " + PortFormat.truncate(PortRedaction.redact(row.commandLine), to: 110), mono: true))
        }
        if let cwd = row.cwd, cwd != "/" {
            items.append(.info("cwd: " + PortFormat.shortPath(cwd, home: env.home), mono: true))
        }

        var actions: [PortMenuEntry] = []
        if row.category != .system {
            // Sin sonda se ofrece Abrir; con sonda, solo si el puerto habla web.
            if isDatabase(row) || !(probe?.speaksWeb ?? true) {
                actions.append(.action(title: "Copiar dirección", hint: nil, .copy("localhost:\(row.primaryPort)")))
            } else {
                let url = self.url(for: row, probe: probe, record: record)
                actions.append(.action(title: "Abrir", hint: url, .openURL(url)))
                actions.append(.action(title: "Copiar URL", hint: nil, .copy(url)))
            }
            if let path = finderPath(for: row) {
                actions.append(.action(title: "Mostrar en Finder", hint: nil, .revealInFinder(path)))
            }
        }
        if !actions.isEmpty {
            items.append(.separator)
            items.append(contentsOf: actions)
        }
        let control = controlActions(for: row, record: managed ? record : nil, env: env, context: context)
        if !control.isEmpty {
            items.append(.separator)
            items.append(contentsOf: control)
        }
        if let record = record, row.category == .dev {
            items.append(.separator)
            items.append(.action(title: "Editar comando…", hint: nil, .editCommand(record.id)))
            items.append(.action(title: "Editar URL…", hint: record.openURL.map { PortFormat.truncate($0, to: 40) }, .editURL(record.id)))
        }
        if let record = record, record.pinned {
            items.append(.separator)
            items.append(autoRestartAction(record))
            items.append(.action(title: "Desfijar proyecto", hint: nil, .unpin(record.id)))
        } else if let request = row.pinRequest {
            items.append(.separator)
            items.append(.action(title: "Fijar proyecto", hint: nil, .pin(request)))
        }
        return items
    }

    /// Matar, Forzar y detener con brew; Docker no ofrece señales.
    static func controlActions(
        for row: PortRow,
        record managedRecord: ProjectRecord?,
        env: PortEnvironment,
        context: PortActionContext
    ) -> [PortMenuEntry] {
        guard row.container == nil else {
            return []
        }
        let confirm = PortKillPolicy.confirmation(for: row, myUID: context.myUID, keepAlivePaths: context.keepAlivePaths)
        let ref = PortRowRef(id: row.id, name: row.processName, port: row.primaryPort, confirm: confirm)
        let hint = confirm.isEmpty ? nil : "pide confirmación"
        if let formula = row.brewFormula {
            return [
                .action(title: "Detener (brew services stop)", hint: hint, .brew(verb: "stop", formula: formula, ref)),
                .action(title: "Reiniciar (brew services restart)", hint: hint, .brew(verb: "restart", formula: formula, ref))
            ]
        }
        // Un Dev que no lanzó la app vive en una terminal ajena: se cierra o se copia su comando, y si
        // hay comando y carpeta se relanza en segundo plano, adoptado. Nunca se abre Terminal.app.
        let foreignTerminal = row.category == .dev && managedRecord == nil
        var actions: [PortMenuEntry] = [.action(title: foreignTerminal ? "Cerrar" : "Matar", hint: hint, .kill(ref))]
        if context.stubborn.contains(row.id) {
            actions.append(.action(title: "Forzar (SIGKILL)", hint: "sigue abierto tras 5 s", .forceKill(ref)))
        }
        if foreignTerminal, !row.commandLine.isEmpty {
            actions.append(.action(title: "Copiar comando", hint: nil, .copy(PortRedaction.redact(row.commandLine))))
            if row.pinRequest != nil, !PortRedaction.hasMarker(row.commandLine) {
                actions.append(.action(title: "Relanzar en segundo plano", hint: "pide confirmación", .relaunchBackground(ref)))
            }
        }
        if let record = managedRecord, !PortRedaction.hasMarker(record.commandLine) {
            actions.append(.action(title: "Reiniciar", hint: hint, .restart(ref, record.id)))
            actions.append(.action(title: "Ver log", hint: nil, .viewLog(PortLogs.path(for: record, directory: PortLogs.directory(home: env.home)))))
        }
        return actions
    }

    /// Fijados que no tienen ninguna fila Dev viva con el mismo cwd + comando.
    static func fallenPinned(rows: [PortRow], records: [ProjectRecord]) -> [ProjectRecord] {
        records.filter { record in
            record.pinned && !rows.contains { $0.record(in: [record]) != nil }
        }
    }

    static func fallenEntry(_ record: ProjectRecord, env: PortEnvironment, status: SupervisorStatus? = nil) -> PortMenuEntry {
        let ports = record.expectedPorts.map { ":\($0)" }.joined(separator: " ")
        let state: String
        switch status {
        case .none:
            state = "detenido"
        case .some(.fallen):
            state = "caído"
        case .some(.retrying(let attempt, let seconds)):
            state = "relanzando \(attempt)/\(PortSupervisor.maxAttempts) en \(seconds) s"
        case .some(.failed):
            state = "fallido"
        }
        let label = PortRowLabel(
            running: false,
            port: "",
            text: record.name,
            dim: "\(ports) \(state)",
            quote: nil,
            badges: ["FIJADO"]
        )
        let expected = record.expectedPorts.map(String.init).joined(separator: ", ")
        let folderExists = env.exists(record.cwd)
        var items: [PortMenuEntry] = [
            .title(label),
            .separator,
            .info("Fijado caído: esperaba :\(expected), último visto hace \(PortFormat.uptime(env.now - record.lastSeen.timeIntervalSince1970))", mono: false)
        ]
        if !folderExists {
            items.append(.info("La carpeta ya no existe", mono: false))
        }
        items += [
            .info("cmd: " + PortFormat.truncate(PortRedaction.redact(record.commandLine), to: 110), mono: true),
            .info("cwd: " + PortFormat.shortPath(record.cwd, home: env.home), mono: true),
            .separator
        ]
        let launchable = folderExists && !PortRedaction.hasMarker(record.commandLine)
        if PortRedaction.hasMarker(record.commandLine) {
            items.insert(.info("El comando se guardó sin su secreto (***): edítalo para poder lanzarlo", mono: false), at: 3)
        }
        if launchable {
            items.append(.action(title: "Lanzar", hint: record.shellMode == .interactive ? "zsh -il" : "zsh -l", .launch(record.id)))
        }
        if record.lastLaunch != nil {
            items.append(.action(title: "Ver log", hint: nil, .viewLog(PortLogs.path(for: record, directory: PortLogs.directory(home: env.home)))))
        }
        items += [
            .action(title: "Mostrar en Finder", hint: nil, .revealInFinder(record.cwd)),
            .separator,
            .action(title: "Editar comando…", hint: nil, .editCommand(record.id)),
            .action(title: "Editar URL…", hint: record.openURL.map { PortFormat.truncate($0, to: 40) }, .editURL(record.id)),
            autoRestartAction(record),
            .separator,
            .action(title: "Desfijar proyecto", hint: nil, .unpin(record.id))
        ]
        return .row(label, children: items)
    }

    static func autoRestartAction(_ record: ProjectRecord) -> PortMenuEntry {
        .action(
            title: "Auto-relanzar si cae",
            hint: record.autoRestart == true ? "activado · solo si lo lanzó la app" : "desactivado",
            .toggleAutoRestart(record.id)
        )
    }

    /// La carpeta del proyecto, o el `.app` si la fila es una aplicación.
    private static func finderPath(for row: PortRow) -> String? {
        if row.category == .app, let path = row.process?.path, let range = path.range(of: ".app/") {
            return String(path[..<range.lowerBound]) + ".app"
        }
        return row.project?.root ?? row.cwd
    }

    // MARK: Texto

    /// El menú como texto, con los submenús expandidos; es lo que imprime `--ports-render`.
    static func text(of spec: PortMenuSpec) -> String {
        var lines: [String] = []
        lines.append("ícono: network \(spec.devCount)\(spec.alert ? " ●" : "")")
        write(spec.entries, indent: "", into: &lines)
        return lines.joined(separator: "\n")
    }

    static func plain(_ label: PortRowLabel) -> String {
        var parts = [label.running ? "●" : "○"]
        if !label.port.isEmpty {
            parts.append(label.port.padding(toLength: 5, withPad: " ", startingAt: 0))
        }
        parts.append(label.text)
        if let dim = label.dim {
            parts.append(dim)
        }
        if let quote = label.quote {
            parts.append("«\(PortFormat.truncate(quote, to: 40))»")
        }
        parts.append(contentsOf: label.badges.map { "[\($0)]" })
        return parts.joined(separator: " ")
    }

    private static func write(_ entries: [PortMenuEntry], indent: String, into lines: inout [String]) {
        for entry in entries {
            switch entry {
            case .header(let title):
                lines.append(indent + title)
            case .separator:
                lines.append(indent + "---")
            case .title(let label):
                lines.append(indent + plain(label))
            case .info(let text, _):
                lines.append(indent + "  " + text)
            case .action(let title, let hint, _):
                lines.append(indent + "  > " + title + (hint.map { "  " + $0 } ?? ""))
            case .row(let label, let children):
                lines.append(indent + "  " + plain(label) + " ▸")
                write(children, indent: indent + "      ", into: &lines)
            case .group(let title, let detail, let children):
                lines.append(indent + "  \(title)  \(detail) ▸")
                write(children, indent: indent + "      ", into: &lines)
            }
        }
    }
}
