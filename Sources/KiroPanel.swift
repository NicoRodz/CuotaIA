import AppKit

/// Consumo de créditos de un día (UTC, el día de la cuota de Kiro).
struct CreditDay {
    let start: Date
    let credits: Double
}

/// Rango del gráfico del Historial.
enum KiroHistoryRange: Int, CaseIterable {
    case week = 7
    case month = 30
    case cycle = 0

    var title: String {
        switch self {
        case .week: return "7 d"
        case .month: return "30 d"
        case .cycle: return "Ciclo"
        }
    }
}

/// Rango del Detalle de uso.
enum KiroDetailRange: Int, CaseIterable {
    case today = 1
    case week = 7
    case cycle = 0

    var title: String {
        switch self {
        case .today: return "Hoy"
        case .week: return "7 d"
        case .cycle: return "Ciclo"
        }
    }
}

/// Lo que dibuja el gráfico: barras por día, línea acumulada y marcas del eje X.
struct CreditChartData {
    var bars: [CreditDay] = []
    var line: [(t: Double, v: Double)] = []
    var start = Date()
    var end = Date()
    var ticks: [(date: Date, label: String)] = []
}

/// Datos del gráfico y de las estadísticas para un rango. Sin AppKit.
enum KiroRanges {
    /// Calendario del ciclo de Kiro: la cuota se reinicia a las 00:00 UTC, así que los días, los
    /// meses y los rangos se cuentan en UTC y no en la hora local.
    static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        return calendar
    }()

    /// Reset vigente. Si el dato guardado ya venció (el ciclo cerró y aún no llega la lectura
    /// nueva), avanza de mes en mes hasta el próximo cierre en UTC en vez de seguir midiendo el
    /// ciclo que terminó.
    static func effectiveReset(_ resetsAt: Date?, now: Date) -> Date? {
        guard var reset = resetsAt else { return nil }
        while reset <= now, let next = utc.date(byAdding: .month, value: 1, to: reset) { reset = next }
        return reset
    }

    /// Inicio del ciclo: un mes calendario antes del reset (el ciclo cierra a las 00:00 UTC).
    static func cycleStart(resetsAt: Date?) -> Date? {
        guard let resetsAt = resetsAt else { return nil }
        return utc.date(byAdding: .month, value: -1, to: resetsAt)
    }

    /// Primer instante del rango en días calendario UTC (`days` incluye hoy).
    static func start(days: Int, now: Date, calendar: Calendar = KiroRanges.utc) -> Date {
        let today = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: -(days - 1), to: today) ?? today
    }

    /// Barras, línea y eje del Historial para un rango. En `.cycle` la línea es el contador real
    /// del ciclo (parte del valor de la primera lectura); en 7 d y 30 d es lo acumulado en la
    /// ventana. Las lecturas de otro ciclo no entran.
    static func chart(
        range: KiroHistoryRange,
        samples: [CreditSample],
        resetsAt rawReset: Date?,
        now: Date,
        calendar: Calendar = KiroRanges.utc
    ) -> CreditChartData {
        let resetsAt = effectiveReset(rawReset, now: now)
        let today = calendar.startOfDay(for: now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) ?? now
        var data = CreditChartData()
        if range == .cycle, let reset = resetsAt, let start = cycleStart(resetsAt: resetsAt) {
            data.start = start
            data.end = reset
        } else {
            data.start = start(days: range == .week ? 7 : 30, now: now, calendar: calendar)
            data.end = tomorrow
        }
        let inCycle = resetsAt.map { reset in samples.filter { $0.reset == reset.timeIntervalSince1970 } } ?? samples
        let daily = CreditHistoryMath.dailyCredits(samples: range == .cycle ? inCycle : samples, calendar: calendar)
        data.bars = daily.filter { $0.start >= calendar.startOfDay(for: data.start) && $0.start < data.end }

        let firstSample = (range == .cycle ? inCycle : samples).filter { $0.t >= data.start.timeIntervalSince1970 }
            .min { $0.t < $1.t }
        if let first = firstSample {
            var running = range == .cycle ? first.used : 0
            data.line = [(first.t, running)]
            for day in data.bars {
                running += day.credits
                let stop = min(day.start.addingTimeInterval(86_400), now).timeIntervalSince1970
                data.line.append((max(stop, first.t), running))
            }
        }
        data.ticks = ticks(range: range, start: data.start, end: data.end, calendar: calendar)
        return data
    }

    /// Marcas del eje X: días 1, 8, 15, 22 y 29 en el ciclo y en 30 d; cada día (con su nombre)
    /// en 7 d.
    static func ticks(
        range: KiroHistoryRange, start: Date, end: Date, calendar: Calendar = KiroRanges.utc
    ) -> [(date: Date, label: String)] {
        let names = DateFormatter()
        names.locale = Locale(identifier: "es_CL")
        names.timeZone = calendar.timeZone
        names.dateFormat = range == .week ? "EEE" : "MMM"
        var result: [(Date, String)] = []
        var day = calendar.startOfDay(for: start)
        if day < start { day = calendar.date(byAdding: .day, value: 1, to: day) ?? day }
        while day < end {
            let number = calendar.component(.day, from: day)
            if range == .week {
                result.append((day, names.string(from: day).replacingOccurrences(of: ".", with: "")))
            } else if [1, 8, 15, 22, 29].contains(number) {
                let month = names.string(from: day).replacingOccurrences(of: ".", with: "")
                result.append((day, number == 1 ? "1 \(month)" : "\(number)"))
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return result
    }
}

/// Gráfico de créditos: barras por día, línea acumulada y, en el ciclo, la proyección al cierre
/// punteada. Los colores se resuelven dentro de `draw(_:)` para seguir el tema, igual que
/// `HistoryChartView`; la altura es fija, haya datos o no.
final class CreditChartView: NSView {
    var data = CreditChartData() { didSet { needsDisplay = true } }
    var now = Date()
    var projected: Double?
    /// Tope de la cuota. Con él, el eje del ciclo llega a la cuota y no al siguiente techo redondo.
    var limit: Double?

    static let height: CGFloat = 84
    private let gutter: CGFloat = 24
    private let axisHeight: CGFloat = 13
    private let topMargin: CGFloat = 4

    override var isFlipped: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let plot = NSRect(
            x: gutter, y: axisHeight, width: bounds.width - gutter, height: bounds.height - axisHeight - topMargin
        )
        let start = data.start.timeIntervalSince1970
        let span = data.end.timeIntervalSince(data.start)
        guard span > 0 else { return }
        func x(_ t: Double) -> CGFloat { plot.minX + plot.width * CGFloat((t - start) / span) }

        let peak = max(data.line.map(\.v).max() ?? 0, projected ?? 0, data.bars.map(\.credits).max() ?? 0)
        let top = Self.axisTop(peak: peak, limit: limit)
        func y(_ value: Double) -> CGFloat { plot.minY + plot.height * CGFloat(min(1, max(0, value / top))) }

        drawAxis(plot: plot, x: x)
        let base = NSBezierPath()
        base.move(to: NSPoint(x: plot.minX, y: plot.minY))
        base.line(to: NSPoint(x: plot.maxX, y: plot.minY))
        base.lineWidth = 1
        NSColor.quaternaryLabelColor.setStroke()
        base.stroke()

        guard !data.bars.isEmpty || data.line.count > 1 else {
            let text = "Juntando historial"
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.tertiaryLabelColor
            ]
            let size = (text as NSString).size(withAttributes: attributes)
            (text as NSString).draw(
                at: NSPoint(x: plot.midX - size.width / 2, y: plot.midY - size.height / 2), withAttributes: attributes
            )
            return
        }

        drawText(CreditMath.number(top, decimals: 0), at: NSPoint(x: 0, y: plot.maxY - 9))
        drawText(CreditMath.number(top / 2, decimals: top >= 10 ? 0 : 1), at: NSPoint(x: 0, y: plot.midY - 5))
        let mid = NSBezierPath()
        mid.move(to: NSPoint(x: plot.minX, y: plot.midY))
        mid.line(to: NSPoint(x: plot.maxX, y: plot.midY))
        mid.lineWidth = 0.5
        mid.setLineDash([2, 2], count: 2, phase: 0)
        NSColor.separatorColor.setStroke()
        mid.stroke()

        let accent = NSColor.controlAccentColor
        for day in data.bars where day.credits > 0 {
            let left = x(day.start.timeIntervalSince1970)
            let right = x(min(day.start.addingTimeInterval(86_400), max(now, day.start)).timeIntervalSince1970)
            let rect = NSRect(x: left, y: plot.minY, width: max(1, right - left - 1), height: y(day.credits) - plot.minY)
            accent.withAlphaComponent(0.4).setFill()
            NSBezierPath(rect: rect).fill()
        }

        guard let last = data.line.last, data.line.count > 1 else { return }
        let line = NSBezierPath()
        line.move(to: NSPoint(x: x(data.line[0].t), y: y(data.line[0].v)))
        for point in data.line.dropFirst() { line.line(to: NSPoint(x: x(point.t), y: y(point.v))) }
        line.lineWidth = 1.5
        line.lineJoinStyle = .round
        line.lineCapStyle = .round
        NSColor.labelColor.setStroke()
        line.stroke()

        if let projected = projected {
            let dashed = NSBezierPath()
            dashed.move(to: NSPoint(x: x(last.t), y: y(last.v)))
            dashed.line(to: NSPoint(x: x(data.end.timeIntervalSince1970), y: y(projected)))
            dashed.lineWidth = 1
            dashed.setLineDash([3, 3], count: 2, phase: 0)
            NSColor.secondaryLabelColor.setStroke()
            dashed.stroke()
        }
    }

    /// Rejilla vertical tenue con las etiquetas del eje X.
    private func drawAxis(plot: NSRect, x: (Double) -> CGFloat) {
        for tick in data.ticks {
            let px = x(tick.date.timeIntervalSince1970)
            guard px >= plot.minX, px <= plot.maxX else { continue }
            let grid = NSBezierPath()
            grid.move(to: NSPoint(x: px, y: plot.minY))
            grid.line(to: NSPoint(x: px, y: plot.maxY))
            grid.lineWidth = 0.5
            NSColor.separatorColor.setStroke()
            grid.stroke()
            let size = (tick.label as NSString).size(withAttributes: [.font: Self.font(9)])
            let left = min(max(px - size.width / 2, plot.minX - gutter / 2), bounds.maxX - size.width)
            drawText(tick.label, at: NSPoint(x: left, y: 0), size: 9)
        }
    }

    private static func font(_ size: CGFloat) -> NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
    }

    private func drawText(_ text: String, at point: NSPoint, size: CGFloat = 8.5) {
        (text as NSString).draw(
            at: point,
            withAttributes: [.font: Self.font(size), .foregroundColor: NSColor.tertiaryLabelColor]
        )
    }

    /// Techo del eje Y: la cuota si el dato cabe en ella (10.000, no 20.000 por redondeo) y, si no,
    /// el techo redondo del dato. Sin cuota (7 d y 30 d), el techo redondo.
    static func axisTop(peak: Double, limit: Double?) -> Double {
        if let limit = limit, limit > 0, peak <= limit { return limit }
        return niceMax(peak)
    }

    /// Techo "redondo" del eje Y (1, 2, 5, 10, 20, 50…) con un 10 % de aire sobre el máximo.
    static func niceMax(_ value: Double) -> Double {
        let target = max(value, 1) * 1.1
        let magnitude = pow(10, floor(log10(target)))
        for factor in [1.0, 2.0, 5.0, 10.0] where factor * magnitude >= target {
            return factor * magnitude
        }
        return 10 * magnitude
    }
}

/// Panel propio de Kiro: tarjeta del ciclo, Historial y Detalle de uso. Es independiente del de
/// Claude y Codex: tiene su propio ítem en la barra de menús.
final class KiroPanel: NSObject {
    /// Todo lo que el panel necesita para dibujarse; lo arma el controlador en cada lectura.
    struct Model {
        var snapshot: Snapshot?
        var availability: Availability = .ready
        var samples: [CreditSample] = []
        var records: [KiroSessionRecord] = []
        var scannedAt: Date?
        var catalog: [KiroModel] = []
        var now = Date()
        var cycle: TimeInterval = 300
        var nextRead: Date?
    }

    static let historyOpenKey = "kiroHistorialAbierto"
    static let historyRangeKey = "kiroHistorialRango"
    static let detailOpenKey = "kiroDetalleAbierto"
    static let detailRangeKey = "kiroDetalleRango"
    static let brandsOpenKey = "kiroDetalleMarcasAbierto"
    static let moreModelsOpenKey = "kiroDetalleOtrosModelosAbierto"
    private static let rowWidth = PanelChrome.rowWidth

    var onRefresh: (() -> Void)?
    private var model = Model()
    private let glass: NSView
    private let content = NSStackView()
    private var presenter: PanelPresenter?
    private var historyRange: KiroHistoryRange
    private var detailRange: KiroDetailRange
    private var historyOpen: Bool
    private var detailOpen: Bool
    private var brandsOpen: Bool
    private var moreModelsOpen: Bool

    override init() {
        let defaults = UserDefaults.standard
        historyRange = KiroHistoryRange(rawValue: defaults.object(forKey: Self.historyRangeKey) as? Int ?? 0) ?? .cycle
        detailRange = KiroDetailRange(rawValue: defaults.object(forKey: Self.detailRangeKey) as? Int ?? 7) ?? .week
        historyOpen = defaults.object(forKey: Self.historyOpenKey) as? Bool ?? true
        detailOpen = defaults.object(forKey: Self.detailOpenKey) as? Bool ?? false
        brandsOpen = defaults.object(forKey: Self.brandsOpenKey) as? Bool ?? false
        moreModelsOpen = defaults.object(forKey: Self.moreModelsOpenKey) as? Bool ?? false
        glass = PanelChrome.makeRoot(glass: true, appearance: nil)
        super.init()
        PanelChrome.installContent(content, in: glass)
        presenter = PanelPresenter(glass: glass)
    }

    /// Constructor del renderizador: sin vidrio, sin preferencias reales.
    private init(
        root: NSView, historyRange: KiroHistoryRange, detailRange: KiroDetailRange, detailOpen: Bool,
        brandsOpen: Bool, moreModelsOpen: Bool
    ) {
        glass = root
        self.historyRange = historyRange
        self.detailRange = detailRange
        historyOpen = true
        self.detailOpen = detailOpen
        self.brandsOpen = brandsOpen
        self.moreModelsOpen = moreModelsOpen
        super.init()
        PanelChrome.installContent(content, in: root)
    }

    var isOpen: Bool { presenter?.isOpen ?? false }
    var closedByCurrentClick: Bool { presenter?.closedByCurrentClick ?? false }
    func dismiss() { presenter?.dismiss() }

    func show(relativeTo button: NSView, item: NSStatusItem) {
        tick()
        presenter?.show(relativeTo: button, item: item)
    }

    func update(_ model: Model) {
        self.model = model
        populate()
        presenter?.layout()
    }

    /// Avanza el reloj ("hace 2 min", cuenta atrás del pie) sin volver a leer nada.
    func tick() {
        model.now = Date()
        populate()
        presenter?.layout()
    }

    /// Menú del clic derecho.
    func menu() -> NSMenu {
        let menu = NSMenu()
        let refresh = NSMenuItem(title: "Actualizar", action: #selector(refresh), keyEquivalent: "r")
        refresh.target = self
        menu.addItem(refresh)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Salir", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        return menu
    }

    @objc private func refresh() { onRefresh?() }
    @objc private func quit() { NSApp.terminate(nil) }

    /// Dibuja el panel en claro y oscuro con datos fijos, sin abrir ventanas.
    static func render(
        model: Model,
        historyRange: KiroHistoryRange,
        detailRange: KiroDetailRange,
        detailOpen: Bool,
        brandsOpen: Bool = false,
        moreModelsOpen: Bool = false,
        to url: URL
    ) throws -> [(url: URL, size: NSSize)] {
        let appearances: [(String, NSAppearance.Name)] = [("light", .aqua), ("dark", .darkAqua)]
        return try appearances.map { suffix, name in
            let appearance = NSAppearance(named: name)!
            let root = PanelChrome.makeRoot(glass: false, appearance: appearance)
            let panel = KiroPanel(
                root: root, historyRange: historyRange, detailRange: detailRange, detailOpen: detailOpen,
                brandsOpen: brandsOpen, moreModelsOpen: moreModelsOpen
            )
            panel.model = model
            panel.populate()
            let output = PanelChrome.renderURL(from: url, suffix: suffix)
            let size = try PanelChrome.snapshotPNG(root: root, appearance: appearance, to: output)
            return (output, size)
        }
    }

    // MARK: Composición

    private func populate() {
        content.arrangedSubviews.forEach {
            content.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        content.addArrangedSubview(card())
        content.addArrangedSubview(PanelChrome.separator())
        content.addArrangedSubview(historyBlock())
        content.addArrangedSubview(PanelChrome.separator())
        content.addArrangedSubview(detailBlock())
        content.addArrangedSubview(PanelChrome.separator())
        content.addArrangedSubview(footer())
    }

    private var now: Date { model.now }

    // MARK: Tarjeta

    private func card() -> NSView {
        let box = PanelChrome.vertical(spacing: 10)
        let title = PanelChrome.horizontal()
        if let image = ProviderIcon.image(for: "kiro", pointSize: 13, weight: .medium) {
            let mark = NSImageView(image: image)
            mark.contentTintColor = .labelColor
            mark.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                mark.widthAnchor.constraint(equalToConstant: 16),
                mark.heightAnchor.constraint(equalToConstant: 16)
            ])
            title.addArrangedSubview(mark)
            title.setCustomSpacing(6, after: mark)
        }
        title.addArrangedSubview(PanelChrome.label("Kiro", size: 14, weight: .semibold))
        title.addArrangedSubview(PanelChrome.expander())
        let plan = PanelChrome.label("", size: 11, color: .secondaryLabelColor)
        plan.attributedStringValue = planAndAge()
        title.addArrangedSubview(plan)
        box.addArrangedSubview(title)
        box.setCustomSpacing(6, after: title)

        if let status = statusMessage() {
            box.addArrangedSubview(PanelChrome.label(status, size: 11, color: .tertiaryLabelColor))
        }
        if let credits = model.snapshot?.credits, CreditMath.isClosed(credits, now: now) {
            box.addArrangedSubview(
                PanelChrome.label("ciclo reiniciado · esperando la primera lectura nueva", size: 11, color: .tertiaryLabelColor)
            )
        } else if let credits = model.snapshot?.credits {
            box.addArrangedSubview(creditsBlock(credits))
            if let pulse = pulseRow() { box.addArrangedSubview(pulse) }
        }
        return box
    }

    private func planAndAge() -> NSAttributedString {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let result = NSMutableAttributedString()
        func add(_ text: String, _ color: NSColor) {
            result.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]))
        }
        if let plan = model.snapshot?.plan, !plan.isEmpty { add(plan, .secondaryLabelColor) }
        guard let fetchedAt = model.snapshot?.fetchedAt else { return result }
        if result.length > 0 { add(" · ", .tertiaryLabelColor) }
        let stale = UsageMath.isStale(fetchedAt: fetchedAt, now: now, cycle: model.cycle)
        if stale, let symbol = NSImage(systemSymbolName: "clock", accessibilityDescription: "dato viejo") {
            let attachment = NSTextAttachment()
            attachment.image = symbol.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .medium))
            let icon = NSMutableAttributedString(attachment: attachment)
            icon.addAttribute(.foregroundColor, value: NSColor.systemOrange, range: NSRange(location: 0, length: icon.length))
            result.append(icon)
            add(" ", .systemOrange)
        }
        add(UsageMath.age(of: fetchedAt, now: now), stale ? .systemOrange : .tertiaryLabelColor)
        return result
    }

    private func statusMessage() -> String? {
        if case .needsLogin = model.availability {
            return "sesión vencida · usa kiro-cli para renovarla"
        }
        if case .notInstalled = model.availability { return "kiro-cli no está instalado" }
        guard let error = model.snapshot?.error else { return nil }
        if error.isRateLimited {
            let seconds = max(0, model.snapshot?.retryAt?.timeIntervalSinceNow ?? 0)
            return "sin actualizar · reintenta en \(max(1, Int(ceil(seconds / 60)))) min"
        }
        return model.snapshot?.fetchedAt == nil ? "sin conexión" : "sin conexión · mostrando la última lectura"
    }

    private func creditsBlock(_ credits: CreditUsage) -> NSView {
        let box = PanelChrome.vertical(spacing: 4)
        let line = PanelChrome.horizontal()
        line.addArrangedSubview(
            PanelChrome.label(CreditMath.percentText(credits.percent), size: 32, weight: .light, mono: true)
        )
        line.addArrangedSubview(PanelChrome.expander())
        line.addArrangedSubview(PanelChrome.label("Mes", size: 11, color: .secondaryLabelColor))
        box.addArrangedSubview(line)

        let bar = ProgressView()
        bar.percent = credits.percent
        bar.severity = Severity(percent: credits.percent)
        bar.tickFraction = CreditMath.cycleFraction(resetsAt: credits.resetsAt, now: now)
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.heightAnchor.constraint(equalToConstant: 6 + 2 * ProgressView.tickOverhang).isActive = true
        bar.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true
        box.addArrangedSubview(bar)

        let used = PanelChrome.horizontal()
        let usedText = "\(CreditMath.number(credits.used, decimals: 1)) de "
            + "\(CreditMath.number(credits.limit, decimals: 0)) créditos"
        used.addArrangedSubview(PanelChrome.label(usedText, size: 11, color: .secondaryLabelColor, mono: true))
        used.addArrangedSubview(PanelChrome.expander())
        used.addArrangedSubview(PanelChrome.label(resetText(credits.resetsAt), size: 11, color: .tertiaryLabelColor))
        box.addArrangedSubview(used)

        let outlook = PanelChrome.horizontal()
        if let projected = CreditMath.projectedCredits(credits, fetchedAt: model.snapshot?.fetchedAt, now: now) {
            let percent = projected / credits.limit * 100
            let text = "A este ritmo cierras en \(CreditMath.number(projected, decimals: 0)) "
                + "(\(CreditMath.percentText(percent)))"
            let color: NSColor = percent >= UsageMath.overAt ? .systemRed
                : (percent >= UsageMath.warnAt ? .systemOrange : .secondaryLabelColor)
            outlook.addArrangedSubview(PanelChrome.label(text, size: 11, color: color, mono: true))
        }
        if credits.overageEnabled {
            outlook.addArrangedSubview(PanelChrome.expander())
            outlook.addArrangedSubview(PanelChrome.label("excedente activo", size: 11, color: .systemOrange))
        }
        if !outlook.arrangedSubviews.isEmpty { box.addArrangedSubview(outlook) }
        return box
    }

    /// Pulso: ritmo de los últimos 30 min en créditos por hora, igual que el de Claude en pp/h.
    private func pulseRow() -> NSView? {
        guard !model.samples.isEmpty else { return nil }
        let usage = CreditHistoryMath.asUsageSamples(model.samples)
        guard let pulse = UsageMath.pulse(samples: usage, now: now, fetchedAt: model.snapshot?.fetchedAt) else {
            return nil
        }
        let row = PanelChrome.horizontal()
        switch pulse {
        case .noReadings:
            row.addArrangedSubview(PanelChrome.label("Pulso: sin lecturas recientes", size: 11, color: .tertiaryLabelColor))
        case .resting:
            row.addArrangedSubview(PanelChrome.label("Pulso", size: 11, color: .secondaryLabelColor))
            row.addArrangedSubview(PanelChrome.label("en reposo", size: 11, mono: true))
            row.setCustomSpacing(8, after: row.arrangedSubviews[1])
        case .active(let rate, let multiple):
            let spark = Sparkline()
            spark.samples = CreditHistoryMath.pulseSeries(samples: model.samples, now: now)
            spark.windowEnd = now
            spark.span = UsageMath.pulseSparkSpan
            spark.maxGap = UsageMath.maximumGap
            spark.translatesAutoresizingMaskIntoConstraints = false
            spark.heightAnchor.constraint(equalToConstant: 16).isActive = true
            spark.widthAnchor.constraint(equalToConstant: 96).isActive = true
            row.addArrangedSubview(PanelChrome.label("Pulso", size: 11, color: .secondaryLabelColor))
            row.addArrangedSubview(PanelChrome.label(CreditMath.rateText(rate), size: 11, mono: true))
            row.setCustomSpacing(8, after: row.arrangedSubviews[1])
            row.addArrangedSubview(spark)
            row.addArrangedSubview(PanelChrome.expander())
            if let multiple = multiple {
                row.addArrangedSubview(
                    PanelChrome.label(UsageMath.multipleText(multiple), size: 11, color: .tertiaryLabelColor, mono: true)
                )
            }
        }
        return row
    }

    // MARK: Historial

    private func historyBlock() -> NSView {
        let box = PanelChrome.vertical(spacing: 6)
        let header = PanelChrome.horizontal()
        header.translatesAutoresizingMaskIntoConstraints = false
        header.heightAnchor.constraint(equalToConstant: 24).isActive = true
        header.addArrangedSubview(sectionTitle((historyOpen ? "▾ " : "▸ ") + "Historial", action: #selector(toggleHistory)))
        header.addArrangedSubview(PanelChrome.expander())
        if historyOpen {
            for option in KiroHistoryRange.allCases {
                header.addArrangedSubview(
                    rangeButton(option.title, tag: option.rawValue, selected: option == historyRange, action: #selector(selectHistoryRange(_:)))
                )
            }
        }
        box.addArrangedSubview(header)
        guard historyOpen else { return box }

        let resets = model.snapshot?.credits?.resetsAt
        let data = KiroRanges.chart(range: historyRange, samples: model.samples, resetsAt: resets, now: now)
        let chart = CreditChartView()
        chart.data = data
        chart.now = now
        if historyRange == .cycle, let credits = model.snapshot?.credits {
            chart.projected = CreditMath.projectedCredits(credits, fetchedAt: model.snapshot?.fetchedAt, now: now)
            chart.limit = credits.limit
        }
        chart.translatesAutoresizingMaskIntoConstraints = false
        chart.heightAnchor.constraint(equalToConstant: CreditChartView.height).isActive = true
        chart.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true
        box.addArrangedSubview(chart)
        // Con la línea vacía el panel no cambia de alto al llegar el resumen.
        box.addArrangedSubview(
            PanelChrome.label(statsText(data: data), size: 11, color: .secondaryLabelColor, mono: true)
        )
        return box
    }

    /// "Prom 0,5 · Mín 0 · Máx 6,1 cr/día" del período que se está viendo.
    private func statsText(data: CreditChartData) -> String {
        let cycleSamples = KiroRanges.effectiveReset(model.snapshot?.credits?.resetsAt, now: now).map { reset in
            model.samples.filter { $0.reset == reset.timeIntervalSince1970 }
        } ?? model.samples
        let samples = historyRange == .cycle ? cycleSamples : model.samples
        let daily = CreditHistoryMath.dailyCredits(samples: samples)
        guard let stats = CreditHistoryMath.stats(daily: daily, samples: samples, from: data.start, now: now) else {
            return "Juntando lecturas"
        }
        return "Prom \(CreditMath.credits(stats.average)) · Mín \(CreditMath.credits(stats.minimum))"
            + " · Máx \(CreditMath.credits(stats.maximum)) cr/día"
    }

    @objc private func toggleHistory() {
        historyOpen.toggle()
        UserDefaults.standard.set(historyOpen, forKey: Self.historyOpenKey)
        tick()
    }

    @objc private func selectHistoryRange(_ sender: NSButton) {
        guard let range = KiroHistoryRange(rawValue: sender.tag) else { return }
        historyRange = range
        UserDefaults.standard.set(range.rawValue, forKey: Self.historyRangeKey)
        tick()
    }

    // MARK: Detalle de uso

    private func detailSummary(range: KiroDetailRange) -> KiroDetail {
        let end = now
        let start: Date
        switch range {
        case .today: start = KiroRanges.start(days: 1, now: now)
        case .week: start = KiroRanges.start(days: 7, now: now)
        case .cycle:
            start = KiroRanges.cycleStart(resetsAt: KiroRanges.effectiveReset(model.snapshot?.credits?.resetsAt, now: now))
                ?? KiroRanges.start(days: 30, now: now)
        }
        return KiroSessions.summarize(
            records: model.records, from: start, to: end, catalog: model.catalog, lastScan: model.scannedAt
        )
    }

    private func detailBlock() -> NSView {
        let box = PanelChrome.vertical(spacing: 6)
        let header = PanelChrome.horizontal()
        header.translatesAutoresizingMaskIntoConstraints = false
        header.heightAnchor.constraint(equalToConstant: 24).isActive = true
        header.addArrangedSubview(sectionTitle((detailOpen ? "▾ " : "▸ ") + "Detalle de uso", action: #selector(toggleDetail)))
        header.addArrangedSubview(PanelChrome.expander())
        if detailOpen {
            for option in KiroDetailRange.allCases {
                header.addArrangedSubview(
                    rangeButton(option.title, tag: option.rawValue, selected: option == detailRange, action: #selector(selectDetailRange(_:)))
                )
            }
        }
        box.addArrangedSubview(header)
        guard detailOpen else { return box }

        let detail = detailSummary(range: detailRange)
        let total = detail.measured
        guard total > 0 else {
            box.addArrangedSubview(PanelChrome.label("Sin datos en este rango.", size: 11, color: .tertiaryLabelColor))
            return box
        }
        box.addArrangedSubview(
            toggleRow("Marcas", count: detail.origins.count, open: brandsOpen, action: #selector(toggleBrands))
        )
        if brandsOpen {
            for origin in detail.origins {
                let sessions = origin.sessions == 1 ? "1 sesión" : "\(origin.sessions) sesiones"
                box.addArrangedSubview(
                    barRow(
                        name: origin.title, nameWidth: 86, barWidth: 116, percent: origin.credits / total * 100,
                        sub: "\(CreditMath.credits(origin.credits)) cr · \(sessions)"
                    )
                )
            }
        }

        let split = detail.modelSplit()
        box.addArrangedSubview(PanelChrome.label("Modelos", size: 11, weight: .semibold))
        for row in split.top {
            box.addArrangedSubview(modelRow(row, total: total))
        }
        if !split.rest.isEmpty {
            box.addArrangedSubview(
                toggleRow("Otros modelos", count: split.rest.count, open: moreModelsOpen, action: #selector(toggleMoreModels))
            )
            if moreModelsOpen {
                for row in split.rest where row.credits > 0 { box.addArrangedSubview(modelRow(row, total: total)) }
                let unused = split.rest.filter { $0.credits == 0 }
                    .sorted { ($0.multiplier ?? 0) < ($1.multiplier ?? 0) }
                if !unused.isEmpty {
                    let names = unused.map { row in
                        row.multiplier.map { "\(row.name) ×\(CreditMath.number($0, decimals: $0 < 1 ? 2 : 1))" } ?? row.name
                    }
                    let text = NSTextField(wrappingLabelWithString: "Sin uso: " + names.joined(separator: " · "))
                    text.font = NSFont.systemFont(ofSize: 10)
                    text.textColor = .tertiaryLabelColor
                    text.preferredMaxLayoutWidth = Self.rowWidth
                    text.translatesAutoresizingMaskIntoConstraints = false
                    text.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true
                    box.addArrangedSubview(text)
                }
            }
        }

        if let credits = model.snapshot?.credits, credits.used > 0, detailRange == .cycle,
           !CreditMath.isClosed(credits, now: now) {
            let share = min(100, total / credits.used * 100)
            box.addArrangedSubview(
                PanelChrome.label(
                    "Medido en este Mac: \(CreditMath.number(total, decimals: 1)) de "
                        + "\(CreditMath.number(credits.used, decimals: 1)) cr (\(String(format: "%.0f", share)) %)",
                    size: 10, color: .tertiaryLabelColor, mono: true
                )
            )
        }
        var footnote = ""
        if let first = detail.firstDay {
            let day = DateFormatter()
            day.locale = Locale(identifier: "es_CL")
            day.timeZone = TimeZone(identifier: "UTC")
            day.dateFormat = "d MMM"
            footnote = "Datos desde " + day.string(from: first).replacingOccurrences(of: ".", with: "")
        }
        if let last = detail.lastScan {
            let clock = DateFormatter()
            clock.dateFormat = "HH:mm"
            footnote += (footnote.isEmpty ? "" : " · ") + "act. " + clock.string(from: last)
        }
        if !footnote.isEmpty {
            box.addArrangedSubview(PanelChrome.label(footnote, size: 10, color: .tertiaryLabelColor, mono: true))
        }
        return box
    }

    /// Fila de un modelo con su multiplicador, créditos y turnos.
    private func modelRow(_ row: KiroDetail.ModelRow, total: Double) -> NSView {
        let multiplier = row.multiplier.map { "×" + CreditMath.number($0, decimals: $0 < 1 ? 2 : 1) + " · " } ?? ""
        let turns = row.turns == 1 ? "1 turno" : "\(row.turns) turnos"
        return barRow(
            name: row.name, nameWidth: 128, barWidth: 80, percent: row.credits / total * 100,
            sub: "\(multiplier)\(CreditMath.credits(row.credits)) cr · \(turns)"
        )
    }

    /// Botón que pliega o despliega un grupo dentro del Detalle de uso.
    private func toggleRow(_ title: String, count: Int, open: Bool, action: Selector) -> NSButton {
        let button = NSButton(title: "", target: self, action: action)
        button.isBordered = false
        button.alignment = .left
        button.attributedTitle = NSAttributedString(
            string: (open ? "▾ " : "▸ ") + "\(title) (\(count))",
            attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.labelColor]
        )
        return button
    }

    @objc private func toggleBrands() {
        brandsOpen.toggle()
        UserDefaults.standard.set(brandsOpen, forKey: Self.brandsOpenKey)
        tick()
    }

    @objc private func toggleMoreModels() {
        moreModelsOpen.toggle()
        UserDefaults.standard.set(moreModelsOpen, forKey: Self.moreModelsOpenKey)
        tick()
    }

    /// Fila con nombre, barra y porcentaje, y una segunda línea con las cifras.
    private func barRow(name: String, nameWidth: CGFloat, barWidth: CGFloat, percent: Double, sub: String) -> NSView {
        let line = PanelChrome.horizontal()
        line.spacing = 6
        let label = PanelChrome.label(name, size: 12)
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        label.widthAnchor.constraint(equalToConstant: nameWidth).isActive = true
        let bar = DetailBar()
        bar.fraction = percent / 100
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.widthAnchor.constraint(equalToConstant: barWidth).isActive = true
        bar.heightAnchor.constraint(equalToConstant: 8).isActive = true
        let value = PanelChrome.label(String(format: "%.0f %%", percent), size: 11, mono: true)
        value.alignment = .right
        value.translatesAutoresizingMaskIntoConstraints = false
        value.widthAnchor.constraint(equalToConstant: 44).isActive = true
        line.addArrangedSubview(label)
        line.addArrangedSubview(bar)
        line.addArrangedSubview(value)
        line.addArrangedSubview(PanelChrome.expander())
        let item = PanelChrome.vertical(spacing: 1)
        item.addArrangedSubview(line)
        let detail = PanelChrome.label(sub, size: 10, color: .secondaryLabelColor, mono: true)
        detail.lineBreakMode = .byTruncatingTail
        let indented = PanelChrome.horizontal()
        indented.addArrangedSubview(detail)
        indented.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 0)
        item.addArrangedSubview(indented)
        return item
    }

    @objc private func toggleDetail() {
        detailOpen.toggle()
        UserDefaults.standard.set(detailOpen, forKey: Self.detailOpenKey)
        if detailOpen { KiroSessionStore.shared.requestScan(minAge: 60) }
        tick()
    }

    @objc private func selectDetailRange(_ sender: NSButton) {
        guard let range = KiroDetailRange(rawValue: sender.tag) else { return }
        detailRange = range
        UserDefaults.standard.set(range.rawValue, forKey: Self.detailRangeKey)
        tick()
    }

    // MARK: Piezas comunes

    private func footer() -> NSView {
        let actions = PanelChrome.horizontal()
        let status = UsageMath.footerText(
            now: now, nextRead: model.nextRead, retryAt: model.snapshot?.retryAt.flatMap { $0 > now ? $0 : nil },
            error: model.snapshot?.error?.message
        )
        actions.addArrangedSubview(PanelChrome.label(status, size: 11, color: .tertiaryLabelColor, mono: true))
        actions.addArrangedSubview(PanelChrome.expander())
        let quit = NSButton(title: "Salir", target: self, action: #selector(self.quit))
        quit.isBordered = false
        quit.contentTintColor = .controlAccentColor
        actions.addArrangedSubview(quit)
        return actions
    }

    private func sectionTitle(_ text: String, action: Selector) -> NSButton {
        let button = NSButton(title: "", target: self, action: action)
        button.isBordered = false
        button.attributedTitle = NSAttributedString(
            string: text,
            attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.labelColor]
        )
        return button
    }

    private func rangeButton(_ title: String, tag: Int, selected: Bool, action: Selector) -> NSButton {
        let button = NSButton(title: "", target: self, action: action)
        button.isBordered = false
        button.tag = tag
        button.attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: selected ? .semibold : .regular),
                .foregroundColor: selected ? NSColor.labelColor : NSColor.tertiaryLabelColor
            ]
        )
        return button
    }

    private func resetText(_ date: Date?) -> String {
        guard let date = date else { return "" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "es_CL")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "EEE d MMM"
        return "hasta el \(formatter.string(from: date).replacingOccurrences(of: ".", with: ""))"
    }
}
