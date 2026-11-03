import AppKit

/// Tercer ítem de la barra: `RAM 78% · SW 86%` y un panel de vidrio con memoria, CPU, GPU, temperatura y procesos.
final class SystemStatsController: NSObject {
    /// Con el panel cerrado basta un pulso lento; abierto, 2 s para que las gráficas se muevan.
    static let closedInterval: TimeInterval = 10
    static let openInterval: TimeInterval = 2

    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let sampler = SystemSampler()
    private let panel = SystemPanelUI()
    private var history = SystemHistory()
    private var snapshot: SystemSnapshot?
    private var alertGate = SystemAlertGate()
    private var timer: Timer?

    override init() {
        super.init()
        item.autosaveName = "CuotaIASistema"
        item.button?.target = self
        item.button?.action = #selector(clicked(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        let image = NSImage(systemSymbolName: "memorychip", accessibilityDescription: "Sistema")
            ?? NSImage(systemSymbolName: "cpu", accessibilityDescription: "Sistema")
        image?.isTemplate = true
        item.button?.image = image
        item.button?.imagePosition = .imageLeft
        panel.onClose = { [weak self] in
            self?.sampler.resetProcessBaseline()
            self?.schedule(SystemStatsController.closedInterval)
        }

        // Muestra base: la CPU necesita dos lecturas para tener delta.
        snapshot = sampler.sample()
        schedule(SystemStatsController.closedInterval)
    }

    private func schedule(_ interval: TimeInterval) {
        timer?.invalidate()
        // Modo `.common`: el default se pausa mientras hay seguimiento de eventos.
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Los procesos solo se recorren con el panel abierto (o al abrirlo, para tener base de CPU).
    private func tick(forceProcesses: Bool = false) {
        let current = sampler.sample(includeProcesses: forceProcesses || panel.isOpen)
        snapshot = current
        history.record(current)
        updateTitle(current)
        for alert in SystemStatsSpec.alerts(current, gate: &alertGate, now: current.date) {
            Notifier.shared.notify(title: alert.title, body: alert.body)
        }
        if panel.isOpen { panel.update(snapshot: current, history: history) }
    }

    private func updateTitle(_ snapshot: SystemSnapshot) {
        var attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular),
            .foregroundColor: NSColor.labelColor
        ]
        switch SystemStatsSpec.worstLevel(snapshot) {
        case .ok: break
        case .warn: attributes[.foregroundColor] = NSColor.systemOrange
        case .crit: attributes[.foregroundColor] = NSColor.systemRed
        }
        item.button?.attributedTitle = NSAttributedString(
            string: " " + SystemStatsSpec.barText(snapshot),
            attributes: attributes
        )
    }

    /// Abre el panel sin pasar por el clic, para inspeccionarlo desde la línea de comandos.
    func openPanel() {
        guard let button = item.button else { return }
        tick(forceProcesses: true)
        panel.update(snapshot: snapshot!, history: history, animated: false)
        panel.show(relativeTo: button, item: item)
        schedule(SystemStatsController.openInterval)
    }

    /// Ventana del panel, para el modo demo.
    var panelWindow: NSWindow? { panel.window }

    @objc private func clicked(_ sender: Any?) {
        guard let button = item.button, let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp {
            let menu = NSMenu()
            menu.addItem(withTitle: "Abrir Monitor de Actividad", action: #selector(openActivityMonitor), keyEquivalent: "").target = self
            menu.addItem(NSMenuItem.separator())
            menu.addItem(withTitle: "Salir", action: #selector(quit), keyEquivalent: "q").target = self
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: 0), in: button)
            return
        }
        // Alterna: si el panel ya está abierto (o este mismo clic lo cerró al quitarle el foco), cierra.
        if panel.isOpen || panel.closedByCurrentClick {
            panel.dismiss()
            return
        }
        openPanel()
    }

    @objc private func openActivityMonitor() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
    }

    @objc private func quit() { NSApp.terminate(nil) }
}
