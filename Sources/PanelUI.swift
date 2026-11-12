import AppKit

/// Barra de progreso coloreada que representa el consumo de una cuota.
final class ProgressView: NSView {
    var percent: Double = 0 {
        didSet { needsDisplay = true }
    }

    var severity: Severity = .normal {
        didSet { needsDisplay = true }
    }

    /// Fracción de la ventana ya transcurrida: dónde estaría el uso si fuera parejo.
    var tickFraction: Double? {
        didSet { needsDisplay = true }
    }

    /// Cuánto sobresale la marca de ritmo por arriba y por abajo de la barra. La vista se pide más
    /// alta que la barra en esa cantidad para que la marca no se recorte.
    static let tickOverhang: CGFloat = 2

    override func draw(_ dirtyRect: NSRect) {
        let inset = tickFraction == nil ? 0 : ProgressView.tickOverhang
        let rect = NSRect(x: 0, y: inset, width: bounds.width, height: bounds.height - 2 * inset)
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3).fill()

        let width = rect.width * CGFloat(min(100, max(0, percent)) / 100)
        switch severity {
        case .normal: NSColor.controlAccentColor.setFill()
        case .warning: NSColor.systemOrange.setFill()
        case .critical: NSColor.systemRed.setFill()
        }
        NSBezierPath(
            roundedRect: NSRect(x: 0, y: rect.minY, width: width, height: rect.height),
            xRadius: 3,
            yRadius: 3
        ).fill()

        // Marca de ritmo en `labelColor` (se lee sobre el relleno y sobre el fondo), resuelto aquí
        // dentro de `draw` para que siga al tema.
        if let fraction = tickFraction {
            let x = min(max(rect.width * CGFloat(fraction), 1), rect.width - 1)
            NSColor.labelColor.setFill()
            NSRect(x: x - 1, y: 0, width: 2, height: bounds.height).fill()
        }
    }
}

/// Construye y presenta el panel emergente de estado y acciones.
final class PanelUI: NSObject {
    private static let rowWidth = PanelChrome.rowWidth

    /// Lo que el panel necesita de afuera además de los snapshots: el reloj, cuándo toca la
    /// próxima lectura y el ritmo reciente de cada cuenta (pp/h de la ventana de 5 h).
    struct Context {
        var now: Date
        var nextRead: Date?
        var shortRates: [String: Double] = [:]
        var cycle: TimeInterval = 300
        /// Pulso de cada cuenta (nil o ausente = la fila se oculta) y sus últimas 3 h de `s`.
        var pulses: [String: UsageMath.Pulse] = [:]
        var pulseSeries: [String: [TimedSample]] = [:]
    }

    /// Estado del bloque Historial. Vive en `UserDefaults`: abierto por defecto.
    static let historyOpenKey = "historialAbierto"
    static let historyRangeKey = "historialRango"

    static var historyOpen: Bool {
        get { UserDefaults.standard.object(forKey: historyOpenKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: historyOpenKey) }
    }

    static var historyRange: UsageMath.ChartRange {
        get {
            UsageMath.ChartRange(rawValue: UserDefaults.standard.integer(forKey: historyRangeKey)) ?? .day
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: historyRangeKey) }
    }

    var onRefresh: (() -> Void)?
    private var lastProviders: [QuotaProvider] = []
    private var lastSnapshots: [String: Snapshot] = [:]
    private var lastContext = Context(now: Date())
    /// Proyecciones en rojo: la histéresis del color necesita recordar la lectura anterior.
    private var overLatch = Set<String>()
    /// Historial reducido de la cuenta que muestra el bloque Historial, por rango. Se lee del jsonl
    /// una vez al abrir (y al llegar una lectura nueva), en cola de fondo.
    private var historySeries: [UsageMath.ChartRange: UsageMath.ChartSeries]?
    private var historyGeneration = 0
    /// Rango elegido en la selección actual (en memoria; se persiste al cambiarlo).
    private var historyRange = PanelUI.historyRange
    /// Solo el renderizador lo fija, para no depender de las preferencias del usuario.
    private var historyOpenOverride: Bool?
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
        reloadHistory()
        tick()
        presenter?.show(relativeTo: button, item: item)
    }

    /// Reconstruye las tarjetas a partir de los snapshots más recientes.
    func update(providers: [QuotaProvider], snapshots: [String: Snapshot], context: Context) {
        lastProviders = providers
        lastSnapshots = snapshots
        lastContext = context
        populate(providers: providers, snapshots: snapshots, context: context)
        layoutPanel()
        if isOpen { reloadHistory() }
    }

    /// Cuenta cuyo historial muestra el bloque: la primera tarjeta visible.
    private func historyProvider(providers: [QuotaProvider], snapshots: [String: Snapshot]) -> QuotaProvider? {
        providers.first {
            if case .notInstalled = $0.availability { return false }
            return snapshots[$0.id] != nil
        }
    }

    /// Lee el jsonl fuera del hilo principal y lo reduce a ≤148 puntos por rango. Una generación
    /// descarta respuestas que llegan después de otra petición más nueva.
    private func reloadHistory() {
        guard let provider = historyProvider(providers: lastProviders, snapshots: lastSnapshots) else { return }
        historyGeneration += 1
        let generation = historyGeneration
        let id = provider.id
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let samples = UsageHistory(id: id, readOnly: true).samples
            let end = Date()
            var series: [UsageMath.ChartRange: UsageMath.ChartSeries] = [:]
            for range in UsageMath.ChartRange.allCases {
                series[range] = UsageMath.reduce(samples: samples, end: end, range: range)
            }
            DispatchQueue.main.async {
                guard let self = self, generation == self.historyGeneration else { return }
                self.historySeries = series
                self.tick()
            }
        }
    }

    /// Redibuja con el reloj actual ("hace 2 min", cuenta atrás del pie, marca de ritmo) sin
    /// volver a sondear el anclaje.
    /// Avanza el reloj; con `context` (recalculado por quien llama) también refresca ritmo y Pulso,
    /// que dependen de `now` aunque no haya lecturas nuevas.
    func tick(context: Context? = nil) {
        if let context = context { lastContext = context }
        lastContext.now = Date()
        populate(providers: lastProviders, snapshots: lastSnapshots, context: lastContext, refreshAncla: false)
        layoutPanel()
    }

    private func populate(
        providers: [QuotaProvider],
        snapshots: [String: Snapshot],
        context: Context,
        refreshAncla: Bool = true
    ) {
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
            content.addArrangedSubview(card(provider: provider, snapshot: snapshot, context: context))
        }
        if !shown.isEmpty {
            content.addArrangedSubview(separator())
            content.addArrangedSubview(historyBlock(context: context))
            content.addArrangedSubview(separator())
        }
        content.addArrangedSubview(footer(providers: shown, snapshots: snapshots, context: context, refreshAncla: refreshAncla))
    }

    /// Captura la jerarquía de vistas del panel sin mostrar ninguna ventana.
    static func render(
        providers: [QuotaProvider],
        snapshots: [String: Snapshot],
        context: Context,
        history: [UsageSample] = [],
        historyRange: UsageMath.ChartRange = .day,
        historyOpen: Bool = true,
        to url: URL
    ) throws
        -> [(url: URL, size: NSSize)] {
        // El panel dibuja el estado del anclaje desde la caché y la rellena de forma asíncrona. Acá
        // no hay run loop que reciba esa respuesta, así que se sondea en línea antes de capturar.
        VentanaAncla.prepararEstado()
        let appearances: [(String, NSAppearance.Name)] = [("light", .aqua), ("dark", .darkAqua)]
        return try appearances.map { suffix, name in
            let appearance = NSAppearance(named: name)!
            let root = PanelChrome.makeRoot(glass: false, appearance: appearance)
            let ui = PanelUI(glass: root)
            ui.lastProviders = providers
            // Ni el rango ni el plegado se leen de las preferencias reales: la captura es determinista.
            ui.historyRange = historyRange
            ui.historyOpenOverride = historyOpen
            var series: [UsageMath.ChartRange: UsageMath.ChartSeries] = [:]
            for range in UsageMath.ChartRange.allCases {
                series[range] = UsageMath.reduce(samples: history, end: context.now, range: range)
            }
            ui.historySeries = series
            ui.populate(providers: providers, snapshots: snapshots, context: context)
            let output = PanelChrome.renderURL(from: url, suffix: suffix)
            let size = try PanelChrome.snapshotPNG(root: root, appearance: appearance, to: output)
            return (output, size)
        }
    }

    private func layoutPanel() {
        presenter?.layout()
    }

    private func card(provider: QuotaProvider, snapshot: Snapshot, context: Context) -> NSView {
        let box = vertical(spacing: 10)
        let title = horizontal()
        let name = label(provider.displayName, size: 14, weight: .semibold)
        let plan = label("", size: 11, color: .secondaryLabelColor)
        plan.attributedStringValue = planAndAge(snapshot: snapshot, context: context)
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
        if let short = snapshot.short {
            box.addArrangedSubview(headline(short, provider: provider, snapshot: snapshot, context: context))
        }
        if let week = snapshot.week {
            box.addArrangedSubview(
                window("Semana", window: week, provider: provider, snapshot: snapshot, context: context)
            )
        }
        for detail in snapshot.details { box.addArrangedSubview(detailRow(detail)) }
        if snapshot.short != nil, let pulse = context.pulses[provider.id] {
            box.addArrangedSubview(pulseRow(pulse, series: context.pulseSeries[provider.id] ?? [], context: context))
        }
        return box
    }

    /// Fila Pulso: ritmo actual en pp/h de la ventana de 5 h, sparkline de 3 h y el múltiplo contra
    /// el ritmo habitual (solo con 24 h o más de historial).
    private func pulseRow(_ pulse: UsageMath.Pulse, series: [TimedSample], context: Context) -> NSView {
        let row = horizontal()
        let spark = Sparkline()
        spark.samples = series
        spark.windowEnd = context.now
        spark.span = UsageMath.pulseSparkSpan
        spark.maxGap = UsageMath.maximumGap
        spark.translatesAutoresizingMaskIntoConstraints = false
        spark.heightAnchor.constraint(equalToConstant: 16).isActive = true
        spark.widthAnchor.constraint(equalToConstant: 96).isActive = true
        switch pulse {
        case .noReadings:
            row.addArrangedSubview(label("Pulso: sin lecturas recientes", size: 11, color: .tertiaryLabelColor))
        case .resting:
            row.addArrangedSubview(label("Pulso", size: 11, color: .secondaryLabelColor))
            row.addArrangedSubview(label("en reposo", size: 11, mono: true))
            row.setCustomSpacing(8, after: row.arrangedSubviews[1])
            row.addArrangedSubview(spark)
        case .active(let rate, let multiple):
            row.addArrangedSubview(label("Pulso", size: 11, color: .secondaryLabelColor))
            row.addArrangedSubview(label(UsageMath.rateText(rate), size: 11, mono: true))
            row.setCustomSpacing(8, after: row.arrangedSubviews[1])
            row.addArrangedSubview(spark)
            row.addArrangedSubview(expander())
            if let multiple = multiple {
                row.addArrangedSubview(label(UsageMath.multipleText(multiple), size: 11, color: .tertiaryLabelColor, mono: true))
            }
        }
        return row
    }

    // MARK: Historial

    /// Bloque plegable: encabezado de 24 pt (título y selector de rango), gráfico y resumen.
    private func historyBlock(context: Context) -> NSView {
        let open = historyOpenOverride ?? PanelUI.historyOpen
        let box = vertical(spacing: 6)
        let header = horizontal()
        header.translatesAutoresizingMaskIntoConstraints = false
        header.heightAnchor.constraint(equalToConstant: 24).isActive = true
        let toggle = NSButton(title: "", target: self, action: #selector(toggleHistory))
        toggle.isBordered = false
        toggle.attributedTitle = NSAttributedString(
            string: (open ? "▾ " : "▸ ") + "Historial",
            attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.labelColor]
        )
        header.addArrangedSubview(toggle)
        header.addArrangedSubview(expander())
        if open {
            for range in UsageMath.ChartRange.allCases {
                let selected = range == historyRange
                let button = NSButton(title: "", target: self, action: #selector(selectRange(_:)))
                button.isBordered = false
                button.tag = range.rawValue
                button.attributedTitle = NSAttributedString(
                    string: range.title,
                    attributes: [
                        .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: selected ? .semibold : .regular),
                        .foregroundColor: selected ? NSColor.labelColor : NSColor.tertiaryLabelColor
                    ]
                )
                header.addArrangedSubview(button)
            }
        }
        box.addArrangedSubview(header)
        guard open else { return box }

        let chart = HistoryChartView()
        chart.series = historySeries?[historyRange]
        chart.end = context.now
        chart.translatesAutoresizingMaskIntoConstraints = false
        chart.heightAnchor.constraint(equalToConstant: HistoryChartView.height).isActive = true
        chart.widthAnchor.constraint(equalToConstant: PanelUI.rowWidth).isActive = true
        box.addArrangedSubview(chart)
        // Con la línea vacía el panel no cambia de alto al llegar el resumen.
        box.addArrangedSubview(
            label(chart.series?.summary ?? " ", size: 11, color: .secondaryLabelColor, mono: true)
        )
        return box
    }

    @objc private func toggleHistory() {
        PanelUI.historyOpen.toggle()
        tick()
    }

    @objc private func selectRange(_ sender: NSButton) {
        guard let range = UsageMath.ChartRange(rawValue: sender.tag) else { return }
        historyRange = range
        PanelUI.historyRange = range
        tick()
    }

    /// Plan de la cuenta y antigüedad del dato. Pasados dos ciclos sin renovarse, el reloj se
    /// marca (ícono y naranja): el porcentaje que se ve ya no es de ahora.
    private func planAndAge(snapshot: Snapshot, context: Context) -> NSAttributedString {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let result = NSMutableAttributedString()
        func add(_ text: String, _ color: NSColor) {
            result.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]))
        }
        if let plan = snapshot.plan, !plan.isEmpty { add(plan, .secondaryLabelColor) }
        guard let fetchedAt = snapshot.fetchedAt else { return result }
        if result.length > 0 { add(" · ", .tertiaryLabelColor) }
        let stale = UsageMath.isStale(fetchedAt: fetchedAt, now: context.now, cycle: context.cycle)
        if stale, let symbol = NSImage(systemSymbolName: "clock", accessibilityDescription: "dato viejo") {
            let attachment = NSTextAttachment()
            attachment.image = symbol.withSymbolConfiguration(
                NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
            )
            let icon = NSMutableAttributedString(attachment: attachment)
            icon.addAttribute(.foregroundColor, value: NSColor.systemOrange, range: NSRange(location: 0, length: icon.length))
            result.append(icon)
            add(" ", .systemOrange)
        }
        add(UsageMath.age(of: fetchedAt, now: context.now), stale ? .systemOrange : .tertiaryLabelColor)
        return result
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

    private func headline(
        _ window: QuotaWindow, provider: QuotaProvider, snapshot: Snapshot, context: Context
    ) -> NSView {
        let box = vertical(spacing: 4)
        let line = horizontal()
        let value = label(String(format: "%.0f%%", window.percent), size: 32, weight: .light, mono: true)
        let name = label("5 horas", size: 11, color: .secondaryLabelColor)
        line.addArrangedSubview(value)
        line.addArrangedSubview(expander())
        line.addArrangedSubview(name)
        box.addArrangedSubview(line)
        box.addArrangedSubview(progress(window, kind: .short, context: context))
        box.addArrangedSubview(
            footnote(window, kind: .short, provider: provider, snapshot: snapshot, context: context)
        )
        return box
    }

    private func window(
        _ name: String, window: QuotaWindow, provider: QuotaProvider, snapshot: Snapshot, context: Context
    ) -> NSView {
        let box = vertical(spacing: 4)
        let line = horizontal()
        line.addArrangedSubview(label(name, size: 12))
        line.addArrangedSubview(expander())
        line.addArrangedSubview(label(String(format: "%.0f%%", window.percent), size: 12, mono: true))
        box.addArrangedSubview(line)
        box.addArrangedSubview(progress(window, kind: .week, context: context))
        box.addArrangedSubview(
            footnote(window, kind: .week, provider: provider, snapshot: snapshot, context: context)
        )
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

    private func progress(_ window: QuotaWindow, kind: UsageMath.WindowKind, context: Context) -> ProgressView {
        let progress = ProgressView()
        progress.percent = window.percent
        progress.severity = Severity(percent: window.percent)
        progress.tickFraction = UsageMath.elapsedFraction(resetsAt: window.resetsAt, kind: kind, now: context.now)
        progress.translatesAutoresizingMaskIntoConstraints = false
        progress.heightAnchor.constraint(equalToConstant: 6 + 2 * ProgressView.tickOverhang).isActive = true
        progress.widthAnchor.constraint(equalToConstant: PanelUI.rowWidth).isActive = true
        return progress
    }

    /// Línea bajo la barra: la proyección a la izquierda (si hay algo fiable que decir) y el reset
    /// a la derecha.
    private func footnote(
        _ window: QuotaWindow,
        kind: UsageMath.WindowKind,
        provider: QuotaProvider,
        snapshot: Snapshot,
        context: Context
    ) -> NSView {
        let row = horizontal()
        let key = provider.id + (kind == .short ? ".short" : ".week")
        let projection = UsageMath.projection(
            kind: kind,
            used: window.percent,
            resetsAt: window.resetsAt,
            fetchedAt: snapshot.fetchedAt,
            rate: kind == .short ? context.shortRates[provider.id] : nil,
            now: context.now,
            wasOver: overLatch.contains(key)
        )
        if projection?.level == .over { overLatch.insert(key) } else { overLatch.remove(key) }
        if let projection = projection {
            let color: NSColor
            switch projection.level {
            case .calm: color = .secondaryLabelColor
            case .warn: color = .systemOrange
            case .over: color = .systemRed
            }
            row.addArrangedSubview(label(UsageMath.text(projection), size: 11, color: color, mono: true))
        }
        row.addArrangedSubview(expander())
        row.addArrangedSubview(label(resetText(window.resetsAt), size: 11, color: .tertiaryLabelColor))
        return row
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

    private func footer(
        providers: [QuotaProvider], snapshots: [String: Snapshot], context: Context, refreshAncla: Bool
    ) -> NSView {
        let box = vertical(spacing: 10)

        // El panel no tiene interruptor del anclaje a propósito mientras se evalúa la función. La
        // vía en uso es el LaunchAgent del extra, y tener las dos disponibles invita a dejar dos
        // escritores sobre el mismo estado en disco, lo que ensucia la única evidencia que sirve
        // para decidir: el log de anclajes. La línea de estado sí se queda, porque responde la
        // pregunta que el panel no podía responder: si el anclaje está activo y por cuál vía.
        // `toggleAncla` sigue disponible para reponerlo.
        box.addArrangedSubview(anclaEstado(refresh: refreshAncla))

        let actions = horizontal()
        actions.addArrangedSubview(label(footerStatus(providers: providers, snapshots: snapshots, context: context), size: 11, color: .tertiaryLabelColor, mono: true))
        actions.addArrangedSubview(expander())
        actions.addArrangedSubview(button("Salir", action: #selector(quit)))
        box.addArrangedSubview(actions)
        return box
    }

    /// Próxima lectura, reintento tras un fallo o el error. Solo cuentan las cuentas listas: una
    /// cuenta sin credenciales ya lo dice su tarjeta y no es un fallo de lectura.
    private func footerStatus(
        providers: [QuotaProvider], snapshots: [String: Snapshot], context: Context
    ) -> String {
        let failing = providers.compactMap { provider -> Snapshot? in
            guard case .ready = provider.availability, let snapshot = snapshots[provider.id],
                  snapshot.error != nil else { return nil }
            return snapshot
        }
        let retryAt = failing.compactMap(\.retryAt).filter { $0 > context.now }.min()
        return UsageMath.footerText(
            now: context.now,
            nextRead: context.nextRead,
            retryAt: retryAt,
            error: failing.first?.error?.message
        )
    }

    /// Línea que dice por cuál de las dos vías está activo el anclaje.
    ///
    /// La preferencia de la app solo refleja la vía nativa; el LaunchAgent del script vive fuera de
    /// `UserDefaults`. Sin esta línea, quien tiene el agente cargado concluiría que la rejilla no
    /// se está sosteniendo.
    private func anclaEstado(refresh: Bool) -> NSTextField {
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
        if refresh { refrescarAnclaEstado() }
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
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "Salir", action: #selector(quit), keyEquivalent: "q").target = self
        return menu
    }

    @objc private func refresh() { onRefresh?() }

    @objc private func toggleAncla(_ sender: NSButton) {
        VentanaAncla.habilitada = sender.state == .on
        refrescarAnclaEstado()
    }

    @objc private func quit() { NSApp.terminate(nil) }
}
