import AppKit

/// Segundo ítem de la barra: lista de puertos en escucha como menú nativo, de solo lectura.
final class PortsMenuController: NSObject, NSMenuDelegate {
    private let refreshInterval: TimeInterval = 15

    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let scanQueue = DispatchQueue(label: "cuotaia.ports.scan", qos: .utility)
    private var spec = PortMenuSpec(entries: [], devCount: 0, alert: false)
    private var env = PortEnvironment.live()
    private let probeCache = ProbeCache()
    private let registry: PortRegistry
    private var rows: [PortRow] = []
    private var probes: [String: ProbeResult] = [:]
    private var timer: Timer?
    private var isScanning = false
    private var menuIsOpen = false
    private let actionQueue = DispatchQueue(label: "cuotaia.ports.actions", qos: .userInitiated)
    /// Filas con SIGTERM enviado y puerto aún abierto a los 5 s; ofrecen Forzar con el mismo plan.
    private var stubborn: [String: KillPlan] = [:]
    private var keepAlive = Set<String>()
    private var supervisorTimer: Timer?
    private var rowsScannedAt = Date.distantPast
    private lazy var supervisor = PortSupervisor(
        registry: registry,
        isAlive: { LiveProcessTable().identity(pid: $0.pid) == $0 },
        launch: { [weak self] record in self?.spawnForSupervisor(record) ?? false },
        notify: { Notifier.shared.notify(title: $0, body: $1, logPath: $2) }
    )
    private var keepAliveLoadedAt = Date.distantPast

    init(registry: PortRegistry = PortRegistry()) {
        self.registry = registry
        super.init()
        item.autosaveName = "CuotaIAPuertos"
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        updateIcon()

        refresh()
        // Modo `.common`: el default se pausa mientras el menú está abierto.
        let timer = Timer(timeInterval: refreshInterval, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        // El backoff va en segundos y el escaneo cada 15 s: el supervisor tiene su propio pulso.
        let pulse = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.supervisor.tick(rows: self.rows, scannedAt: self.rowsScannedAt)
            self.respec()
        }
        RunLoop.main.add(pulse, forMode: .common)
        supervisorTimer = pulse
    }

    /// Escanea en la cola utility y pinta el resultado en el hilo principal.
    func refresh() {
        guard !isScanning else {
            return
        }
        isScanning = true
        scanQueue.async { [weak self] in
            guard let self = self else { return }
            let environment = PortEnvironment.live()
            let scannedAt = Date()
            let rows = (try? LivePorts.rows(env: environment)) ?? []
            self.registry.observe(rows: rows)
            self.refreshKeepAlive(home: environment.home)
            // Se pinta primero con lo ya sondeado y luego con lo que traiga la sonda.
            let cached = PortProbe.cached(rows, cache: self.probeCache)
            self.publish(rows, cached, environment, scannedAt: scannedAt, done: false)
            let probes = PortProbe.probeAll(rows, cache: self.probeCache)
            self.publish(rows, probes, environment, scannedAt: scannedAt, done: true)
        }
    }

    private func publish(_ rows: [PortRow], _ probes: [String: ProbeResult], _ environment: PortEnvironment, scannedAt: Date, done: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if done {
                self.isScanning = false
            }
            self.rows = rows
            self.rowsScannedAt = scannedAt
            self.probes = probes
            self.env = environment
            self.respec()
        }
    }

    /// Los plists de launchd cambian poco: se releen cada minuto, en la cola de escaneo.
    private func refreshKeepAlive(home: String) {
        guard Date().timeIntervalSince(keepAliveLoadedAt) > 60 else {
            return
        }
        let loaded = LaunchdKeepAlive.load(home: home)
        DispatchQueue.main.async { [weak self] in
            self?.keepAlive = loaded
            self?.keepAliveLoadedAt = Date()
        }
    }

    /// Rearma el spec con el último snapshot y los registros vigentes.
    private func respec() {
        let alive = Set(rows.map { $0.id })
        stubborn = stubborn.filter { alive.contains($0.key) }
        let context = PortActionContext(stubborn: Set(stubborn.keys), keepAlivePaths: keepAlive, supervisor: supervisor.statuses())
        apply(PortMenuBuilder.build(rows: rows, probes: probes, records: registry.records, env: env, context: context))
    }

    /// Pinta el último snapshot de inmediato y pide uno nuevo; si cambia, se actualiza abierto.
    func menuWillOpen(_ menu: NSMenu) {
        menuIsOpen = true
        rebuildMenu()
        refresh()
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsOpen = false
    }

    private func apply(_ new: PortMenuSpec) {
        guard new != spec else {
            return
        }
        spec = new
        updateIcon()
        if menuIsOpen {
            rebuildMenu()
        }
    }

    /// Espera el primer escaneo, arma el NSMenu real y lo describe; solo para `--ports-menu-dump`.
    func menuOutline(wait: TimeInterval) -> String {
        RunLoop.main.run(until: Date().addingTimeInterval(wait))
        rebuildMenu()
        var lines = ["título del ícono: \(item.button?.attributedTitle.string ?? "-")"]
        outline(menu, indent: "", into: &lines)
        return lines.joined(separator: "\n")
    }

    private func outline(_ menu: NSMenu, indent: String, into lines: inout [String]) {
        for item in menu.items {
            if item.isSeparatorItem {
                lines.append(indent + "---")
                continue
            }
            let title = item.attributedTitle?.string.replacingOccurrences(of: "\t", with: "  ") ?? item.title
            lines.append(indent + (item.isEnabled ? "" : "(off) ") + title + (item.submenu != nil ? " ▸" : ""))
            if let submenu = item.submenu {
                outline(submenu, indent: indent + "    ", into: &lines)
            }
        }
    }

    // MARK: Ícono

    private func updateIcon() {
        guard let button = item.button else {
            return
        }
        let image = NSImage(systemSymbolName: "network", accessibilityDescription: "Puertos")
        image?.isTemplate = true
        button.image = image
        button.imagePosition = .imageLeft
        let base: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular),
            .foregroundColor: NSColor.labelColor
        ]
        let title = NSMutableAttributedString(string: " \(spec.devCount)", attributes: base)
        if spec.alert {
            title.append(
                NSAttributedString(
                    string: " ●",
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 7),
                        .foregroundColor: NSColor.systemRed,
                        .baselineOffset: 4
                    ]
                )
            )
        }
        button.attributedTitle = title
    }

    // MARK: Menú

    private func rebuildMenu() {
        menu.removeAllItems()
        for entry in spec.entries {
            menu.addItem(makeItem(entry))
        }
    }

    private func makeItem(_ entry: PortMenuEntry) -> NSMenuItem {
        switch entry {
        case .separator:
            return .separator()
        case .header(let title):
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            item.attributedTitle = NSAttributedString(
                string: title,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                    .foregroundColor: NSColor.secondaryLabelColor
                ]
            )
            return item
        case .title(let label):
            let item = NSMenuItem(title: PortMenuBuilder.plain(label), action: nil, keyEquivalent: "")
            item.isEnabled = false
            item.attributedTitle = attributed(label)
            return item
        case .info(let text, let mono):
            let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
            item.isEnabled = false
            item.attributedTitle = NSAttributedString(
                string: text,
                attributes: [
                    .font: mono
                        ? NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
                        : NSFont.systemFont(ofSize: 12),
                    .foregroundColor: NSColor.secondaryLabelColor
                ]
            )
            return item
        case .action(let title, let hint, let action):
            let item = NSMenuItem(title: title, action: #selector(runAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = ActionBox(action)
            if let hint = hint {
                let style = NSMutableParagraphStyle()
                style.tabStops = [NSTextTab(textAlignment: .right, location: 280)]
                let text = NSMutableAttributedString(
                    string: title + "\t",
                    attributes: [.font: NSFont.menuFont(ofSize: 0), .paragraphStyle: style]
                )
                text.append(
                    NSAttributedString(
                        string: hint,
                        attributes: [
                            .font: NSFont.menuFont(ofSize: 11),
                            .foregroundColor: NSColor.secondaryLabelColor,
                            .paragraphStyle: style
                        ]
                    )
                )
                item.attributedTitle = text
            }
            return item
        case .row(let label, let children):
            let item = NSMenuItem(title: PortMenuBuilder.plain(label), action: nil, keyEquivalent: "")
            item.attributedTitle = attributed(label)
            item.submenu = submenu(children)
            return item
        case .group(let title, let detail, let children):
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let text = NSMutableAttributedString(
                string: title,
                attributes: [.font: NSFont.menuFont(ofSize: 0)]
            )
            text.append(
                NSAttributedString(
                    string: "  " + detail,
                    attributes: [
                        .font: NSFont.menuFont(ofSize: 0),
                        .foregroundColor: NSColor.secondaryLabelColor
                    ]
                )
            )
            item.attributedTitle = text
            item.submenu = submenu(children)
            return item
        }
    }

    private func submenu(_ children: [PortMenuEntry]) -> NSMenu {
        let sub = NSMenu()
        sub.autoenablesItems = false
        for child in children {
            sub.addItem(makeItem(child))
        }
        return sub
    }

    /// Punto de estado, puerto, texto y badges con colores de sistema.
    private func attributed(_ label: PortRowLabel) -> NSAttributedString {
        let font = NSFont.menuFont(ofSize: 0)
        let result = NSMutableAttributedString(
            string: label.running ? "●  " : "○  ",
            attributes: [
                .font: NSFont.systemFont(ofSize: 9),
                .foregroundColor: label.running ? NSColor.systemGreen : NSColor.tertiaryLabelColor,
                .baselineOffset: 1
            ]
        )
        result.append(
            NSAttributedString(
                string: label.port.padding(toLength: 5, withPad: " ", startingAt: 0) + " ",
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: font.pointSize, weight: .semibold)
                ]
            )
        )
        result.append(NSAttributedString(string: label.text, attributes: [.font: font]))
        if let dim = label.dim {
            result.append(
                NSAttributedString(
                    string: " " + dim,
                    attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]
                )
            )
        }
        if let quote = label.quote {
            result.append(
                NSAttributedString(
                    string: " «\(PortFormat.truncate(quote, to: 40))»",
                    attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]
                )
            )
        }
        for badge in label.badges {
            let color = badge == "LAN" ? NSColor.systemOrange : NSColor.systemRed
            result.append(
                NSAttributedString(
                    string: "  " + badge,
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 9.5, weight: .bold),
                        .foregroundColor: color
                    ]
                )
            )
        }
        return result
    }

    // MARK: Acciones de solo lectura

    /// `representedObject` solo admite clases; este envoltorio lleva el enum.
    private final class ActionBox: NSObject {
        let action: PortAction
        init(_ action: PortAction) {
            self.action = action
        }
    }

    @objc private func runAction(_ sender: NSMenuItem) {
        guard let action = (sender.representedObject as? ActionBox)?.action else {
            return
        }
        switch action {
        case .openURL(let url):
            if let target = URL(string: url) {
                NSWorkspace.shared.open(target)
            }
        case .copy(let text):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        case .revealInFinder(let path):
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
        case .refresh:
            refresh()
        case .pin(let request):
            registry.pin(request)
            respec()
        case .unpin(let id):
            registry.unpin(id: id)
            respec()
        case .kill(let ref):
            confirm(ref, verb: "Matar") { [weak self] in self?.kill(ref) }
        case .forceKill(let ref):
            confirm(ref, verb: "Forzar") { [weak self] in self?.forceKill(ref) }
        case .brew(let verb, let formula, let ref):
            confirm(ref, verb: verb == "restart" ? "Reiniciar" : "Detener") { [weak self] in self?.brew(verb: verb, formula: formula) }
        case .launch(let id):
            launch(recordId: id)
        case .toggleAutoRestart(let id):
            if let record = registry.record(id: id) {
                registry.setAutoRestart(id: id, to: record.autoRestart != true)
                supervisor.reset(id)
                respec()
            }
        case .editCommand(let id):
            edit(recordId: id, title: "Editar comando", field: { $0.commandLine }) { [registry] id, text in
                registry.setCommand(id: id, to: text).map { _ in () }
            }
        case .editURL(let id):
            edit(recordId: id, title: "Editar URL", field: { $0.openURL ?? "" }) { [registry] id, text in
                registry.setURL(id: id, to: text).map { _ in () }
            }
        case .relaunchBackground(let ref):
            relaunchInBackground(ref)
        case .restart(let ref, let id):
            confirm(ref, verb: "Reiniciar") { [weak self] in self?.restart(ref, recordId: id) }
        case .viewLog(let path):
            if FileManager.default.fileExists(atPath: path) {
                NSWorkspace.shared.open(URL(fileURLWithPath: path))
            } else {
                tell("Sin log todavía", "\(path) no existe: la app aún no lanzó este proyecto.")
            }
        case .openLogsFolder:
            let directory = PortLogs.directory(home: env.home)
            try? FileManager.default.createDirectory(
                atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            NSWorkspace.shared.open(URL(fileURLWithPath: directory))
        }
    }

    // MARK: Editar

    /// NSAlert con un campo de texto; si el registro rechaza lo escrito, lo dice y vuelve a preguntar.
    private func edit(
        recordId: UUID,
        title: String,
        field: (ProjectRecord) -> String,
        apply: (UUID, String) -> Result<Void, PortEditError>
    ) {
        guard let record = registry.record(id: recordId) else {
            return
        }
        var text = field(record)
        var message = record.name + " · " + PortFormat.shortPath(record.cwd, home: env.home)
        while true {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = message
            let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 440, height: 24))
            input.stringValue = text
            input.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            alert.accessoryView = input
            alert.addButton(withTitle: "Guardar")
            alert.addButton(withTitle: "Cancelar")
            alert.window.initialFirstResponder = input
            guard alert.runModal() == .alertFirstButtonReturn else {
                return
            }
            text = input.stringValue
            switch apply(recordId, text) {
            case .success:
                respec()
                return
            case .failure(let error):
                message = error.message
            }
        }
    }

    // MARK: Lanzar y reiniciar

    /// Lanza desde el registro y, si no abre su puerto en 20 s, avisa con «Ver log».
    private func launch(recordId: UUID) {
        guard let record = registry.record(id: recordId) else {
            return
        }
        let logs = PortLogs.directory(home: env.home)
        supervisor.reset(recordId)
        actionQueue.async { [weak self] in
            self?.start(record, logsDirectory: logs)
            DispatchQueue.main.async { self?.refresh() }
        }
    }

    /// Spawn, adopción y espera del puerto; el aviso de fallo lleva la acción «Ver log».
    private func start(_ record: ProjectRecord, logsDirectory: String) {
        do {
            let launched = try PortLauncher.spawn(record: record, logsDirectory: logsDirectory)
            registry.markLaunched(id: record.id, identity: launched.identity)
            let outcome = PortLauncher.awaitStart(launched, expectedPorts: record.expectedPorts)
            switch outcome {
            case .listening, .alive:
                break
            case .exited, .timeout:
                Notifier.shared.notify(
                    title: "\(record.name) no arrancó",
                    body: PortLauncher.describe(outcome, record: record),
                    logPath: launched.log
                )
            }
        } catch {
            Notifier.shared.notify(title: "No se pudo lanzar \(record.name)", body: "\(error)")
        }
    }

    /// Proceso de una terminal ajena: tras confirmar, se cierra y se lanza en segundo plano con log.
    /// Lo relanzado queda adoptado (`managed`). No se abre Terminal.app.
    private func relaunchInBackground(_ ref: PortRowRef) {
        guard let row = rows.first(where: { $0.id == ref.id }), let request = row.pinRequest else {
            tell("Ya no está", "Nada escucha ya en :\(ref.port).")
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "¿Relanzar \(request.name) en segundo plano?"
        alert.informativeText = "Cierra el proceso de :\(ref.port) que corre en su terminal y lo lanza de nuevo sin terminal, con "
            + "`\(request.commandLine)` en \(PortFormat.shortPath(request.cwd, home: env.home)). Su salida irá a un log. "
            + "La terminal original se queda sin ese proceso."
        alert.addButton(withTitle: "Relanzar")
        alert.addButton(withTitle: "Cancelar")
        guard alert.runModal() == .alertFirstButtonReturn else {
            return
        }
        let record = row.record(in: registry.records) ?? registry.register(request, source: .inferred)
        restart(ref, recordId: record.id)
    }

    /// Relanzado del supervisor: spawn y adopción sin esperar; el supervisor vigila los 20 s.
    private func spawnForSupervisor(_ record: ProjectRecord) -> Bool {
        do {
            let launched = try PortLauncher.spawn(record: record, logsDirectory: PortLogs.directory(home: env.home))
            registry.markLaunched(id: record.id, identity: launched.identity)
            return true
        } catch {
            return false
        }
    }

    private func restart(_ ref: PortRowRef, recordId: UUID) {
        guard let row = rows.first(where: { $0.id == ref.id }), var record = registry.record(id: recordId) else {
            tell("Ya no está", "Nada escucha ya en :\(ref.port).")
            return
        }
        if record.expectedPorts.isEmpty {
            record.expectedPorts = row.ports
        }
        let logs = PortLogs.directory(home: env.home)
        supervisor.manualStop(record.id, releaseManaged: false)
        let managed = managedIdentities
        actionQueue.async { [weak self] in
            switch PortLauncher.restart(row: row, record: record, managed: managed, logsDirectory: logs) {
            case .restarted(let launched):
                self?.registry.markLaunched(id: record.id, identity: launched.identity)
                DispatchQueue.main.async { self?.supervisor.reset(record.id) }
                let outcome = PortLauncher.awaitStart(launched, expectedPorts: record.expectedPorts)
                if outcome == .exited || outcome == .timeout {
                    Notifier.shared.notify(
                        title: "\(record.name) no arrancó", body: PortLauncher.describe(outcome, record: record),
                        logPath: launched.log
                    )
                }
            case .stillOpen(let plan):
                DispatchQueue.main.async { self?.stubborn[ref.id] = plan }
                self?.tell("No cerró a los 5 s", "El puerto :\(ref.port) sigue abierto: usa Forzar (SIGKILL) y vuelve a reiniciar.")
            case .refused(let reason), .failed(let reason):
                self?.tell("No se pudo reiniciar :\(ref.port)", reason)
            }
            DispatchQueue.main.async { self?.refresh() }
        }
    }

    // MARK: Matar

    /// Lo que la app lanzó: único líder de grupo al que se le hace killpg sin ser hijo de una shell con TTY.
    private var managedIdentities: Set<ProcIdentity> {
        Set(registry.records.compactMap { $0.managed })
    }

    private func confirm(_ ref: PortRowRef, verb: String, then run: @escaping () -> Void) {
        guard !ref.confirm.isEmpty else {
            run()
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "¿\(verb) \(ref.name) en :\(ref.port)?"
        alert.informativeText = "Pide confirmación porque " + ref.confirm.joined(separator: "; ") + "."
        alert.addButton(withTitle: verb)
        alert.addButton(withTitle: "Cancelar")
        if alert.runModal() == .alertFirstButtonReturn {
            run()
        }
    }

    private func tell(_ title: String, _ text: String) {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = text
            alert.runModal()
        }
    }

    /// SIGTERM al grupo del launcher; si a los 5 s el puerto sigue abierto, la fila ofrece Forzar.
    private func kill(_ ref: PortRowRef) {
        guard let row = rows.first(where: { $0.id == ref.id }) else {
            tell("Ya no está", "Nada escucha ya en :\(ref.port).")
            return
        }
        let managed = managedIdentities
        if let record = row.record(in: registry.records) {
            supervisor.manualStop(record.id)
        }
        actionQueue.async { [weak self] in
            let table = LiveProcessTable()
            let plan = PortKill.plan(row: row, table: table, managed: managed)
            let report = PortKill.signal(SIGTERM, plan: plan, table: table)
            if plan.mode == .refused || !report.failed.isEmpty {
                self?.tell("No se pudo matar :\(ref.port)", (plan.mode == .refused ? plan.reason : report.failed.joined(separator: "\n")))
                return
            }
            let closed = PortKill.waitForClose(plan: plan, table: table)
            DispatchQueue.main.async {
                if closed {
                    self?.stubborn[ref.id] = nil
                } else {
                    self?.stubborn[ref.id] = plan
                }
                self?.refresh()
            }
        }
    }

    /// SIGKILL a los mismos miembros que guardó el plan, con la identidad reverificada.
    private func forceKill(_ ref: PortRowRef) {
        guard let plan = stubborn[ref.id] else {
            return
        }
        actionQueue.async { [weak self] in
            let table = LiveProcessTable()
            let report = PortKill.signal(SIGKILL, plan: plan, table: table)
            if !report.failed.isEmpty {
                self?.tell("No se pudo forzar :\(ref.port)", report.failed.joined(separator: "\n"))
            }
            _ = PortKill.waitForClose(plan: plan, table: table, timeout: 2)
            DispatchQueue.main.async {
                self?.stubborn[ref.id] = nil
                self?.refresh()
            }
        }
    }

    private func brew(verb: String, formula: String) {
        guard let brew = PortBrew.executable() else {
            tell("brew no encontrado", "No existe /opt/homebrew/bin/brew ni /usr/local/bin/brew.")
            return
        }
        actionQueue.async { [weak self] in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: brew)
            process.arguments = PortBrew.arguments(verb, formula: formula)
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            do {
                try process.run()
            } catch {
                self?.tell("brew services \(verb) \(formula)", "\(error)")
                return
            }
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            if process.terminationStatus != 0 {
                self?.tell("brew services \(verb) \(formula) falló", output)
            }
            DispatchQueue.main.async { self?.refresh() }
        }
    }
}
