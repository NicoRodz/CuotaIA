import AppKit

/// Modos `--stats-*`: nunca tocan la API de cuota.
enum SystemStatsCLI {
    static func run(_ args: [String]) -> Int32 {
        switch args.first {
        case "--stats-once":
            return once(json: args.contains("--json"))
        case "--stats-render":
            guard args.count >= 2 else {
                fputs("uso: --stats-render <png> [--simulate [--temp <°C>]] [--cpu]\n", stderr)
                return 2
            }
            let temp = args.firstIndex(of: "--temp").flatMap { index in
                args.indices.contains(index + 1) ? Double(args[index + 1]) : nil
            }
            return render(args[1], simulate: args.contains("--simulate"), sort: args.contains("--cpu") ? .cpu : .memory, temperature: temp)
        case "--stats-bar-render":
            guard args.count >= 2 else {
                fputs("uso: --stats-bar-render <png>\n", stderr)
                return 2
            }
            return renderBar(args[1])
        case "--stats-sensors":
            return sensors()
        case "--stats-demo":
            demo(shot: args.count > 1 ? args[1] : nil)
            return 0
        case "--stats-selftest":
            return SystemStatsSelfTest.run()
        default:
            fputs("modo desconocido: \(args.first ?? "")\n", stderr)
            return 2
        }
    }

    /// Dos lecturas separadas por un segundo, para tener delta de CPU.
    private static func realSnapshot() -> SystemSnapshot {
        let sampler = SystemSampler()
        _ = sampler.sample(includeProcesses: true)
        Thread.sleep(forTimeInterval: 1)
        return sampler.sample(includeProcesses: true)
    }

    /// Spike de temperatura: lista cada sensor HID (page 0xff00 usage 5) y qué se elige como SoC.
    private static func sensors() -> Int32 {
        let readings = SystemSampler().rawSensors()
        print("sensores HID: \(readings.count)")
        for reading in readings.sorted(by: { $0.name < $1.name }) {
            let counted = TemperatureReading.soc(from: [reading]) != nil
            print(String(format: "  %-24@ %9.2f °C%@", reading.name as NSString, reading.celsius,
                         (counted ? "  [die]" : (TemperatureReading.plausible(reading.celsius) ? "" : "  [descartado]")) as NSString))
        }
        if let soc = TemperatureReading.soc(from: readings) {
            print("SoC = \(String(format: "%.2f", soc.celsius)) °C (máx de \(soc.sensorCount) sensores die; el más caliente: \(soc.hottestSensor ?? "?"))")
        } else {
            print("SoC: sin sensores de die")
        }
        if let battery = TemperatureSensors.readBattery() {
            print("batería (AppleSmartBattery) = \(String(format: "%.2f", battery.celsius)) °C")
        }
        return readings.isEmpty ? 1 : 0
    }

    private static func once(json: Bool) -> Int32 {
        let snapshot = realSnapshot()
        let memory = snapshot.memory
        print(SystemStatsSpec.barText(snapshot))
        if json {
            let object: [String: Any] = [
                "bar": SystemStatsSpec.barText(snapshot),
                "level": "\(SystemStatsSpec.worstLevel(snapshot))",
                "memory": [
                    "total": memory.total, "used": memory.used, "app": memory.app, "wired": memory.wired,
                    "compressed": memory.compressed, "free": memory.free, "usedPercent": memory.usedPercent
                ],
                "pressureLevel": snapshot.pressureLevel,
                "swap": ["total": snapshot.swap.total, "used": snapshot.swap.used, "percent": snapshot.swap.percent],
                "cpuPercent": snapshot.cpuPercent as Any,
                "cores": snapshot.cores.enumerated().map {
                    ["id": $0.offset, "kind": snapshot.coreKinds[$0.offset].rawValue, "busy": $0.element] as [String: Any]
                },
                "gpu": snapshot.gpu.map {
                    ["device": $0.devicePercent, "renderer": $0.rendererPercent as Any, "memory": $0.memoryInUse as Any]
                } as Any,
                "temperature": snapshot.temperature.map {
                    ["celsius": $0.celsius, "source": $0.source.rawValue, "sensors": $0.sensorCount,
                     "hottest": $0.hottestSensor as Any] as [String: Any]
                } as Any,
                "topMemory": SystemStatsSpec.topProcesses(snapshot.processes, sort: .memory).map {
                    ["name": $0.name, "value": $0.value] as [String: Any]
                },
                "topCPU": SystemStatsSpec.topProcesses(snapshot.processes, sort: .cpu).map {
                    ["name": $0.name, "value": $0.value] as [String: Any]
                }
            ]
            if let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) {
                print(String(decoding: data, as: UTF8.self))
            }
            return 0
        }
        let gb = { (bytes: UInt64) in SystemStatsSpec.gigabytes(bytes) }
        print("memoria: usada \(gb(memory.used)) de \(gb(memory.total)) GB (\(String(format: "%.1f", memory.usedPercent))%) " +
            "app=\(gb(memory.app)) wired=\(gb(memory.wired)) comprimida=\(gb(memory.compressed)) libre=\(gb(memory.free))")
        print("presión: nivel \(snapshot.pressureLevel)")
        print("swap: \(snapshot.swap.used / 1_048_576) MB de \(snapshot.swap.total / 1_048_576) MB (\(String(format: "%.1f", snapshot.swap.percent))%)")
        print("cpu: \(snapshot.cpuPercent.map { String(format: "%.1f%%", $0) } ?? "-")")
        for (index, busy) in snapshot.cores.enumerated() {
            print("  núcleo \(index) \(snapshot.coreKinds[index].rawValue) \(String(format: "%.1f%%", busy * 100))")
        }
        if let gpu = snapshot.gpu {
            print("gpu: dispositivo \(String(format: "%.0f", gpu.devicePercent))% memoria \(gpu.memoryInUse.map(gb) ?? "-") GB")
        } else {
            print("gpu: sin datos")
        }
        if let temperature = snapshot.temperature {
            let label = temperature.source == .soc
                ? "SoC (máx de \(temperature.sensorCount) sensores, \(temperature.hottestSensor ?? "?"))" : "Batería"
            print("temperatura: \(String(format: "%.1f", temperature.celsius)) °C \(label) nivel \(SystemStatsSpec.temperatureLevel(snapshot))")
        } else {
            print("temperatura: sin datos")
        }
        print("procesos legibles: \(snapshot.processes.count)")
        for (title, sort) in [("RAM", SystemStatsSpec.ProcessSort.memory), ("CPU", .cpu)] {
            print("top 5 \(title):")
            for row in SystemStatsSpec.topProcesses(snapshot.processes, sort: sort) {
                print("  \(row.value.padding(toLength: 10, withPad: " ", startingAt: 0)) \(row.name)")
            }
        }
        return 0
    }

    /// Fixture determinista: Mac de 24 GB con swap crítico y carga mixta.
    static func fixture() -> (SystemSnapshot, SystemHistory) {
        let gib: UInt64 = 1_073_741_824
        let snapshot = SystemSnapshot(
            memory: MemoryComposition(
                total: 24 * gib,
                app: UInt64(11.2 * Double(gib)),
                wired: UInt64(4.1 * Double(gib)),
                compressed: UInt64(5.9 * Double(gib))
            ),
            pressureLevel: 2,
            swap: SwapUsage(total: 10 * gib, used: UInt64(9.1 * Double(gib))),
            cpuPercent: 38,
            cores: [0.22, 0.15, 0.31, 0.08, 0.12, 0.05, 0.88, 0.64, 0.41, 0.27],
            coreKinds: [.efficiency, .efficiency, .efficiency, .efficiency, .efficiency, .efficiency,
                        .performance, .performance, .performance, .performance],
            gpu: GPUStats(devicePercent: 23, rendererPercent: 21, memoryInUse: UInt64(1.5 * Double(gib))),
            date: Date(timeIntervalSince1970: 0),
            temperature: TemperatureReading(celsius: 92.4, source: .soc, sensorCount: 24, hottestSensor: "PMU tdie1"),
            processes: [
                ProcessUsage(pid: 501, name: "Google Chrome Helper (Renderer) de una pestaña con nombre larguísimo", footprint: UInt64(2.4 * Double(gib)), cpuPercent: 34),
                ProcessUsage(pid: 502, name: "Xcode", footprint: UInt64(1.9 * Double(gib)), cpuPercent: 62),
                ProcessUsage(pid: 503, name: "claude", footprint: UInt64(1.1 * Double(gib)), cpuPercent: 8.4),
                ProcessUsage(pid: 504, name: "WindowServer", footprint: 910 * 1_048_576, cpuPercent: 19),
                ProcessUsage(pid: 505, name: "Slack Helper (Renderer)", footprint: 640 * 1_048_576, cpuPercent: 3.1),
                ProcessUsage(pid: 506, name: "Finder", footprint: 210 * 1_048_576, cpuPercent: 0.4)
            ]
        )
        var history = SystemHistory()
        // 150 muestras a 2 s terminando en la fecha del snapshot.
        for index in 0..<150 {
            var shot = snapshot
            shot.date = snapshot.date.addingTimeInterval(-Double(149 - index) * 2)
            let x = Double(index)
            shot.cpuPercent = 35 + 25 * sin(x / 9) + 12 * sin(x / 3.1)
            shot.gpu?.devicePercent = max(0, 18 + 14 * sin(x / 14) + 6 * cos(x / 4))
            history.record(shot)
        }
        return (snapshot, history)
    }

    private static func render(_ path: String, simulate: Bool, sort: SystemStatsSpec.ProcessSort,
                               temperature: Double? = nil) -> Int32 {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        var snapshot: SystemSnapshot
        var history = SystemHistory()
        if simulate {
            (snapshot, history) = fixture()
            if let celsius = temperature { snapshot.temperature?.celsius = celsius }
        } else {
            let sampler = SystemSampler()
            _ = sampler.sample(includeProcesses: true)
            var last = sampler.sample(includeProcesses: true)
            for _ in 0..<12 {
                Thread.sleep(forTimeInterval: 0.25)
                last = sampler.sample(includeProcesses: true)
                history.record(last)
            }
            snapshot = last
        }
        do {
            let outputs = try SystemPanelUI.render(snapshot: snapshot, history: history, to: URL(fileURLWithPath: path), sort: sort)
            for output in outputs {
                print("\(output.url.path) \(Int(output.size.width))x\(Int(output.size.height)) pt")
            }
            return 0
        } catch {
            fputs("render error: \(error)\n", stderr)
            return 1
        }
    }

    /// Escenarios de la barra de menú: (rótulo, RAM %, swap %, SoC °C).
    static let barScenarios: [(String, Double, Double, Double)] = [
        ("normal", 62, 40, 55),
        ("temp warn", 78, 86, 92),
        ("temp crit", 78, 86, 103),
        ("todo crit", 96, 93, 104)
    ]

    /// Dibuja el texto de la barra sobre fondos de barra clara y oscura (un PNG por apariencia).
    private static func renderBar(_ path: String) -> Int32 {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let gib: UInt64 = 1_073_741_824
        let rowHeight: CGFloat = 28
        let width: CGFloat = 230
        let appearances: [(String, NSAppearance.Name, NSColor)] = [
            ("light", .aqua, NSColor(srgbRed: 0.90, green: 0.90, blue: 0.91, alpha: 1)),
            ("dark", .darkAqua, NSColor(srgbRed: 0.16, green: 0.16, blue: 0.17, alpha: 1))
        ]
        for (suffix, name, background) in appearances {
            let appearance = NSAppearance(named: name)!
            let height = rowHeight * CGFloat(barScenarios.count)
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(width) * 2, pixelsHigh: Int(height) * 2,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ) else { return 1 }
            rep.size = NSSize(width: width, height: height)
            guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return 1 }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            appearance.performAsCurrentDrawingAppearance {
                background.setFill()
                NSRect(x: 0, y: 0, width: width, height: height).fill()
                for (index, scenario) in barScenarios.enumerated() {
                    let total = 24 * gib
                    let snapshot = SystemSnapshot(
                        memory: MemoryComposition(total: total, app: UInt64(scenario.1 / 100 * Double(total)), wired: 0, compressed: 0),
                        pressureLevel: 1,
                        swap: SwapUsage(total: 10 * gib, used: UInt64(scenario.2 / 100 * Double(10 * gib))),
                        cpuPercent: nil, cores: [], coreKinds: [], gpu: nil,
                        date: Date(timeIntervalSince1970: 0),
                        temperature: TemperatureReading(celsius: scenario.3, source: .soc, sensorCount: 24, hottestSensor: nil)
                    )
                    let text = BarPalette.title(snapshot)
                    let y = height - rowHeight * CGFloat(index + 1)
                    text.draw(at: NSPoint(x: 10, y: y + (rowHeight - text.size().height) / 2))
                }
            }
            NSGraphicsContext.restoreGraphicsState()
            guard let png = rep.representation(using: .png, properties: [:]) else { return 1 }
            let url = PanelChrome.renderURL(from: URL(fileURLWithPath: path), suffix: suffix)
            do { try png.write(to: url) } catch { fputs("render error: \(error)\n", stderr); return 1 }
            print("\(url.path) \(Int(width))x\(Int(height)) pt")
        }
        for scenario in barScenarios {
            print("  \(scenario.0): ramPct=\(scenario.1) swapPct=\(scenario.2) soc=\(scenario.3)")
        }
        return 0
    }

    /// Abre el panel real sin clic; con ruta, captura la pantalla y sale a los 4 s.
    private static func demo(shot: String?) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let controller = SystemStatsController()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            controller.openPanel()
            if let window = controller.panelWindow {
                print("ventana=\(type(of: window)) frame=\(window.frame)")
            }
            fflush(stdout)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
            if let shot = shot {
                let task = Process()
                task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                task.arguments = ["-x", shot]
                try? task.run()
                task.waitUntilExit()
                print("captura=\(shot) estado=\(task.terminationStatus)")
            }
            exit(0)
        }
        app.run()
    }
}
