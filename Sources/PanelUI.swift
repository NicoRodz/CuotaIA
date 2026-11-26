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

/// Barra horizontal de proporción (0...1) del bloque Detalle de uso.
final class DetailBar: NSView {
    var fraction: Double = 0 {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 3, yRadius: 3).fill()
        let width = bounds.width * CGFloat(min(1, max(0, fraction)))
        guard width > 0 else { return }
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: max(width, 3), height: bounds.height), xRadius: 3, yRadius: 3).fill()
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

    /// Estado del bloque Detalle de uso: colapsado por defecto, 7 d por defecto.
    static let detailOpenKey = "detalleUsoAbierto"
    static let detailRangeKey = "detalleUsoRango"

    static var detailOpen: Bool {
        get { UserDefaults.standard.object(forKey: detailOpenKey) as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: detailOpenKey) }
    }

    static var detailRange: DetailRange {
        get { DetailRange(rawValue: UserDefaults.standard.integer(forKey: detailRangeKey)) ?? .week }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: detailRangeKey) }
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
    private var detailRange = PanelUI.detailRange
    /// Solo el renderizador lo fija, para no depender de las preferencias del usuario.
    private var historyOpenOverride: Bool?
    private let glass: NSView
    private let content = NSStackView()
    private var presenter: PanelPresenter?
    /// Lo escaneado de `~/.claude/projects` (nunca se lee disco desde aquí) y los overrides que
    /// solo fija el renderizador para que la captura sea determinista.
    private var detailSnapshotOverride: DetailSnapshot?
    private var detailOpenOverride: Bool?
    private var detailRangeOverride: DetailRange?
    private var detailNowOverride: Date?
    private var detailStarted = false

    override init() {
        glass = PanelChrome.makeRoot(glass: true, appearance: nil)
        super.init()
        PanelChrome.installContent(content, in: glass)
        presenter = PanelPresenter(glass: glass)
        // El escáner trabaja en su cola; aquí solo se repinta cuando llega un snapshot nuevo.
        DetailScanner.shared.onChange = { [weak self] in
            guard let self = self, self.isOpen else { return }
            self.tick()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.detailStarted = true
            DetailScanner.shared.requestScan()
        }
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
        // En cada ciclo de lectura, si no hay un escaneo en curso.
        if detailStarted { DetailScanner.shared.requestScan(minAge: 240) }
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
        populate(providers: lastProviders, snapshots: lastSnapshots, context: lastContext)
        layoutPanel()
    }

    private func populate(
        providers: [QuotaProvider],
        snapshots: [String: Snapshot],
        context: Context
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
            content.addArrangedSubview(detailBlock(context: context))
            content.addArrangedSubview(separator())
        }
        content.addArrangedSubview(footer(providers: shown, snapshots: snapshots, context: context))
    }

    /// Captura la jerarquía de vistas del panel sin mostrar ninguna ventana.
    static func render(
        providers: [QuotaProvider],
        snapshots: [String: Snapshot],
        context: Context,
        history: [UsageSample] = [],
        historyRange: UsageMath.ChartRange = .day,
        historyOpen: Bool = true,
        detail: DetailSnapshot = .empty,
        detailOpen: Bool = false,
        detailRange: DetailRange = .week,
        detailNow: Date? = nil,
        to url: URL
    ) throws
        -> [(url: URL, size: NSSize)] {
        let appearances: [(String, NSAppearance.Name)] = [("light", .aqua), ("dark", .darkAqua)]
        return try appearances.map { suffix, name in
            let appearance = NSAppearance(named: name)!
            let root = PanelChrome.makeRoot(glass: false, appearance: appearance)
            let ui = PanelUI(glass: root)
            ui.lastProviders = providers
            // Ni el rango ni el plegado se leen de las preferencias reales: la captura es determinista.
            ui.historyRange = historyRange
            ui.historyOpenOverride = historyOpen
            ui.detailSnapshotOverride = detail
            ui.detailOpenOverride = detailOpen
            ui.detailRangeOverride = detailRange
            ui.detailNowOverride = detailNow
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
        if let credits = snapshot.credits {
            box.addArrangedSubview(creditsBlock(credits, provider: provider, snapshot: snapshot, context: context))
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

    // MARK: Detalle de uso

    private var detailSnapshot: DetailSnapshot { detailSnapshotOverride ?? DetailScanner.shared.snapshot }

    /// Bloque plegable (colapsado por defecto): tokens por grupo de proyecto y reparto por modelo.
    /// Lee solo el snapshot en memoria; el porcentaje es sobre un ponderado estimado.
    private func detailBlock(context: Context) -> NSView {
        let open = detailOpenOverride ?? PanelUI.detailOpen
        let range = detailRangeOverride ?? detailRange
        let snapshot = detailSnapshot
        let box = vertical(spacing: 6)
        let header = horizontal()
        header.translatesAutoresizingMaskIntoConstraints = false
        header.heightAnchor.constraint(equalToConstant: 24).isActive = true
        let toggle = NSButton(title: "", target: self, action: #selector(toggleDetail))
        toggle.isBordered = false
        toggle.attributedTitle = NSAttributedString(
            string: (open ? "▾ " : "▸ ") + "Detalle de uso",
            attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.labelColor]
        )
        header.addArrangedSubview(toggle)
        header.addArrangedSubview(expander())
        if snapshot.scanning, snapshot.initialScan {
            let percent = Int(((snapshot.progress ?? 0) * 100).rounded())
            header.addArrangedSubview(label("indexando \(percent) %", size: 11, color: .tertiaryLabelColor, mono: true))
        }
        box.addArrangedSubview(header)
        guard open else { return box }

        let ranges = horizontal()
        for option in DetailRange.allCases {
            let selected = option == range
            let button = NSButton(title: "", target: self, action: #selector(selectDetailRange(_:)))
            button.isBordered = false
            button.tag = option.rawValue
            button.attributedTitle = NSAttributedString(
                string: option.title,
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: selected ? .semibold : .regular),
                    .foregroundColor: selected ? NSColor.labelColor : NSColor.tertiaryLabelColor
                ]
            )
            ranges.addArrangedSubview(button)
        }
        ranges.addArrangedSubview(expander())
        box.addArrangedSubview(ranges)

        let now = detailNowOverride ?? context.now
        let days = UsageDetail.rangeDays(today: now, range: range, tz: snapshot.tz)
        let summary = UsageDetail.summarize(daily: snapshot.daily, days: days)
        guard summary.total > 0 else {
            box.addArrangedSubview(label("Sin datos en este rango.", size: 11, color: .tertiaryLabelColor))
            return box
        }
        for row in summary.rows {
            let line = horizontal()
            line.spacing = 6
            let name = label(row.group.title, size: 12)
            name.lineBreakMode = .byTruncatingTail
            name.translatesAutoresizingMaskIntoConstraints = false
            name.widthAnchor.constraint(equalToConstant: 72).isActive = true
            let bar = DetailBar()
            bar.fraction = Double(row.percent) / 100
            bar.translatesAutoresizingMaskIntoConstraints = false
            bar.widthAnchor.constraint(equalToConstant: 130).isActive = true
            bar.heightAnchor.constraint(equalToConstant: 8).isActive = true
            let percent = label("\(row.percent) %", size: 11, mono: true)
            percent.alignment = .right
            percent.translatesAutoresizingMaskIntoConstraints = false
            percent.widthAnchor.constraint(equalToConstant: 44).isActive = true
            line.addArrangedSubview(name)
            line.addArrangedSubview(bar)
            line.addArrangedSubview(percent)
            line.addArrangedSubview(expander())
            if row.group.showsTokens {
                let item = vertical(spacing: 1)
                item.addArrangedSubview(line)
                let tokens = "in \(UsageDetail.formatTokens(row.tokens[0])) · out \(UsageDetail.formatTokens(row.tokens[1]))"
                    + " · cw \(UsageDetail.formatTokens(row.tokens[2])) · cr \(UsageDetail.formatTokens(row.tokens[3]))"
                let detail = label(tokens, size: 10, color: .secondaryLabelColor, mono: true)
                detail.lineBreakMode = .byTruncatingTail
                let indented = horizontal()
                indented.addArrangedSubview(detail)
                indented.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 0)
                item.addArrangedSubview(indented)
                box.addArrangedSubview(item)
            } else {
                box.addArrangedSubview(line)
            }
        }
        if !summary.models.isEmpty {
            let models = summary.models.map { "\($0.family.rawValue) \($0.percent) %" }.joined(separator: " · ")
            box.addArrangedSubview(label(models, size: 11, color: .secondaryLabelColor, mono: true))
        }
        box.addArrangedSubview(label("% sobre ponderado estimado, no cuota oficial", size: 10, color: .tertiaryLabelColor))
        var footnote = ""
        if let first = snapshot.firstDay { footnote = "Datos desde \(UsageDetail.shortDay(first))" }
        if let last = snapshot.lastScan {
            footnote += (footnote.isEmpty ? "" : " · ") + "act. \(UsageDetail.clockText(last, tz: snapshot.tz))"
        }
        if !footnote.isEmpty { box.addArrangedSubview(label(footnote, size: 10, color: .tertiaryLabelColor, mono: true)) }
        return box
    }

    @objc private func toggleDetail() {
        PanelUI.detailOpen.toggle()
        if PanelUI.detailOpen { DetailScanner.shared.requestScan(minAge: 60) }
        tick()
    }

    @objc private func selectDetailRange(_ sender: NSButton) {
        guard let range = DetailRange(rawValue: sender.tag) else { return }
        detailRange = range
        PanelUI.detailRange = range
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

    /// Bloque mensual de créditos (Kiro): % del tope, barra con la marca del ciclo, créditos
    /// usados, proyección al cierre y estado del excedente.
    private func creditsBlock(
        _ credits: CreditUsage, provider: QuotaProvider, snapshot: Snapshot, context: Context
    ) -> NSView {
        let box = vertical(spacing: 4)
        let line = horizontal()
        line.addArrangedSubview(
            label(CreditMath.percentText(credits.percent), size: 32, weight: .light, mono: true)
        )
        line.addArrangedSubview(expander())
        line.addArrangedSubview(label("Mes", size: 11, color: .secondaryLabelColor))
        box.addArrangedSubview(line)

        let bar = ProgressView()
        bar.percent = credits.percent
        bar.severity = Severity(percent: credits.percent)
        bar.tickFraction = CreditMath.cycleFraction(resetsAt: credits.resetsAt, now: context.now)
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.heightAnchor.constraint(equalToConstant: 6 + 2 * ProgressView.tickOverhang).isActive = true
        bar.widthAnchor.constraint(equalToConstant: PanelUI.rowWidth).isActive = true
        box.addArrangedSubview(bar)

        let used = horizontal()
        let usedText = "\(CreditMath.number(credits.used, decimals: 1)) de "
            + "\(CreditMath.number(credits.limit, decimals: 0)) créditos"
        used.addArrangedSubview(label(usedText, size: 11, color: .secondaryLabelColor, mono: true))
        used.addArrangedSubview(expander())
        used.addArrangedSubview(label(resetText(credits.resetsAt), size: 11, color: .tertiaryLabelColor))
        box.addArrangedSubview(used)

        let outlook = horizontal()
        if let projected = CreditMath.projectedCredits(credits, fetchedAt: snapshot.fetchedAt, now: context.now) {
            let percent = projected / credits.limit * 100
            let text = "A este ritmo cierras en \(CreditMath.number(projected, decimals: 0)) "
                + "(\(CreditMath.percentText(percent)))"
            let color: NSColor = percent >= UsageMath.overAt ? .systemRed
                : (percent >= UsageMath.warnAt ? .systemOrange : .secondaryLabelColor)
            outlook.addArrangedSubview(label(text, size: 11, color: color, mono: true))
        }
        // Con el excedente apagado no hay nada que avisar; solo importa saber cuándo cobra.
        if credits.overageEnabled {
            outlook.addArrangedSubview(expander())
            outlook.addArrangedSubview(label("excedente activo", size: 11, color: .systemOrange))
        }
        if outlook.arrangedSubviews.count > 0 { box.addArrangedSubview(outlook) }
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
        providers: [QuotaProvider], snapshots: [String: Snapshot], context: Context
    ) -> NSView {
        let box = vertical(spacing: 10)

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

    @objc private func quit() { NSApp.terminate(nil) }
}
