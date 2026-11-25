import AppKit

/// Valor con su instante. La serie se indexa por tiempo, no por posición: las muestras llegan con
/// cadencias distintas y por índice el eje X las mezclaría.
struct TimedSample: Equatable {
    var date: Date
    var value: Double
}

/// Geometría pura del sparkline: posición X por tiempo, no por índice.
enum TimeSeries {
    /// Puntos (x, y) en 0…1, agrupados en tramos continuos. x = 1 en `end`, x = 0 en `end - window`.
    /// Las muestras fuera de la ventana se omiten; un hueco mayor a `maxGap` corta la línea en vez
    /// de unir los extremos.
    static func segments(_ samples: [TimedSample], end: Date, window: TimeInterval,
                         maxGap: TimeInterval) -> [[(x: Double, y: Double)]] {
        var result: [[(x: Double, y: Double)]] = []
        var current: [(x: Double, y: Double)] = []
        var lastDate: Date?
        for sample in samples {
            let age = end.timeIntervalSince(sample.date)
            guard age >= 0, age <= window else { continue }
            if let last = lastDate, sample.date.timeIntervalSince(last) > maxGap {
                result.append(current)
                current = []
            }
            current.append((x: 1 - age / window, y: min(1, max(0, sample.value / 100))))
            lastDate = sample.date
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}

/// Gráfico de línea con relleno suave de una serie 0…100 sobre un eje de tiempo que termina en
/// `windowEnd`; cada muestra se ubica por su instante.
final class Sparkline: NSView {
    var samples: [TimedSample] = [] { didSet { needsDisplay = true } }
    var windowEnd = Date() { didSet { needsDisplay = true } }
    var span: TimeInterval = UsageMath.pulseSparkSpan
    /// Hueco que corta la línea.
    var maxGap: TimeInterval = UsageMath.maximumGap

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 0, dy: 2)
        let base = NSBezierPath()
        base.move(to: NSPoint(x: bounds.minX, y: rect.minY))
        base.line(to: NSPoint(x: bounds.maxX, y: rect.minY))
        NSColor.quaternaryLabelColor.setStroke()
        base.lineWidth = 1
        base.stroke()
        let accent = NSColor.controlAccentColor
        for segment in TimeSeries.segments(samples, end: windowEnd, window: span, maxGap: maxGap) where segment.count > 1 {
            let points = segment.map {
                NSPoint(x: rect.minX + rect.width * CGFloat($0.x), y: rect.minY + rect.height * CGFloat($0.y))
            }
            let line = NSBezierPath()
            line.move(to: points[0])
            points.dropFirst().forEach { line.line(to: $0) }
            let fill = line.copy() as! NSBezierPath
            fill.line(to: NSPoint(x: points.last!.x, y: rect.minY))
            fill.line(to: NSPoint(x: points[0].x, y: rect.minY))
            fill.close()
            NSGradient(colors: [accent.withAlphaComponent(0.28), accent.withAlphaComponent(0.02)])?
                .draw(in: fill, angle: -90)
            accent.setStroke()
            line.lineWidth = 1.5
            line.lineJoinStyle = .round
            line.lineCapStyle = .round
            line.stroke()
        }
    }
}
