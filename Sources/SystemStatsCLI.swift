import AppKit

/// Modos `--stats-*`: nunca tocan la API de cuota.
enum SystemStatsCLI {
    static func run(_ args: [String]) -> Int32 {
        switch args.first {
        case "--stats-once":
            return once(json: args.contains("--json"))
        case "--stats-render":
            guard args.count >= 2 else {
                fputs("uso: --stats-render <png> [--simulate]\n", stderr)
                return 2
            }
            return render(args[1], simulate: args.contains("--simulate"))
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
        _ = sampler.sample()
        Thread.sleep(forTimeInterval: 1)
        return sampler.sample()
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
                } as Any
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
            date: Date(timeIntervalSince1970: 0)
        )
        var history = SystemHistory()
        for index in 0..<SystemHistory.capacity {
            var shot = snapshot
            let x = Double(index)
            shot.cpuPercent = 35 + 25 * sin(x / 9) + 12 * sin(x / 3.1)
            shot.gpu?.devicePercent = max(0, 18 + 14 * sin(x / 14) + 6 * cos(x / 4))
            history.record(shot)
        }
        return (snapshot, history)
    }

    private static func render(_ path: String, simulate: Bool) -> Int32 {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let snapshot: SystemSnapshot
        var history = SystemHistory()
        if simulate {
            (snapshot, history) = fixture()
        } else {
            let sampler = SystemSampler()
            _ = sampler.sample()
            var last = sampler.sample()
            for _ in 0..<12 {
                Thread.sleep(forTimeInterval: 0.25)
                last = sampler.sample()
                history.record(last)
            }
            snapshot = last
        }
        do {
            let outputs = try SystemPanelUI.render(snapshot: snapshot, history: history, to: URL(fileURLWithPath: path))
            for output in outputs {
                print("\(output.url.path) \(Int(output.size.width))x\(Int(output.size.height)) pt")
            }
            return 0
        } catch {
            fputs("render error: \(error)\n", stderr)
            return 1
        }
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
