import AppKit

/// Consumo de créditos de un día (hora local).
struct CreditDay {
    let start: Date
    let credits: Double
}

/// Lo que el escáner de sesiones de Kiro entrega al bloque Detalle de uso, ya reducido al rango.
struct KiroDetail {
    struct Origin {
        let title: String
        let credits: Double
        let sessions: Int
    }

    struct Session {
        let title: String
        let origin: String
        let credits: Double
    }

    var origins: [Origin]
    var models: [(name: String, credits: Double)]
    var topSessions: [Session]
    var firstDay: Date?
    var lastScan: Date?

    /// Créditos medidos en las sesiones de este Mac.
    var measured: Double { origins.reduce(0) { $0 + $1.credits } }
}

/// Gráfico del ciclo mensual: créditos por día como barras, acumulado como línea y la proyección
/// al cierre punteada. El eje X abarca siempre el ciclo completo, así que el cierre se ve venir.
///
/// Los colores se resuelven dentro de `draw(_:)` para seguir el tema, igual que `HistoryChartView`.
final class CreditChartView: NSView {
    var days: [CreditDay] = [] { didSet { needsDisplay = true } }
    var cycleStart = Date()
    var cycleEnd = Date()
    var now = Date()
    var projected: Double?

    static let height: CGFloat = 84
    private let gutter: CGFloat = 24
    private let axisHeight: CGFloat = 13
    private let topMargin: CGFloat = 4

    override var isFlipped: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let plot = NSRect(
            x: gutter, y: axisHeight, width: bounds.width - gutter, height: bounds.height - axisHeight - topMargin
        )
        let start = cycleStart.timeIntervalSince1970
        let span = cycleEnd.timeIntervalSince(cycleStart)
        guard span > 0 else { return }
        func x(_ t: Double) -> CGFloat { plot.minX + plot.width * CGFloat((t - start) / span) }

        let ordered = days.sorted { $0.start < $1.start }
        var points: [(t: Double, v: Double)] = [(start, 0)]
        var running = 0.0
        for day in ordered {
            running += day.credits
            let end = min(day.start.addingTimeInterval(86_400), now)
            points.append((end.timeIntervalSince1970, running))
        }
        let top = Self.niceMax(max(running, projected ?? 0))
        func y(_ value: Double) -> CGFloat { plot.minY + plot.height * CGFloat(min(1, max(0, value / top))) }

        drawAxis(plot: plot, x: x)
        drawText(CreditMath.number(top, decimals: 0), at: NSPoint(x: 0, y: plot.maxY - 9))
        drawText(CreditMath.number(top / 2, decimals: top >= 10 ? 0 : 1), at: NSPoint(x: 0, y: plot.midY - 5))
        let mid = NSBezierPath()
        mid.move(to: NSPoint(x: plot.minX, y: plot.midY))
        mid.line(to: NSPoint(x: plot.maxX, y: plot.midY))
        mid.lineWidth = 0.5
        mid.setLineDash([2, 2], count: 2, phase: 0)
        NSColor.separatorColor.setStroke()
        mid.stroke()

        let base = NSBezierPath()
        base.move(to: NSPoint(x: plot.minX, y: plot.minY))
        base.line(to: NSPoint(x: plot.maxX, y: plot.minY))
        base.lineWidth = 1
        NSColor.quaternaryLabelColor.setStroke()
        base.stroke()

        let accent = NSColor.controlAccentColor
        for day in ordered where day.credits > 0 {
            let left = x(day.start.timeIntervalSince1970)
            let right = x(min(day.start.addingTimeInterval(86_400), now).timeIntervalSince1970)
            let rect = NSRect(x: left, y: plot.minY, width: max(1, right - left - 1), height: y(day.credits) - plot.minY)
            accent.withAlphaComponent(0.4).setFill()
            NSBezierPath(rect: rect).fill()
        }

        if points.count > 1 {
            let line = NSBezierPath()
            line.move(to: NSPoint(x: x(points[0].t), y: y(points[0].v)))
            for point in points.dropFirst() { line.line(to: NSPoint(x: x(point.t), y: y(point.v))) }
            line.lineWidth = 1.5
            line.lineJoinStyle = .round
            line.lineCapStyle = .round
            NSColor.labelColor.setStroke()
            line.stroke()

            if let projected = projected, let last = points.last {
                let dashed = NSBezierPath()
                dashed.move(to: NSPoint(x: x(last.t), y: y(last.v)))
                dashed.line(to: NSPoint(x: x(cycleEnd.timeIntervalSince1970), y: y(projected)))
                dashed.lineWidth = 1
                dashed.setLineDash([3, 3], count: 2, phase: 0)
                NSColor.secondaryLabelColor.setStroke()
                dashed.stroke()
            }
        }
    }

    /// Rejilla vertical tenue con los días 1, 8, 15, 22 y 29 del ciclo.
    private func drawAxis(plot: NSRect, x: (Double) -> CGFloat) {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC") ?? .current
        let parts = utc.dateComponents([.year, .month], from: cycleStart)
        let calendar = Calendar.current
        let month = DateFormatter()
        month.locale = Locale(identifier: "es_CL")
        month.dateFormat = "MMM"
        for day in [1, 8, 15, 22, 29] {
            var components = DateComponents()
            components.year = parts.year
            components.month = parts.month
            components.day = day
            guard let date = calendar.date(from: components) else { continue }
            let px = x(date.timeIntervalSince1970)
            guard px >= plot.minX, px <= plot.maxX else { continue }
            let grid = NSBezierPath()
            grid.move(to: NSPoint(x: px, y: plot.minY))
            grid.line(to: NSPoint(x: px, y: plot.maxY))
            grid.lineWidth = 0.5
            NSColor.separatorColor.setStroke()
            grid.stroke()
            let text = day == 1 ? "1 " + month.string(from: date).replacingOccurrences(of: ".", with: "") : "\(day)"
            let size = (text as NSString).size(withAttributes: [.font: Self.font(9)])
            let left = min(max(px - size.width / 2, plot.minX - gutter / 2), bounds.maxX - size.width)
            drawText(text, at: NSPoint(x: left, y: 0), size: 9)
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
enum KiroPanelUI {
    private static let rowWidth = PanelChrome.rowWidth

    /// Dibuja el panel en claro y oscuro con datos fijos, sin abrir ventanas.
    static func render(
        snapshot: Snapshot,
        days: [CreditDay],
        detail: KiroDetail,
        detailRange: String,
        pulse: (rate: Double, multiple: Double, series: [TimedSample])?,
        now: Date,
        to url: URL
    ) throws -> [(url: URL, size: NSSize)] {
        let appearances: [(String, NSAppearance.Name)] = [("light", .aqua), ("dark", .darkAqua)]
        return try appearances.map { suffix, name in
            let appearance = NSAppearance(named: name)!
            let root = PanelChrome.makeRoot(glass: false, appearance: appearance)
            let content = NSStackView()
            PanelChrome.installContent(content, in: root)
            content.addArrangedSubview(card(snapshot: snapshot, detail: detail, pulse: pulse, now: now))
            content.addArrangedSubview(PanelChrome.separator())
            content.addArrangedSubview(historyBlock(snapshot: snapshot, days: days, now: now))
            content.addArrangedSubview(PanelChrome.separator())
            content.addArrangedSubview(detailBlock(detail: detail, range: detailRange, snapshot: snapshot, now: now))
            content.addArrangedSubview(PanelChrome.separator())
            content.addArrangedSubview(footer())
            let output = PanelChrome.renderURL(from: url, suffix: suffix)
            let size = try PanelChrome.snapshotPNG(root: root, appearance: appearance, to: output)
            return (output, size)
        }
    }

    // MARK: Tarjeta

    private static func card(
        snapshot: Snapshot,
        detail: KiroDetail,
        pulse: (rate: Double, multiple: Double, series: [TimedSample])?,
        now: Date
    ) -> NSView {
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
        plan.attributedStringValue = planAndAge(snapshot: snapshot, now: now)
        title.addArrangedSubview(plan)
        box.addArrangedSubview(title)
        box.setCustomSpacing(6, after: title)

        if let credits = snapshot.credits {
            box.addArrangedSubview(creditsBlock(credits, snapshot: snapshot, now: now))
        }
        // Resumen del reparto del ciclo; el desglose por rango vive en Detalle de uso.
        let total = detail.measured
        if total > 0 {
            for origin in detail.origins {
                box.addArrangedSubview(originRow(origin.title, percent: origin.credits / total * 100))
            }
        }
        if let pulse = pulse { box.addArrangedSubview(pulseRow(pulse)) }
        return box
    }

    private static func planAndAge(snapshot: Snapshot, now: Date) -> NSAttributedString {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let result = NSMutableAttributedString()
        func add(_ text: String, _ color: NSColor) {
            result.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]))
        }
        if let plan = snapshot.plan, !plan.isEmpty { add(plan, .secondaryLabelColor) }
        if let fetchedAt = snapshot.fetchedAt {
            if result.length > 0 { add(" · ", .tertiaryLabelColor) }
            add(UsageMath.age(of: fetchedAt, now: now), .tertiaryLabelColor)
        }
        return result
    }

    private static func creditsBlock(_ credits: CreditUsage, snapshot: Snapshot, now: Date) -> NSView {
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
        bar.widthAnchor.constraint(equalToConstant: rowWidth).isActive = true
        box.addArrangedSubview(bar)

        let used = PanelChrome.horizontal()
        let usedText = "\(CreditMath.number(credits.used, decimals: 1)) de "
            + "\(CreditMath.number(credits.limit, decimals: 0)) créditos"
        used.addArrangedSubview(PanelChrome.label(usedText, size: 11, color: .secondaryLabelColor, mono: true))
        used.addArrangedSubview(PanelChrome.expander())
        used.addArrangedSubview(
            PanelChrome.label(resetText(credits.resetsAt), size: 11, color: .tertiaryLabelColor)
        )
        box.addArrangedSubview(used)

        let outlook = PanelChrome.horizontal()
        if let projected = CreditMath.projectedCredits(credits, fetchedAt: snapshot.fetchedAt, now: now) {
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

    private static func originRow(_ name: String, percent: Double) -> NSView {
        let indent: CGFloat = 12
        let width = rowWidth - indent
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: width).isActive = true
        row.addArrangedSubview(PanelChrome.label(name, size: 11, color: .secondaryLabelColor))
        row.addArrangedSubview(PanelChrome.expander())
        row.addArrangedSubview(
            PanelChrome.label(String(format: "%.0f%%", percent), size: 11, color: .secondaryLabelColor, mono: true)
        )
        let bar = DetailBar()
        bar.fraction = percent / 100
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
        let indented = PanelChrome.horizontal()
        indented.addArrangedSubview(spacer)
        indented.addArrangedSubview(column)
        return indented
    }

    private static func pulseRow(_ pulse: (rate: Double, multiple: Double, series: [TimedSample])) -> NSView {
        let row = PanelChrome.horizontal()
        let spark = Sparkline()
        spark.samples = pulse.series
        spark.windowEnd = pulse.series.last?.date ?? Date()
        spark.span = UsageMath.pulseSparkSpan
        spark.maxGap = UsageMath.maximumGap
        spark.translatesAutoresizingMaskIntoConstraints = false
        spark.heightAnchor.constraint(equalToConstant: 16).isActive = true
        spark.widthAnchor.constraint(equalToConstant: 96).isActive = true
        row.addArrangedSubview(PanelChrome.label("Pulso", size: 11, color: .secondaryLabelColor))
        row.addArrangedSubview(
            PanelChrome.label(CreditMath.number(pulse.rate, decimals: 1) + " cr/h", size: 11, mono: true)
        )
        row.setCustomSpacing(8, after: row.arrangedSubviews[1])
        row.addArrangedSubview(spark)
        row.addArrangedSubview(PanelChrome.expander())
        row.addArrangedSubview(
            PanelChrome.label(
                CreditMath.number(pulse.multiple, decimals: 1) + "× habitual", size: 11, color: .tertiaryLabelColor, mono: true
            )
        )
        return row
    }

    // MARK: Historial

    private static func historyBlock(snapshot: Snapshot, days: [CreditDay], now: Date) -> NSView {
        let box = PanelChrome.vertical(spacing: 6)
        let header = PanelChrome.horizontal()
        header.translatesAutoresizingMaskIntoConstraints = false
        header.heightAnchor.constraint(equalToConstant: 24).isActive = true
        header.addArrangedSubview(sectionTitle("▾ Historial"))
        header.addArrangedSubview(PanelChrome.expander())
        for (title, selected) in [("7 d", false), ("30 d", false), ("Ciclo", true)] {
            header.addArrangedSubview(rangeButton(title, selected: selected))
        }
        box.addArrangedSubview(header)

        let chart = CreditChartView()
        chart.days = days
        chart.now = now
        if let credits = snapshot.credits, let end = credits.resetsAt {
            var utc = Calendar(identifier: .gregorian)
            utc.timeZone = TimeZone(identifier: "UTC") ?? .current
            chart.cycleEnd = end
            chart.cycleStart = utc.date(byAdding: .month, value: -1, to: end) ?? end
            chart.projected = CreditMath.projectedCredits(credits, fetchedAt: snapshot.fetchedAt, now: now)
        }
        chart.translatesAutoresizingMaskIntoConstraints = false
        chart.heightAnchor.constraint(equalToConstant: CreditChartView.height).isActive = true
        chart.widthAnchor.constraint(equalToConstant: rowWidth).isActive = true
        box.addArrangedSubview(chart)

        let peak = days.map(\.credits).max() ?? 0
        let total = days.reduce(0) { $0 + $1.credits }
        let projected = chart.projected.map { " · Cierre ~\(CreditMath.number($0, decimals: 0))" } ?? ""
        box.addArrangedSubview(
            PanelChrome.label(
                "Pico diario \(CreditMath.number(peak, decimals: 1)) cr · Ciclo \(CreditMath.number(total, decimals: 1)) cr\(projected)",
                size: 11, color: .secondaryLabelColor, mono: true
            )
        )
        return box
    }

    // MARK: Detalle de uso

    private static func detailBlock(detail: KiroDetail, range: String, snapshot: Snapshot, now: Date) -> NSView {
        let box = PanelChrome.vertical(spacing: 6)
        let header = PanelChrome.horizontal()
        header.translatesAutoresizingMaskIntoConstraints = false
        header.heightAnchor.constraint(equalToConstant: 24).isActive = true
        header.addArrangedSubview(sectionTitle("▾ Detalle de uso"))
        header.addArrangedSubview(PanelChrome.expander())
        for title in ["Hoy", "7 d", "Ciclo"] {
            header.addArrangedSubview(rangeButton(title, selected: title == range))
        }
        box.addArrangedSubview(header)

        let total = detail.measured
        for origin in detail.origins {
            let percent = total > 0 ? origin.credits / total * 100 : 0
            let line = PanelChrome.horizontal()
            line.spacing = 6
            let name = PanelChrome.label(origin.title, size: 12)
            name.translatesAutoresizingMaskIntoConstraints = false
            name.widthAnchor.constraint(equalToConstant: 72).isActive = true
            let bar = DetailBar()
            bar.fraction = percent / 100
            bar.translatesAutoresizingMaskIntoConstraints = false
            bar.widthAnchor.constraint(equalToConstant: 130).isActive = true
            bar.heightAnchor.constraint(equalToConstant: 8).isActive = true
            let value = PanelChrome.label(String(format: "%.0f %%", percent), size: 11, mono: true)
            value.alignment = .right
            value.translatesAutoresizingMaskIntoConstraints = false
            value.widthAnchor.constraint(equalToConstant: 44).isActive = true
            line.addArrangedSubview(name)
            line.addArrangedSubview(bar)
            line.addArrangedSubview(value)
            line.addArrangedSubview(PanelChrome.expander())
            let item = PanelChrome.vertical(spacing: 1)
            item.addArrangedSubview(line)
            let sessions = origin.sessions == 1 ? "1 sesión" : "\(origin.sessions) sesiones"
            let sub = PanelChrome.label(
                "\(CreditMath.number(origin.credits, decimals: 1)) cr · \(sessions)",
                size: 10, color: .secondaryLabelColor, mono: true
            )
            let indented = PanelChrome.horizontal()
            indented.addArrangedSubview(sub)
            indented.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 0)
            item.addArrangedSubview(indented)
            box.addArrangedSubview(item)
        }

        if !detail.models.isEmpty, total > 0 {
            let text = detail.models
                .map { "\($0.name) \(String(format: "%.0f", $0.credits / total * 100)) %" }
                .joined(separator: " · ")
            box.addArrangedSubview(PanelChrome.label(text, size: 11, color: .secondaryLabelColor, mono: true))
        }

        if !detail.topSessions.isEmpty {
            box.setCustomSpacing(10, after: box.arrangedSubviews[box.arrangedSubviews.count - 1])
            box.addArrangedSubview(PanelChrome.label("Sesiones más costosas", size: 11, weight: .semibold))
            for session in detail.topSessions {
                let row = PanelChrome.horizontal()
                let name = PanelChrome.label(session.title, size: 11, color: .secondaryLabelColor)
                name.lineBreakMode = .byTruncatingTail
                name.translatesAutoresizingMaskIntoConstraints = false
                name.widthAnchor.constraint(equalToConstant: 168).isActive = true
                row.addArrangedSubview(name)
                row.addArrangedSubview(PanelChrome.label(session.origin, size: 10, color: .tertiaryLabelColor))
                row.addArrangedSubview(PanelChrome.expander())
                row.addArrangedSubview(
                    PanelChrome.label(CreditMath.number(session.credits, decimals: 1) + " cr", size: 11, mono: true)
                )
                box.addArrangedSubview(row)
            }
        }

        if let credits = snapshot.credits, credits.used > 0 {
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
        let day = DateFormatter()
        day.locale = Locale(identifier: "es_CL")
        day.dateFormat = "d MMM"
        if let first = detail.firstDay {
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

    // MARK: Piezas comunes

    private static func footer() -> NSView {
        let actions = PanelChrome.horizontal()
        actions.addArrangedSubview(
            PanelChrome.label("Próxima lectura en 3 min", size: 11, color: .tertiaryLabelColor, mono: true)
        )
        actions.addArrangedSubview(PanelChrome.expander())
        let quit = NSButton(title: "Salir", target: nil, action: nil)
        quit.isBordered = false
        quit.contentTintColor = .controlAccentColor
        actions.addArrangedSubview(quit)
        return actions
    }

    private static func sectionTitle(_ text: String) -> NSButton {
        let button = NSButton(title: "", target: nil, action: nil)
        button.isBordered = false
        button.attributedTitle = NSAttributedString(
            string: text,
            attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.labelColor]
        )
        return button
    }

    private static func rangeButton(_ title: String, selected: Bool) -> NSButton {
        let button = NSButton(title: "", target: nil, action: nil)
        button.isBordered = false
        button.attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: selected ? .semibold : .regular),
                .foregroundColor: selected ? NSColor.labelColor : NSColor.tertiaryLabelColor
            ]
        )
        return button
    }

    private static func resetText(_ date: Date?) -> String {
        guard let date = date else { return "" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "es_CL")
        formatter.dateFormat = "EEE d MMM"
        return "hasta el \(formatter.string(from: date).replacingOccurrences(of: ".", with: ""))"
    }

    // MARK: Barra de menús

    /// Tira de la barra de menús con los dos ítems: Claude y Codex juntos, y Kiro aparte.
    static func renderMenuBar(kiroPercent: Double, to url: URL) throws {
        let height: CGFloat = 24
        let width: CGFloat = 250
        let scale: CGFloat = 2
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(width * scale), pixelsHigh: Int(height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return }
        rep.size = NSSize(width: width, height: height)
        let appearance = NSAppearance(named: .darkAqua)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        appearance.performAsCurrentDrawingAppearance {
            NSColor(calibratedWhite: 0.16, alpha: 1).setFill()
            NSBezierPath(rect: NSRect(x: 0, y: 0, width: width, height: height)).fill()
            let base: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular),
                .foregroundColor: NSColor.white
            ]
            func item(_ parts: [(String?, String)]) -> NSAttributedString {
                let result = NSMutableAttributedString()
                for (index, part) in parts.enumerated() {
                    if index > 0 { result.append(NSAttributedString(string: "   ", attributes: base)) }
                    if let id = part.0, let image = ProviderIcon.image(for: id, pointSize: 11) {
                        let attachment = NSTextAttachment()
                        attachment.image = image.tinted(.white)
                        attachment.bounds = NSRect(x: 0, y: -1, width: 12, height: 12)
                        result.append(NSAttributedString(attachment: attachment))
                        result.append(NSAttributedString(string: " ", attributes: base))
                    }
                    result.append(NSAttributedString(string: part.1, attributes: base))
                }
                return result
            }
            let claude = item([("claude", "62%"), ("codex", "4%")])
            let kiro = item([("kiro", CreditMath.percentText(kiroPercent))])
            claude.draw(at: NSPoint(x: 10, y: 4))
            // Separación visual entre los dos ítems, como los de cualquier app en la barra.
            NSColor(calibratedWhite: 1, alpha: 0.12).setFill()
            NSBezierPath(roundedRect: NSRect(x: 112, y: 3, width: 118, height: 18), xRadius: 5, yRadius: 5).fill()
            kiro.draw(at: NSPoint(x: 120, y: 4))
        }
        NSGraphicsContext.restoreGraphicsState()
        if let data = rep.representation(using: .png, properties: [:]) { try data.write(to: url) }
    }
}

private extension NSImage {
    /// Copia del símbolo pintada de un color, para dibujarlo fuera de un botón de la barra.
    func tinted(_ color: NSColor) -> NSImage {
        let image = copy() as! NSImage
        image.lockFocus()
        color.set()
        NSRect(origin: .zero, size: image.size).fill(using: .sourceAtop)
        image.unlockFocus()
        image.isTemplate = false
        return image
    }
}
