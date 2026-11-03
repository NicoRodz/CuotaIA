import AppKit

/// Barra de progreso coloreada que representa el consumo de una cuota.
final class ProgressView: NSView {
    var percent: Double = 0 {
        didSet { needsDisplay = true }
    }

    var severity: Severity = .normal {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = NSRect(origin: .zero, size: bounds.size)
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3).fill()

        let width = rect.width * CGFloat(min(100, max(0, percent)) / 100)
        switch severity {
        case .normal: NSColor.controlAccentColor.setFill()
        case .warning: NSColor.systemOrange.setFill()
        case .critical: NSColor.systemRed.setFill()
        }
        NSBezierPath(
            roundedRect: NSRect(x: 0, y: 0, width: width, height: rect.height),
            xRadius: 3,
            yRadius: 3
        ).fill()
    }
}

/// Construye y presenta el panel emergente de estado y acciones.
final class PanelUI: NSObject {
    private static let rowWidth = PanelChrome.rowWidth

    var onRefresh: (() -> Void)?
    private let login = LoginItem()
    private let glass: NSView
    private let content = NSStackView()
    private var presenter: PanelPresenter?
    /// La línea de estado del anclaje, para poder reescribirla sin rearmar el pie del panel.
    private weak var anclaEstadoField: NSTextField?

    override init() {
        glass = PanelChrome.makeRoot(glass: true, appearance: nil)
        super.init()
        PanelChrome.installContent(content, in: glass)
        presenter = PanelPresenter(glass: glass)
    }

    private init(glass: NSView) {
        self.glass = glass
        super.init()
        PanelChrome.installContent(content, in: glass)
    }

    /// Abre el panel centrado y separado del botón de la barra de estado.
    func show(relativeTo button: NSView, item: NSStatusItem) {
        presenter?.show(relativeTo: button, item: item)
    }

    /// Reconstruye las tarjetas a partir de los snapshots más recientes.
    func update(providers: [QuotaProvider], snapshots: [String: Snapshot]) {
        populate(providers: providers, snapshots: snapshots)
        layoutPanel()
    }

    private func populate(providers: [QuotaProvider], snapshots: [String: Snapshot]) {
        content.arrangedSubviews.forEach {
            content.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }

        let shown = providers.filter {
            if case .notInstalled = $0.availability { return false }
            return snapshots[$0.id] != nil
        }
        for (index, provider) in shown.enumerated() {
            guard let snapshot = snapshots[provider.id] else { continue }
            if index > 0 { content.addArrangedSubview(separator()) }
            content.addArrangedSubview(card(provider: provider, snapshot: snapshot))
        }
        if !shown.isEmpty { content.addArrangedSubview(separator()) }
        content.addArrangedSubview(footer())
    }

    /// Captura la jerarquía de vistas del panel sin mostrar ninguna ventana.
    static func render(providers: [QuotaProvider], snapshots: [String: Snapshot], to url: URL) throws
        -> [(url: URL, size: NSSize)] {
        // El panel dibuja el estado del anclaje desde la caché y la rellena de forma asíncrona. Acá
        // no hay run loop que reciba esa respuesta, así que se sondea en línea antes de capturar.
        VentanaAncla.prepararEstado()
        let appearances: [(String, NSAppearance.Name)] = [("light", .aqua), ("dark", .darkAqua)]
        return try appearances.map { suffix, name in
            let appearance = NSAppearance(named: name)!
            let root = PanelChrome.makeRoot(glass: false, appearance: appearance)
            let ui = PanelUI(glass: root)
            ui.populate(providers: providers, snapshots: snapshots)
            let output = PanelChrome.renderURL(from: url, suffix: suffix)
            let size = try PanelChrome.snapshotPNG(root: root, appearance: appearance, to: output)
            return (output, size)
        }
    }

    private func layoutPanel() {
        presenter?.layout()
    }

    private func card(provider: QuotaProvider, snapshot: Snapshot) -> NSView {
        let box = vertical(spacing: 10)
        let title = horizontal()
        let name = label(provider.displayName, size: 14, weight: .semibold)
        let plan = label(snapshot.plan ?? "", size: 11, color: .secondaryLabelColor)
        if let mark = iconView(for: provider) {
            title.addArrangedSubview(mark)
            title.setCustomSpacing(6, after: mark)
        }
        title.addArrangedSubview(name)
        title.addArrangedSubview(expander())
        title.addArrangedSubview(plan)
        box.addArrangedSubview(title)
        box.setCustomSpacing(6, after: title)

        if let status = statusMessage(provider: provider, snapshot: snapshot) {
            box.addArrangedSubview(label(status, size: 11, color: .tertiaryLabelColor))
        }
        if let short = snapshot.short { box.addArrangedSubview(headline(short)) }
        if let week = snapshot.week { box.addArrangedSubview(window("Semana", window: week)) }
        for detail in snapshot.details { box.addArrangedSubview(detailRow(detail)) }
        return box
    }

    /// Resume el último fallo sin ocultar las ventanas obtenidas correctamente.
    private func statusMessage(provider: QuotaProvider, snapshot: Snapshot) -> String? {
        if case .needsLogin = provider.availability {
            return "sesión expirada · abre claude o codex"
        }
        if case .noAccount(let message) = provider.availability {
            return message
        }
        guard let error = snapshot.error else { return nil }
        if error.isRateLimited {
            let seconds = max(0, snapshot.retryAt?.timeIntervalSinceNow ?? 0)
            let minutes = max(1, Int(ceil(seconds / 60)))
            return "sin actualizar · reintenta en \(minutes) min"
        }
        if let fetchedAt = snapshot.fetchedAt {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "es_CL")
            formatter.dateFormat = "HH:mm"
            return "sin conexión · última lectura \(formatter.string(from: fetchedAt))"
        }
        return "sin conexión"
    }

    private func headline(_ window: QuotaWindow) -> NSView {
        let box = vertical(spacing: 4)
        let line = horizontal()
        let value = label(String(format: "%.0f%%", window.percent), size: 32, weight: .light, mono: true)
        let name = label("5 horas", size: 11, color: .secondaryLabelColor)
        line.addArrangedSubview(value)
        line.addArrangedSubview(expander())
        line.addArrangedSubview(name)
        box.addArrangedSubview(line)
        box.addArrangedSubview(progress(window))
        box.addArrangedSubview(resetLabel(window.resetsAt))
        return box
    }

    private func window(_ name: String, window: QuotaWindow) -> NSView {
        let box = vertical(spacing: 4)
        let line = horizontal()
        line.addArrangedSubview(label(name, size: 12))
        line.addArrangedSubview(expander())
        line.addArrangedSubview(label(String(format: "%.0f%%", window.percent), size: 12, mono: true))
        box.addArrangedSubview(line)
        box.addArrangedSubview(progress(window))
        box.addArrangedSubview(resetLabel(window.resetsAt))
        return box
    }

    /// Dibuja el mismo símbolo que la barra de menús, para identificar la tarjeta de un vistazo.
    private func iconView(for provider: QuotaProvider) -> NSView? {
        guard let image = ProviderIcon.image(for: provider.id, pointSize: 13, weight: .medium) else {
            return nil
        }
        let view = NSImageView(image: image)
        view.contentTintColor = .labelColor
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(equalToConstant: 16),
            view.heightAnchor.constraint(equalToConstant: 16)
        ])
        return view
    }

    /// Sub-límite de la ventana semanal, con su propia barra para que se vea cuánto lleva.
    private func detailRow(_ detail: QuotaDetail) -> NSView {
        let indent: CGFloat = 12
        let width = PanelUI.rowWidth - indent

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: width).isActive = true
        row.addArrangedSubview(label(detail.label, size: 11, color: .secondaryLabelColor))
        row.addArrangedSubview(expander())
        row.addArrangedSubview(
            label(
                String(format: "%.0f%%", detail.percent),
                size: 11,
                color: .secondaryLabelColor,
                mono: true
            )
        )

        let bar = ProgressView()
        bar.percent = detail.percent
        bar.severity = Severity(percent: detail.percent)
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.heightAnchor.constraint(equalToConstant: 4).isActive = true
        bar.widthAnchor.constraint(equalToConstant: width).isActive = true

        let column = NSStackView()
        column.orientation = .vertical
        column.spacing = 4
        column.alignment = .leading
        column.translatesAutoresizingMaskIntoConstraints = false
        column.widthAnchor.constraint(equalToConstant: width).isActive = true
        column.addArrangedSubview(row)
        column.addArrangedSubview(bar)

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.widthAnchor.constraint(equalToConstant: indent).isActive = true
        let indented = horizontal()
        indented.addArrangedSubview(spacer)
        indented.addArrangedSubview(column)
        return indented
    }

    private func progress(_ window: QuotaWindow) -> ProgressView {
        let progress = ProgressView()
        progress.percent = window.percent
        progress.severity = Severity(percent: window.percent)
        progress.translatesAutoresizingMaskIntoConstraints = false
        progress.heightAnchor.constraint(equalToConstant: 6).isActive = true
        progress.widthAnchor.constraint(equalToConstant: PanelUI.rowWidth).isActive = true
        return progress
    }

    private func resetLabel(_ date: Date?) -> NSTextField {
        let reset = label(resetText(date), size: 11, color: .tertiaryLabelColor)
        reset.alignment = .right
        reset.translatesAutoresizingMaskIntoConstraints = false
        reset.widthAnchor.constraint(equalToConstant: PanelUI.rowWidth).isActive = true
        return reset
    }

    private func resetText(_ date: Date?) -> String {
        guard let date = date else { return "" }
        let calendar = Calendar.current
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "es_CL")
        if calendar.isDateInToday(date) {
            formatter.dateFormat = "HH:mm"
            return "hasta las \(formatter.string(from: date))"
        }
        if calendar.isDateInTomorrow(date) {
            formatter.dateFormat = "HH:mm"
            return "hasta mañana \(formatter.string(from: date))"
        }
        formatter.dateFormat = "EEE d MMM"
        return "hasta el \(formatter.string(from: date).replacingOccurrences(of: ".", with: ""))"
    }

    private func footer() -> NSView {
        let box = vertical(spacing: 10)
        let loginRow = horizontal()
        loginRow.addArrangedSubview(label("Abrir al iniciar sesión", size: 12))
        loginRow.addArrangedSubview(expander())
        let toggle = NSSwitch()
        toggle.target = self
        toggle.action = #selector(toggleLogin(_:))
        toggle.state = login.enabled ? .on : .off
        loginRow.addArrangedSubview(toggle)
        box.addArrangedSubview(loginRow)

        // El interruptor del anclaje está fuera del panel a propósito mientras se evalúa la
        // función. La vía en uso es el LaunchAgent del extra, y tener las dos disponibles
        // invita a dejar dos escritores sobre el mismo estado en disco, lo que ensucia la
        // única evidencia que sirve para decidir: el log de anclajes. La línea de estado sí
        // se queda, porque responde la pregunta que el panel no podía responder — si el
        // anclaje está activo y por cuál vía. `toggleAncla` sigue disponible para reponerlo.
        box.addArrangedSubview(anclaEstado())
        box.setCustomSpacing(4, after: loginRow)

        let actions = horizontal()
        let refresh = button("Actualizar", action: #selector(refresh))
        let quit = button("Salir", action: #selector(quit))
        actions.addArrangedSubview(refresh)
        actions.addArrangedSubview(expander())
        actions.addArrangedSubview(quit)
        box.addArrangedSubview(actions)
        return box
    }

    /// Línea que dice por cuál de las dos vías está activo el anclaje.
    ///
    /// El interruptor de arriba solo refleja la vía nativa; el LaunchAgent del script vive fuera de
    /// `UserDefaults` y no aparece ahí. Sin esta línea, quien tiene el agente cargado ve el
    /// interruptor apagado y concluye que la rejilla no se está sosteniendo.
    private func anclaEstado() -> NSTextField {
        let estado = VentanaAncla.estadoConocido
        let field = label(
            estado?.texto ?? "Comprobando por qué vía está el anclaje…",
            size: 11,
            color: .tertiaryLabelColor
        )
        field.maximumNumberOfLines = 0
        field.lineBreakMode = .byWordWrapping
        field.preferredMaxLayoutWidth = PanelUI.rowWidth
        field.translatesAutoresizingMaskIntoConstraints = false
        field.widthAnchor.constraint(equalToConstant: PanelUI.rowWidth).isActive = true
        anclaEstadoField = field
        refrescarAnclaEstado()
        return field
    }

    /// Detectar el LaunchAgent exige lanzar `launchctl`: se pregunta en una cola de fondo y el panel
    /// se reajusta cuando llega la respuesta, en vez de bloquear la apertura.
    private func refrescarAnclaEstado() {
        VentanaAncla.refrescarEstado { [weak self] estado in
            guard let self = self, let field = self.anclaEstadoField else { return }
            field.stringValue = estado.texto
            self.layoutPanel()
        }
    }

    private func separator() -> NSView { PanelChrome.separator() }

    private func vertical(spacing: CGFloat) -> NSStackView { PanelChrome.vertical(spacing: spacing) }

    private func horizontal() -> NSStackView { PanelChrome.horizontal() }

    private func expander() -> NSView { PanelChrome.expander() }

    private func label(
        _ text: String,
        size: CGFloat,
        weight: NSFont.Weight = .regular,
        color: NSColor = .labelColor,
        mono: Bool = false
    ) -> NSTextField {
        PanelChrome.label(text, size: size, weight: weight, color: color, mono: mono)
    }

    private func button(_ title: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.isBordered = false
        button.contentTintColor = .controlAccentColor
        return button
    }

    /// Indica si el panel está en pantalla, para que el ítem de la barra pueda alternarlo.
    var isOpen: Bool { presenter?.isOpen ?? false }

    /// Indica si el panel se acaba de cerrar por el clic que está en curso.
    var closedByCurrentClick: Bool { presenter?.closedByCurrentClick ?? false }

    /// Cierra el panel desde fuera de la clase.
    func dismiss() { presenter?.dismiss() }

    func menu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: "Actualizar", action: #selector(refresh), keyEquivalent: "r").target = self
        menu.addItem(withTitle: "Abrir al iniciar sesión", action: #selector(toggleLogin(_:)), keyEquivalent: "").target = self
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "Salir", action: #selector(quit), keyEquivalent: "q").target = self
        return menu
    }

    @objc private func refresh() { onRefresh?() }

    @objc private func toggleLogin(_ sender: NSButton) {
        login.setEnabled(sender.state == .on)
        sender.state = login.enabled ? .on : .off
    }

    @objc private func toggleAncla(_ sender: NSButton) {
        VentanaAncla.habilitada = sender.state == .on
        refrescarAnclaEstado()
    }

    @objc private func quit() { NSApp.terminate(nil) }
}
