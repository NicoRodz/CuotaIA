import AppKit

/// Color de un nivel: acento del sistema en normal, naranja en advertencia, rojo en crítico.
func levelColor(_ level: StatLevel) -> NSColor {
    switch level {
    case .ok: return .controlAccentColor
    case .warn: return .systemOrange
    case .crit: return .systemRed
    }
}

/// Vista dibujada cuyos valores (0…1) se interpolan hacia el nuevo objetivo, sin parpadeo al refrescar.
class TweenView: NSView {
    private(set) var displayed: [CGFloat] = []
    private var from: [CGFloat] = []
    private var target: [CGFloat] = []
    private var startedAt = Date()
    private var timer: Timer?
    private let duration: TimeInterval = 0.35

    override var isFlipped: Bool { false }

    func set(_ values: [CGFloat], animated: Bool) {
        target = values
        guard animated, window != nil, displayed.count == values.count, displayed != values else {
            timer?.invalidate()
            timer = nil
            displayed = values
            needsDisplay = true
            return
        }
        from = displayed
        startedAt = Date()
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.step() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func step() {
        let t = min(1, Date().timeIntervalSince(startedAt) / duration)
        let eased = CGFloat(1 - pow(1 - t, 3))
        displayed = zip(from, target).map { $0 + ($1 - $0) * eased }
        needsDisplay = true
        if t >= 1 {
            timer?.invalidate()
            timer = nil
        }
    }

    deinit { timer?.invalidate() }
}

/// Barra horizontal de una sola magnitud (swap), mismo aspecto que `ProgressView`.
final class LevelBar: TweenView {
    var level: StatLevel = .ok { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds
        let radius = rect.height / 2
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        let fraction = min(1, max(0, displayed.first ?? 0))
        guard fraction > 0 else { return }
        levelColor(level).setFill()
        let width = max(rect.height, rect.width * fraction)
        NSBezierPath(
            roundedRect: NSRect(x: 0, y: 0, width: width, height: rect.height),
            xRadius: radius,
            yRadius: radius
        ).fill()
    }
}

/// Colores de los segmentos de memoria.
func segmentColor(_ kind: SystemStatsSpec.Segment.Kind) -> NSColor {
    switch kind {
    case .app: return .systemBlue
    case .wired: return .systemPurple
    case .compressed: return .systemTeal
    case .free: return .clear
    }
}

/// Barra segmentada de memoria: app / wired / comprimida; el resto queda como pista.
final class SegmentBar: TweenView {
    static let kinds: [SystemStatsSpec.Segment.Kind] = [.app, .wired, .compressed]

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds
        let radius = rect.height / 2
        let clip = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        NSColor.quaternaryLabelColor.setFill()
        clip.fill()
        NSGraphicsContext.saveGraphicsState()
        clip.addClip()
        var x: CGFloat = 0
        for (index, fraction) in displayed.enumerated() where index < SegmentBar.kinds.count {
            let width = rect.width * min(1, max(0, fraction))
            guard width > 0 else { continue }
            segmentColor(SegmentBar.kinds[index]).setFill()
            // Un hilo de 1 pt entre segmentos, para leerlos sin leyenda.
            NSRect(x: x, y: 0, width: max(0, width - (index < 2 ? 1 : 0)), height: rect.height).fill()
            x += width
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// Mini barras verticales por núcleo, agrupadas P y E, con su rótulo debajo.
final class CoreBars: TweenView {
    var performanceCount = 0 { didSet { needsDisplay = true } }
    var efficiencyCount = 0 { didSet { needsDisplay = true } }
    private let captionHeight: CGFloat = 14
    private let gap: CGFloat = 5
    private let groupGap: CGFloat = 18

    override var intrinsicContentSize: NSSize { NSSize(width: PanelChrome.rowWidth, height: 72) }

    override func draw(_ dirtyRect: NSRect) {
        let total = performanceCount + efficiencyCount
        guard total > 0 else { return }
        let groups = [(performanceCount, "P", 1.0), (efficiencyCount, "E", 0.5)].filter { $0.0 > 0 }
        let usable = bounds.width - (groups.count > 1 ? groupGap : 0)
        let barWidth = (usable - gap * CGFloat(total - groups.count)) / CGFloat(total)
        let barsRect = NSRect(x: 0, y: captionHeight, width: bounds.width, height: bounds.height - captionHeight)
        var x: CGFloat = 0
        var index = 0
        let caption: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10, weight: .medium),
            .foregroundColor: NSColor.tertiaryLabelColor
        ]
        for (count, name, alpha) in groups {
            let groupStart = x
            for _ in 0..<count {
                let fraction = index < displayed.count ? min(1, max(0, displayed[index])) : 0
                let track = NSRect(x: x, y: barsRect.minY, width: barWidth, height: barsRect.height)
                NSColor.quaternaryLabelColor.setFill()
                NSBezierPath(roundedRect: track, xRadius: 3, yRadius: 3).fill()
                // Un núcleo ocioso deja una astilla de 4 pt; con 0 exacto no se dibuja relleno.
                let height = fraction > 0.005 ? max(4, barsRect.height * fraction) : 0
                if height > 0 {
                    NSColor.controlAccentColor.withAlphaComponent(alpha).setFill()
                    NSBezierPath(
                        roundedRect: NSRect(x: x, y: barsRect.minY, width: barWidth, height: height),
                        xRadius: 3,
                        yRadius: 3
                    ).fill()
                }
                x += barWidth + gap
                index += 1
            }
            x -= gap
            let text = NSAttributedString(string: name, attributes: caption)
            let size = text.size()
            text.draw(at: NSPoint(x: groupStart + (x - groupStart - size.width) / 2, y: 0))
            x += groupGap
        }
    }
}

/// Gráfico de línea con relleno suave de una serie 0…100 sobre un eje de tiempo: los últimos 5 min
/// terminan en `windowEnd`, y cada muestra se ubica por su instante (no por su índice), de modo que
/// las cadencias de 10 s y de 2 s conviven sin deformar la gráfica.
final class Sparkline: NSView {
    var samples: [TimedSample] = [] { didSet { needsDisplay = true } }
    var windowEnd = Date() { didSet { needsDisplay = true } }
    var span = SystemHistory.window

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 0, dy: 2)
        let base = NSBezierPath()
        base.move(to: NSPoint(x: bounds.minX, y: rect.minY))
        base.line(to: NSPoint(x: bounds.maxX, y: rect.minY))
        NSColor.quaternaryLabelColor.setStroke()
        base.lineWidth = 1
        base.stroke()
        let accent = NSColor.controlAccentColor
        for segment in TimeSeries.segments(samples, end: windowEnd, window: span) where segment.count > 1 {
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

/// Punto de color de la leyenda.
final class DotView: NSView {
    var color: NSColor = .clear { didSet { needsDisplay = true } }
    override var intrinsicContentSize: NSSize { NSSize(width: 8, height: 8) }

    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        NSBezierPath(ovalIn: bounds).fill()
    }
}

/// Píldora de estado (presión de memoria) con el tono del nivel.
final class ChipView: NSView {
    var text = "" { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    var level: StatLevel = .ok { didSet { needsDisplay = true } }
    private let font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
    private let padding = NSSize(width: 8, height: 3)

    override var intrinsicContentSize: NSSize {
        let size = (text as NSString).size(withAttributes: [.font: font])
        return NSSize(width: ceil(size.width) + padding.width * 2, height: ceil(size.height) + padding.height * 2)
    }

    override func draw(_ dirtyRect: NSRect) {
        let tone = level == .ok ? NSColor.secondaryLabelColor : levelColor(level)
        tone.withAlphaComponent(level == .ok ? 0.12 : 0.18).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: tone]
        let size = (text as NSString).size(withAttributes: attributes)
        (text as NSString).draw(
            at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2),
            withAttributes: attributes
        )
    }
}

/// Fila de la lista de procesos: nombre, barra relativa al primero y valor.
final class ProcessRowView: NSStackView {
    private let name = PanelChrome.label("", size: 12)
    private let bar = LevelBar()
    private let value = PanelChrome.label("", size: 12, color: .secondaryLabelColor, mono: true)

    init() {
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        spacing = 8
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: PanelChrome.rowWidth).isActive = true
        name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        name.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        bar.setContentHuggingPriority(.required, for: .horizontal)
        value.setContentHuggingPriority(.required, for: .horizontal)
        bar.translatesAutoresizingMaskIntoConstraints = false
        value.alignment = .right
        value.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            bar.widthAnchor.constraint(equalToConstant: 44),
            bar.heightAnchor.constraint(equalToConstant: 4),
            value.widthAnchor.constraint(equalToConstant: 62)
        ])
        addArrangedSubview(name)
        addArrangedSubview(bar)
        addArrangedSubview(value)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) no se usa") }

    func set(_ row: SystemStatsSpec.ProcessRow, animated: Bool) {
        hasNoContent = false
        name.stringValue = row.name
        name.textColor = .labelColor
        value.stringValue = row.value
        bar.isHidden = false
        bar.set([CGFloat(row.fraction)], animated: animated)
    }

    /// Sin datos para esta posición: la fila se oculta.
    private(set) var hasNoContent = false

    func clear() {
        hasNoContent = true
        name.stringValue = ""
        value.stringValue = ""
    }

    func setPlaceholder(_ text: String) {
        hasNoContent = false
        name.stringValue = text
        name.textColor = .secondaryLabelColor
        value.stringValue = ""
        bar.isHidden = true
    }
}
