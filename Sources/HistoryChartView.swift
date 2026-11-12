import AppKit

/// Gráfico del historial de uso en Core Graphics: la ventana de 5 h como área en diente de sierra
/// (cada reset es una caída), la semana como línea sin relleno y los umbrales 75/90.
///
/// Todos los colores se resuelven dentro de `draw(_:)`: un `cgColor` guardado en una capa quedaría
/// fijo al cambiar de tema. La altura es fija, haya datos o no, para que el panel no salte.
final class HistoryChartView: NSView {
    var series: UsageMath.ChartSeries? { didSet { needsDisplay = true } }
    /// Instante del borde derecho del eje X.
    var end = Date() { didSet { needsDisplay = true } }

    static let height: CGFloat = 84
    private let gutter: CGFloat = 20
    private let axisHeight: CGFloat = 13
    private let topMargin: CGFloat = 4

    override var isFlipped: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let plot = NSRect(
            x: gutter, y: axisHeight, width: bounds.width - gutter, height: bounds.height - axisHeight - topMargin
        )
        func y(_ value: Double) -> CGFloat { plot.minY + plot.height * CGFloat(min(100, max(0, value)) / 100) }
        let range = series?.range ?? .day
        let start = end.addingTimeInterval(-range.seconds)
        func x(_ t: Double) -> CGFloat {
            plot.minX + plot.width * CGFloat((t - start.timeIntervalSince1970) / range.seconds)
        }

        drawAxis(plot: plot, range: range, start: start, x: x)

        // Umbrales: líneas finas al 50 %, sin cambiar el color del gráfico por severidad.
        for (level, color, label) in [(90.0, NSColor.systemRed, "90"), (75.0, NSColor.systemOrange, "75")] {
            let line = NSBezierPath()
            line.move(to: NSPoint(x: plot.minX, y: y(level)))
            line.line(to: NSPoint(x: plot.maxX, y: y(level)))
            line.lineWidth = 0.5
            line.setLineDash([2, 2], count: 2, phase: 0)
            color.withAlphaComponent(0.5).setStroke()
            line.stroke()
            drawText(label, at: NSPoint(x: 0, y: y(level) - 5), color: .tertiaryLabelColor, size: 8.5)
        }
        let base = NSBezierPath()
        base.move(to: NSPoint(x: plot.minX, y: plot.minY))
        base.line(to: NSPoint(x: plot.maxX, y: plot.minY))
        base.lineWidth = 1
        NSColor.quaternaryLabelColor.setStroke()
        base.stroke()

        guard let series = series, !series.isGathering else {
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

        let accent = NSColor.controlAccentColor
        let segments = series.segments
        // 5 h: área al 25 % con borde de 1 pt.
        for segment in segments {
            if segment.count == 1, let only = segment.first {
                accent.setFill()
                NSBezierPath(ovalIn: NSRect(x: x(only.t) - 1.5, y: y(only.s) - 1.5, width: 3, height: 3)).fill()
                continue
            }
            let top = NSBezierPath()
            top.move(to: NSPoint(x: x(segment[0].t), y: y(segment[0].s)))
            for point in segment.dropFirst() { top.line(to: NSPoint(x: x(point.t), y: y(point.s))) }
            let area = top.copy() as! NSBezierPath
            area.line(to: NSPoint(x: x(segment.last!.t), y: plot.minY))
            area.line(to: NSPoint(x: x(segment[0].t), y: plot.minY))
            area.close()
            accent.withAlphaComponent(0.25).setFill()
            area.fill()
            top.lineWidth = 1
            top.lineJoinStyle = .round
            accent.setStroke()
            top.stroke()
        }
        // Semana: línea de 1,5 pt sin relleno; se distingue del área por forma, no solo por color.
        for segment in segments where segment.count > 1 {
            let line = NSBezierPath()
            line.move(to: NSPoint(x: x(segment[0].t), y: y(segment[0].w)))
            for point in segment.dropFirst() { line.line(to: NSPoint(x: x(point.t), y: y(point.w))) }
            line.lineWidth = 1.5
            line.lineJoinStyle = .round
            line.lineCapStyle = .round
            NSColor.labelColor.setStroke()
            line.stroke()
        }
    }

    /// Rejilla vertical tenue y etiquetas del eje X: el eje abarca siempre el rango completo.
    private func drawAxis(plot: NSRect, range: UsageMath.ChartRange, start: Date, x: (Double) -> CGFloat) {
        for (date, label) in Self.ticks(range: range, start: start, end: end) {
            let px = x(date.timeIntervalSince1970)
            guard px >= plot.minX, px <= plot.maxX else { continue }
            let grid = NSBezierPath()
            grid.move(to: NSPoint(x: px, y: plot.minY))
            grid.line(to: NSPoint(x: px, y: plot.maxY))
            grid.lineWidth = 0.5
            NSColor.separatorColor.setStroke()
            grid.stroke()
            let size = (label as NSString).size(withAttributes: [.font: Self.axisFont])
            let left = min(max(px - size.width / 2, plot.minX - gutter / 2), bounds.maxX - size.width)
            drawText(label, at: NSPoint(x: left, y: 0), color: .tertiaryLabelColor, size: 9)
        }
    }

    private static let axisFont = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular)

    private func drawText(_ text: String, at point: NSPoint, color: NSColor, size: CGFloat) {
        (text as NSString).draw(
            at: point,
            withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular), .foregroundColor: color]
        )
    }

    /// Marcas del eje X en hora local: cada 6 h en 24 h, cada medianoche (día de la semana) en 7 d y
    /// cada dos medianoches (día del mes) en 14 d.
    static func ticks(range: UsageMath.ChartRange, start: Date, end: Date) -> [(Date, String)] {
        var calendar = Calendar.current
        calendar.locale = Locale(identifier: "es_CL")
        var result: [(Date, String)] = []
        switch range {
        case .day:
            var cursor = calendar.nextDate(
                after: start, matching: DateComponents(minute: 0, second: 0), matchingPolicy: .nextTime
            ) ?? start
            while cursor <= end {
                let hour = calendar.component(.hour, from: cursor)
                if hour % 6 == 0 { result.append((cursor, String(format: "%02d", hour))) }
                cursor = cursor.addingTimeInterval(3_600)
            }
        case .week, .fortnight:
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "es_CL")
            formatter.dateFormat = range == .week ? "EEE" : "d"
            var midnights: [Date] = []
            var cursor = calendar.nextDate(after: start, matching: DateComponents(hour: 0, minute: 0), matchingPolicy: .nextTime)
            while let date = cursor, date <= end {
                midnights.append(date)
                cursor = calendar.date(byAdding: .day, value: 1, to: date)
            }
            // En 14 d, cada dos días contando desde el más reciente.
            let step = range == .week ? 1 : 2
            for (offset, date) in midnights.reversed().enumerated() where offset % step == 0 {
                result.append((date, formatter.string(from: date).replacingOccurrences(of: ".", with: "")))
            }
        }
        return result
    }
}
