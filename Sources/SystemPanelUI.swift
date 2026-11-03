import AppKit

/// Panel de vidrio del módulo Sistema: mismo anclaje, ancho y estilo que el panel de cuota.
///
/// Las vistas se crean una vez y `update` solo cambia sus valores, para que las barras se animen
/// en vez de reconstruirse.
final class SystemPanelUI {
    private let glass: NSView
    private let content = NSStackView()
    private var presenter: PanelPresenter?

    private let memoryChip = ChipView()
    private let memoryHeadline = PanelChrome.label("", size: 32, weight: .light, mono: true)
    private let memoryTotal = PanelChrome.label("", size: 11, color: .secondaryLabelColor, mono: true)
    private let segmentBar = SegmentBar()
    private var legendValues: [SystemStatsSpec.Segment.Kind: NSTextField] = [:]
    private let swapValue = PanelChrome.label("", size: 12, mono: true)
    private let swapBar = LevelBar()
    private let cpuHeadline = PanelChrome.label("", size: 32, weight: .light, mono: true)
    private let cpuDetail = PanelChrome.label("", size: 11, color: .secondaryLabelColor)
    private let cpuSpark = Sparkline()
    private let coreBars = CoreBars()
    private let gpuHeadline = PanelChrome.label("", size: 32, weight: .light, mono: true)
    private let gpuSpark = Sparkline()
    private let gpuMemory = PanelChrome.label("", size: 12, mono: true)

    var onClose: (() -> Void)? {
        get { presenter?.onClose }
        set { presenter?.onClose = newValue }
    }

    var isOpen: Bool { presenter?.isOpen ?? false }
    var closedByCurrentClick: Bool { presenter?.closedByCurrentClick ?? false }
    var window: NSWindow? { presenter?.window }

    init() {
        glass = PanelChrome.makeRoot(glass: true, appearance: nil)
        PanelChrome.installContent(content, in: glass)
        build()
        presenter = PanelPresenter(glass: glass)
    }

    private init(opaque root: NSView) {
        glass = root
        PanelChrome.installContent(content, in: glass)
        build()
    }

    func show(relativeTo button: NSView, item: NSStatusItem) {
        presenter?.show(relativeTo: button, item: item)
    }

    func dismiss() { presenter?.dismiss() }

    /// Vuelca el snapshot y el historial en las vistas existentes.
    func update(snapshot: SystemSnapshot, history: SystemHistory, animated: Bool = true) {
        let spec = SystemStatsSpec.panel(snapshot)
        memoryChip.text = spec.pressureText
        memoryChip.level = spec.pressureLevel
        memoryHeadline.stringValue = spec.memoryHeadline
        memoryTotal.stringValue = "\(spec.memoryTotal) · \(spec.memoryPercent)"
        segmentBar.set(spec.segments.prefix(3).map { CGFloat($0.fraction) }, animated: animated)
        for segment in spec.segments { legendValues[segment.kind]?.stringValue = "\(segment.value) GB" }
        swapValue.stringValue = spec.swapText
        swapBar.level = spec.swapLevel
        swapBar.set([CGFloat(spec.swapFraction)], animated: animated)
        cpuHeadline.stringValue = spec.cpuHeadline
        cpuDetail.stringValue = spec.performanceCount + spec.efficiencyCount > 0
            ? "\(spec.performanceCount) P · \(spec.efficiencyCount) E" : ""
        cpuSpark.values = history.cpu.values
        coreBars.performanceCount = spec.performanceCount
        coreBars.efficiencyCount = spec.efficiencyCount
        coreBars.set(spec.cpuCores.map { CGFloat($0.fraction) }, animated: animated)
        gpuHeadline.stringValue = spec.gpuHeadline
        gpuSpark.values = history.gpu.values
        gpuMemory.stringValue = spec.gpuMemory
        presenter?.layout()
    }

    /// Renderiza claro y oscuro a PNG sin abrir ventanas.
    static func render(snapshot: SystemSnapshot, history: SystemHistory, to url: URL) throws
        -> [(url: URL, size: NSSize)] {
        let appearances: [(String, NSAppearance.Name)] = [("light", .aqua), ("dark", .darkAqua)]
        return try appearances.map { suffix, name in
            let appearance = NSAppearance(named: name)!
            let root = PanelChrome.makeRoot(glass: false, appearance: appearance)
            let ui = SystemPanelUI(opaque: root)
            ui.update(snapshot: snapshot, history: history, animated: false)
            let output = PanelChrome.renderURL(from: url, suffix: suffix)
            let size = try PanelChrome.snapshotPNG(root: root, appearance: appearance, to: output)
            return (output, size)
        }
    }

    // MARK: Construcción

    private func build() {
        content.addArrangedSubview(memorySection())
        content.addArrangedSubview(PanelChrome.separator())
        content.addArrangedSubview(cpuSection())
        content.addArrangedSubview(PanelChrome.separator())
        content.addArrangedSubview(gpuSection())
    }

    private func sectionHeader(symbols: [String], title: String, trailing: NSView) -> NSView {
        let row = PanelChrome.horizontal()
        if let mark = icon(symbols) {
            row.addArrangedSubview(mark)
            row.setCustomSpacing(6, after: mark)
        }
        row.addArrangedSubview(PanelChrome.label(title, size: 14, weight: .semibold))
        row.addArrangedSubview(PanelChrome.expander())
        row.addArrangedSubview(trailing)
        return row
    }

    private func icon(_ names: [String]) -> NSView? {
        let configuration = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        for name in names {
            guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(configuration) else { continue }
            image.isTemplate = true
            let view = NSImageView(image: image)
            view.contentTintColor = .labelColor
            view.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                view.widthAnchor.constraint(equalToConstant: 16),
                view.heightAnchor.constraint(equalToConstant: 16)
            ])
            return view
        }
        return nil
    }

    private func headlineRow(_ value: NSTextField, trailing: NSView, baseline: Bool = false) -> NSView {
        let row = PanelChrome.horizontal()
        row.alignment = baseline ? .lastBaseline : .centerY
        row.addArrangedSubview(value)
        row.addArrangedSubview(PanelChrome.expander())
        row.addArrangedSubview(trailing)
        return row
    }

    private func fixed(_ view: NSView, width: CGFloat = PanelChrome.rowWidth, height: CGFloat) -> NSView {
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(equalToConstant: width),
            view.heightAnchor.constraint(equalToConstant: height)
        ])
        return view
    }

    private func memorySection() -> NSView {
        let box = PanelChrome.vertical(spacing: 8)
        box.addArrangedSubview(sectionHeader(symbols: ["memorychip", "square.stack.3d.up"], title: "Memoria", trailing: memoryChip))
        box.setCustomSpacing(6, after: box.arrangedSubviews[0])
        box.addArrangedSubview(headlineRow(memoryHeadline, trailing: memoryTotal, baseline: true))
        box.addArrangedSubview(fixed(segmentBar, height: 8))
        box.setCustomSpacing(10, after: segmentBar)
        box.addArrangedSubview(legendRow([.app, .wired]))
        box.addArrangedSubview(legendRow([.compressed, .free]))
        box.setCustomSpacing(14, after: box.arrangedSubviews.last!)

        let swap = PanelChrome.horizontal()
        swap.addArrangedSubview(PanelChrome.label("Swap", size: 12))
        swap.addArrangedSubview(PanelChrome.expander())
        swap.addArrangedSubview(swapValue)
        box.addArrangedSubview(swap)
        box.setCustomSpacing(5, after: swap)
        box.addArrangedSubview(fixed(swapBar, height: 6))
        return box
    }

    /// Dos celdas de leyenda (punto, nombre, valor a la derecha) que suman el ancho de la fila.
    private func legendRow(_ kinds: [SystemStatsSpec.Segment.Kind]) -> NSView {
        let row = PanelChrome.horizontal()
        row.distribution = .fillEqually
        row.spacing = 14
        for kind in kinds {
            let cell = NSStackView()
            cell.orientation = .horizontal
            cell.alignment = .centerY
            cell.spacing = 5
            let dot = DotView()
            dot.color = kind == .free ? .quaternaryLabelColor : segmentColor(kind)
            let title: String
            switch kind {
            case .app: title = "App"
            case .wired: title = "Wired"
            case .compressed: title = "Comprimida"
            case .free: title = "Libre"
            }
            let value = PanelChrome.label("", size: 11, color: .secondaryLabelColor, mono: true)
            legendValues[kind] = value
            cell.addArrangedSubview(dot)
            cell.addArrangedSubview(PanelChrome.label(title, size: 11, color: .secondaryLabelColor))
            cell.addArrangedSubview(PanelChrome.expander())
            cell.addArrangedSubview(value)
            row.addArrangedSubview(cell)
        }
        return row
    }

    private func cpuSection() -> NSView {
        let box = PanelChrome.vertical(spacing: 8)
        box.addArrangedSubview(sectionHeader(symbols: ["cpu"], title: "CPU", trailing: cpuDetail))
        box.setCustomSpacing(6, after: box.arrangedSubviews[0])
        box.addArrangedSubview(headlineRow(cpuHeadline, trailing: fixed(cpuSpark, width: 160, height: 32)))
        box.addArrangedSubview(fixed(coreBars, height: 72))
        return box
    }

    private func gpuSection() -> NSView {
        let box = PanelChrome.vertical(spacing: 8)
        box.addArrangedSubview(sectionHeader(symbols: ["display", "rectangle.on.rectangle"], title: "GPU", trailing: NSView()))
        box.setCustomSpacing(6, after: box.arrangedSubviews[0])
        box.addArrangedSubview(headlineRow(gpuHeadline, trailing: fixed(gpuSpark, width: 160, height: 32)))
        let memory = PanelChrome.horizontal()
        memory.addArrangedSubview(PanelChrome.label("Memoria en uso", size: 12, color: .secondaryLabelColor))
        memory.addArrangedSubview(PanelChrome.expander())
        memory.addArrangedSubview(gpuMemory)
        box.addArrangedSubview(memory)
        return box
    }
}
