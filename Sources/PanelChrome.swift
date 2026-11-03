import AppKit

/// Panel que puede recibir foco sin activar la aplicación anfitriona.
final class QuotaPanel: NSPanel {
    override var canBecomeKey: Bool {
        true
    }
}

/// Piezas visuales compartidas por el panel de cuota y el de sistema: medidas, vidrio y fábrica de vistas.
enum PanelChrome {
    /// Radio de las esquinas del vidrio, alineado con los popovers del sistema.
    static let cornerRadius: CGFloat = 18
    /// Separación entre el borde inferior de la barra de menús y el techo del panel.
    static let menuBarGap: CGFloat = 5
    /// Ancho total del panel; los contenidos ocupan este ancho menos los márgenes laterales.
    static let panelWidth: CGFloat = 320
    /// Ancho útil de cada fila una vez descontados los márgenes laterales.
    static let rowWidth = panelWidth - 36
    /// Márgenes del contenido dentro del vidrio.
    static let contentInsets = NSEdgeInsets(top: 16, left: 18, bottom: 16, right: 18)

    /// Configura las propiedades compartidas por la raíz de vidrio y la opaca de render.
    ///
    /// En macOS 26 el vidrio del sistema es `NSGlassEffectView`: es el material que usan Control
    /// Center y Clima. `NSVisualEffectView` sigue existiendo, pero en Tahoe dibuja un fondo casi
    /// opaco. La rama antigua queda solo como respaldo para versiones anteriores.
    static func makeRoot(glass: Bool, appearance: NSAppearance?) -> NSView {
        let root: NSView
        if glass, #available(macOS 26.0, *) {
            let effect = NSGlassEffectView()
            effect.style = .regular
            effect.cornerRadius = cornerRadius
            root = effect
        } else if glass {
            let effect = NSVisualEffectView()
            effect.material = .menu
            effect.blendingMode = .behindWindow
            effect.state = .active
            effect.wantsLayer = true
            effect.layer?.cornerRadius = cornerRadius
            effect.layer?.cornerCurve = .continuous
            effect.layer?.masksToBounds = true
            root = effect
        } else {
            root = NSView()
            root.wantsLayer = true
            root.layer?.cornerRadius = cornerRadius
            root.layer?.cornerCurve = .continuous
            root.layer?.masksToBounds = true
            if let appearance = appearance {
                root.appearance = appearance
                appearance.performAsCurrentDrawingAppearance {
                    root.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
                }
            }
        }
        root.translatesAutoresizingMaskIntoConstraints = false
        root.widthAnchor.constraint(equalToConstant: panelWidth).isActive = true
        return root
    }

    /// Pila vertical de contenido con los márgenes estándar, anclada a los cuatro bordes del vidrio.
    static func installContent(_ content: NSStackView, in glass: NSView) {
        content.orientation = .vertical
        content.spacing = 12
        content.alignment = .leading
        content.edgeInsets = contentInsets
        content.translatesAutoresizingMaskIntoConstraints = false
        // `NSGlassEffectView` solo garantiza que su `contentView` quede dentro del vidrio: una
        // subvista suelta no tiene z-order definido y puede terminar debajo del material.
        if #available(macOS 26.0, *), let effect = glass as? NSGlassEffectView {
            effect.contentView = content
        } else {
            glass.addSubview(content)
        }
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
            content.topAnchor.constraint(equalTo: glass.topAnchor),
            content.bottomAnchor.constraint(equalTo: glass.bottomAnchor)
        ])
    }

    /// Captura una raíz opaca (sin vidrio) como PNG, para revisar claro y oscuro sin abrir ventanas.
    static func snapshotPNG(root: NSView, appearance: NSAppearance, to output: URL) throws -> NSSize {
        let window = NSWindow(
            contentRect: .zero,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.contentView = root
        root.appearance = appearance
        root.layoutSubtreeIfNeeded()
        let size = root.fittingSize
        window.setContentSize(size)
        root.layoutSubtreeIfNeeded()
        let bounds = root.bounds
        guard let rep = root.bitmapImageRepForCachingDisplay(in: bounds) else {
            throw QuotaError("No se pudo crear el bitmap del panel")
        }
        root.cacheDisplay(in: bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw QuotaError("No se pudo codificar el PNG")
        }
        try png.write(to: output)
        return size
    }

    /// `base.png` + sufijo → `base-<suffix>.png`.
    static func renderURL(from url: URL, suffix: String) -> URL {
        let ext = url.pathExtension.isEmpty ? "png" : url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        return url.deletingLastPathComponent()
            .appendingPathComponent("\(stem)-\(suffix)")
            .appendingPathExtension(ext)
    }

    // MARK: Fábrica de vistas

    static func separator() -> NSView {
        let line = NSBox()
        line.boxType = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        line.widthAnchor.constraint(equalToConstant: rowWidth).isActive = true
        return line
    }

    static func vertical(spacing: CGFloat) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = spacing
        stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.widthAnchor.constraint(equalToConstant: rowWidth).isActive = true
        return stack
    }

    static func horizontal() -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.widthAnchor.constraint(equalToConstant: rowWidth).isActive = true
        return stack
    }

    static func expander() -> NSView {
        let view = NSView()
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    static func label(
        _ text: String,
        size: CGFloat,
        weight: NSFont.Weight = .regular,
        color: NSColor = .labelColor,
        mono: Bool = false
    ) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = mono
            ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
            : NSFont.systemFont(ofSize: size, weight: weight)
        field.textColor = color
        return field
    }
}

/// Ventana flotante anclada bajo un ítem de la barra: posición, cierre por clic fuera y alternancia.
///
/// Es el mecanismo que antes vivía dentro de `PanelUI`; el panel de sistema lo reutiliza tal cual.
final class PanelPresenter {
    let glass: NSView
    private let panel = QuotaPanel(
        contentRect: .zero,
        styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered,
        defer: false
    )
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var resignObserver: NSObjectProtocol?
    private weak var highlightedItem: NSStatusItem?
    /// Se avisa después de cerrar, para que el dueño baje su ritmo de refresco.
    var onClose: (() -> Void)?

    init(glass: NSView) {
        self.glass = glass
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.isMovableByWindowBackground = false
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .fullScreenAuxiliary]
        panel.animationBehavior = .utilityWindow
        panel.contentView = glass
    }

    /// Reajusta el tamaño de la ventana al contenido actual.
    func layout() {
        glass.layoutSubtreeIfNeeded()
        let size = glass.fittingSize
        guard panel.contentView === glass else { return }
        // El techo queda fijo: `setContentSize` ancla la esquina inferior y el panel saltaría
        // sobre la barra de menús al cambiar de alto.
        let top = panel.frame.maxY
        panel.setContentSize(size)
        var origin = panel.frame.origin
        origin.y = top - panel.frame.height
        panel.setFrameOrigin(origin)
    }

    /// Abre el panel centrado y separado del botón de la barra de estado.
    func show(relativeTo button: NSView, item: NSStatusItem) {
        close()
        layout()
        guard let window = button.window else { return }

        let buttonRect = button.convert(button.bounds, to: nil)
        let screenRect = window.convertToScreen(buttonRect)
        guard let screen = window.screen ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        let size = panel.frame.size
        // El techo cuelga del borde inferior de la barra de menús, no del botón: el botón está
        // centrado dentro de la barra y colgar de él deja el panel más arriba que los del sistema.
        let anchor = min(screenRect.minY, screen.visibleFrame.maxY) - PanelChrome.menuBarGap
        let x = min(max(screenRect.midX - size.width / 2, visible.minX), visible.maxX - size.width)
        // El techo se limita contra `visibleFrame` sin margen: el inset de 8 es para los bordes
        // laterales e inferior, y aplicarlo arriba empujaría el panel más abajo que el gap pedido.
        let ceiling = screen.visibleFrame.maxY - size.height
        let y = min(max(anchor - size.height, visible.minY), ceiling)

        panel.setFrameOrigin(NSPoint(x: x, y: y))
        highlightedItem = item
        item.button?.highlight(true)
        installCloseMonitors()
        panel.makeKeyAndOrderFront(nil)
    }

    private func installCloseMonitors() {
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
            [weak self] _ in self?.close()
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) {
            [weak self] event in
            guard let self = self else { return event }
            if event.type == .keyDown, event.keyCode == 53 {
                self.close()
                return nil
            }
            // Un clic sobre el ítem de la barra NO cierra aquí: lo resuelve la acción del botón,
            // que alterna. Si cerráramos en el mouseDown, el mouseUp lo volvería a abrir.
            if let barWindow = self.highlightedItem?.button?.window, event.window === barWindow {
                return event
            }
            if event.window !== self.panel { self.close() }
            return event
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in self?.close() }
    }

    /// Indica si el panel está en pantalla, para que el ítem de la barra pueda alternarlo.
    var isOpen: Bool { panel.isVisible }

    /// Instante del último cierre. Un clic en la barra puede quitarle el foco al panel y cerrarlo
    /// antes de que llegue el `mouseUp`; sin esta marca ese clic lo reabriría en vez de cerrarlo.
    private(set) var lastClosedAt: Date?

    /// Indica si el panel se acaba de cerrar por el clic que está en curso.
    var closedByCurrentClick: Bool {
        guard let lastClosedAt = lastClosedAt else { return false }
        return Date().timeIntervalSince(lastClosedAt) < 0.25
    }

    /// Cierra el panel desde fuera de la clase.
    func dismiss() { close() }

    private func close() {
        let wasOpen = panel.isVisible
        if wasOpen { lastClosedAt = Date() }
        panel.orderOut(nil)
        highlightedItem?.button?.highlight(false)
        highlightedItem = nil
        if let globalMonitor = globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor = localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let resignObserver = resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
        }
        globalMonitor = nil
        localMonitor = nil
        resignObserver = nil
        if wasOpen { onClose?() }
    }

    /// Para el modo demo: ventana del panel.
    var window: NSWindow { panel }
}
