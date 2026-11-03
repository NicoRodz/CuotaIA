import Foundation
import IOKit

/// Tipo de núcleo según el cluster del SoC.
enum CoreKind: String, Codable {
    case performance
    case efficiency
}

/// Composición de la memoria física, como la cuenta Monitor de Actividad.
///
/// "Usada" = app (internal − purgeable) + wired + comprimida. "Libre" es el resto hasta el total
/// y por lo tanto incluye la caché de archivos, que el sistema suelta bajo demanda.
struct MemoryComposition: Equatable, Codable {
    var total: UInt64
    var app: UInt64
    var wired: UInt64
    var compressed: UInt64

    var used: UInt64 { min(total, app + wired + compressed) }
    var free: UInt64 { total - used }
    var usedPercent: Double { total == 0 ? 0 : Double(used) / Double(total) * 100 }

    /// Convierte los contadores de páginas de `host_statistics64` en bytes.
    init(pageSize: UInt64, total: UInt64, internalPages: UInt64, purgeablePages: UInt64,
         wiredPages: UInt64, compressorPages: UInt64) {
        self.total = total
        app = (internalPages > purgeablePages ? internalPages - purgeablePages : 0) * pageSize
        wired = wiredPages * pageSize
        compressed = compressorPages * pageSize
    }

    init(total: UInt64, app: UInt64, wired: UInt64, compressed: UInt64) {
        self.total = total
        self.app = app
        self.wired = wired
        self.compressed = compressed
    }
}

/// Uso del swap (`xsw_usage`).
struct SwapUsage: Equatable, Codable {
    var total: UInt64
    var used: UInt64
    var percent: Double { total == 0 ? 0 : Double(used) / Double(total) * 100 }
}

/// Contadores acumulados de un núcleo (`host_processor_info`).
struct CoreTicks: Equatable {
    var user: UInt32
    var system: UInt32
    var idle: UInt32
    var nice: UInt32

    /// Fracción ocupada (0…1) entre dos muestras. Los contadores son de 32 bits y se envuelven:
    /// la resta usa aritmética modular. Sin avance (delta 0) devuelve 0, no NaN.
    static func busy(from previous: CoreTicks, to current: CoreTicks) -> Double {
        let user = Double(current.user &- previous.user)
        let system = Double(current.system &- previous.system)
        let nice = Double(current.nice &- previous.nice)
        let idle = Double(current.idle &- previous.idle)
        let total = user + system + nice + idle
        guard total > 0 else { return 0 }
        return min(1, max(0, (user + system + nice) / total))
    }
}

/// GPU: utilización y memoria, de `PerformanceStatistics` de `IOAccelerator`.
struct GPUStats: Equatable, Codable {
    var devicePercent: Double
    var rendererPercent: Double?
    var memoryInUse: UInt64?

    /// Lee el diccionario crudo; sin "Device Utilization %" no hay lectura.
    static func parse(_ stats: [String: Any]) -> GPUStats? {
        guard let device = (stats["Device Utilization %"] as? NSNumber)?.doubleValue else { return nil }
        return GPUStats(
            devicePercent: min(100, max(0, device)),
            rendererPercent: (stats["Renderer Utilization %"] as? NSNumber)?.doubleValue,
            memoryInUse: (stats["In use system memory"] as? NSNumber)?.uint64Value
        )
    }
}

/// Una lectura completa del sistema.
struct SystemSnapshot: Equatable {
    var memory: MemoryComposition
    /// 1 normal, 2 advertencia, 4 crítica (`kern.memorystatus_vm_pressure_level`).
    var pressureLevel: Int
    var swap: SwapUsage
    /// Uso total de CPU en 0…100; nil en la primera muestra (sin delta).
    var cpuPercent: Double?
    /// Uso por núcleo en 0…1, indexado por id lógico; vacío en la primera muestra.
    var cores: [Double]
    var coreKinds: [CoreKind]
    var gpu: GPUStats?
    var date: Date
    /// SoC (o batería de respaldo); nil si ninguna fuente respondió.
    var temperature: TemperatureReading? = nil
    /// Todos los procesos legibles; vacío si no se pidieron (panel cerrado).
    var processes: [ProcessUsage] = []
}

/// Lee el sistema sin privilegios. Guarda los ticks previos para calcular el uso de CPU.
final class SystemSampler {
    private var previousTicks: [CoreTicks]?
    private let kinds: [CoreKind]
    private let sensors = TemperatureSensors()
    private let processSampler = ProcessSampler()

    init() {
        // Los tipos se indexan con los mismos núcleos que devuelve `readTicks`, no con `hw.ncpu`.
        kinds = SystemSampler.coreKinds(count: SystemSampler.readTicks().count)
    }

    /// Recrea el cliente IOHID (al despertar de reposo).
    func reconnectSensors() { sensors.reconnect() }

    /// Olvida la base de CPU por proceso (al cerrar el panel).
    func resetProcessBaseline() { processSampler.reset() }

    /// Lecturas crudas de los sensores, para el modo `--stats-sensors`.
    func rawSensors() -> [(name: String, celsius: Double)] { sensors.readings() }

    func sample(now: Date = Date(), includeProcesses: Bool = false) -> SystemSnapshot {
        let ticks = SystemSampler.readTicks()
        var cores: [Double] = []
        if let previous = previousTicks, previous.count == ticks.count {
            cores = zip(previous, ticks).map { CoreTicks.busy(from: $0, to: $1) }
        }
        previousTicks = ticks
        let cpu = cores.isEmpty ? nil : cores.reduce(0, +) / Double(cores.count) * 100
        return SystemSnapshot(
            memory: SystemSampler.readMemory(),
            pressureLevel: SystemSampler.readPressure(),
            swap: SystemSampler.readSwap(),
            cpuPercent: cpu,
            cores: cores,
            coreKinds: kinds,
            gpu: SystemSampler.readGPU(),
            date: now,
            temperature: sensors.read(),
            processes: includeProcesses ? processSampler.sample(now: now) : []
        )
    }

    // MARK: Memoria

    static func readMemory() -> MemoryComposition {
        var info = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        let total = sysctlValue("hw.memsize", as: UInt64.self) ?? 0
        guard result == KERN_SUCCESS else {
            return MemoryComposition(total: total, app: 0, wired: 0, compressed: 0)
        }
        return MemoryComposition(
            pageSize: UInt64(getpagesize()),
            total: total,
            internalPages: UInt64(info.internal_page_count),
            purgeablePages: UInt64(info.purgeable_count),
            wiredPages: UInt64(info.wire_count),
            compressorPages: UInt64(info.compressor_page_count)
        )
    }

    static func readPressure() -> Int {
        Int(sysctlValue("kern.memorystatus_vm_pressure_level", as: Int32.self) ?? 1)
    }

    static func readSwap() -> SwapUsage {
        guard let usage = sysctlValue("vm.swapusage", as: xsw_usage.self) else {
            return SwapUsage(total: 0, used: 0)
        }
        return SwapUsage(total: usage.xsu_total, used: usage.xsu_used)
    }

    // MARK: CPU

    static func readTicks() -> [CoreTicks] {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount)
            == KERN_SUCCESS, let info = info else { return [] }
        defer {
            vm_deallocate(
                mach_task_self_,
                vm_address_t(UInt(bitPattern: info)),
                vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.stride)
            )
        }
        let stride = Int(CPU_STATE_MAX)
        return (0..<Int(count)).map { core in
            func tick(_ state: Int32) -> UInt32 { UInt32(bitPattern: info[core * stride + Int(state)]) }
            return CoreTicks(
                user: tick(CPU_STATE_USER),
                system: tick(CPU_STATE_SYSTEM),
                idle: tick(CPU_STATE_IDLE),
                nice: tick(CPU_STATE_NICE)
            )
        }
    }

    /// Clasifica cada núcleo lógico. `hw.perflevel0` es el nivel más rápido, pero el orden de los ids
    /// lógicos NO sigue a los niveles: en el M5 de 10 núcleos los ids 0–5 son E y 6–9 son P. Por eso
    /// se lee `cluster-type` de los nodos `cpu*` de IODeviceTree; los niveles solo son el respaldo.
    static func coreKinds(count: Int) -> [CoreKind] {
        if let tree = deviceTreeKinds(), tree.count == count { return tree }
        let efficiency = Int(sysctlValue("hw.perflevel1.logicalcpu", as: Int32.self) ?? 0)
        // Respaldo: en los Apple Silicon observados los núcleos E ocupan los ids bajos.
        return (0..<count).map { $0 < efficiency ? .efficiency : .performance }
    }

    /// Traduce `cluster-type` ("E"/"P") por `logical-cpu-id`; nil si falta algún dato.
    static func kinds(fromClusters clusters: [Int: String]) -> [CoreKind]? {
        guard !clusters.isEmpty, clusters.keys.sorted() == Array(0..<clusters.count) else { return nil }
        var result: [CoreKind] = []
        for id in 0..<clusters.count {
            switch clusters[id] {
            case "E": result.append(.efficiency)
            case "P": result.append(.performance)
            default: return nil
            }
        }
        return result
    }

    private static func deviceTreeKinds() -> [CoreKind]? {
        let cpus = IORegistryEntryFromPath(mach_port_t(MACH_PORT_NULL), "IODeviceTree:/cpus")
        guard cpus != 0 else { return nil }
        defer { IOObjectRelease(cpus) }
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(cpus, "IODeviceTree", &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var clusters: [Int: String] = [:]
        while case let child = IOIteratorNext(iterator), child != 0 {
            defer { IOObjectRelease(child) }
            guard let id = registryInt(child, "logical-cpu-id"),
                  let type = registryString(child, "cluster-type") else { continue }
            clusters[id] = type
        }
        return kinds(fromClusters: clusters)
    }

    private static func registryData(_ entry: io_registry_entry_t, _ key: String) -> Data? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Data
    }

    private static func registryInt(_ entry: io_registry_entry_t, _ key: String) -> Int? {
        guard let data = registryData(entry, key), data.count >= 4 else { return nil }
        return Int(data.prefix(4).enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) })
    }

    private static func registryString(_ entry: io_registry_entry_t, _ key: String) -> String? {
        guard let data = registryData(entry, key) else { return nil }
        return String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
    }

    // MARK: GPU

    static func readGPU() -> GPUStats? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            mach_port_t(MACH_PORT_NULL), IOServiceMatching("IOAccelerator"), &iterator
        ) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var best: GPUStats?
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let raw = IORegistryEntryCreateCFProperty(
                service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? [String: Any],
                let stats = GPUStats.parse(raw) else { continue }
            if best == nil || stats.devicePercent > best!.devicePercent { best = stats }
        }
        return best
    }

    // MARK: sysctl

    static func sysctlValue<T>(_ name: String, as type: T.Type) -> T? {
        var size = MemoryLayout<T>.size
        let buffer = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { buffer.deallocate() }
        guard sysctlbyname(name, buffer, &size, nil, 0) == 0, size == MemoryLayout<T>.size else { return nil }
        return buffer.pointee
    }
}
