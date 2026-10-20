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
            let rows = (try? LivePortSource().snapshot()).map {
                PortModel.rows(snapshot: $0, containers: [], env: environment)
            } ?? []
            self.registry.observe(rows: rows)
            // Se pinta primero con lo ya sondeado y luego con lo que traiga la sonda.
            let cached = PortProbe.cached(rows, cache: self.probeCache)
            self.publish(rows, cached, environment, done: false)
            let probes = PortProbe.probeAll(rows, cache: self.probeCache)
            self.publish(rows, probes, environment, done: true)
        }
    }

    private func publish(_ rows: [PortRow], _ probes: [String: ProbeResult], _ environment: PortEnvironment, done: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if done {
                self.isScanning = false
            }
            self.rows = rows
            self.probes = probes
            self.env = environment
            self.respec()
        }
    }

    /// Rearma el spec con el último snapshot y los registros vigentes.
    private func respec() {
        apply(PortMenuBuilder.build(rows: rows, probes: probes, records: registry.records, env: env))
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
        }
    }
}
