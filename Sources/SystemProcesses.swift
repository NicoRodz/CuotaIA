import Foundation
import Darwin

/// Un proceso con su huella de memoria y, si hay dos lecturas, su uso de CPU (100 = un núcleo lleno).
struct ProcessUsage: Equatable {
    var pid: Int32
    var name: String
    /// `ri_phys_footprint`: lo que Monitor de Actividad llama "Memoria".
    var footprint: UInt64
    var cpuPercent: Double?
}

/// Recorre todos los procesos con `proc_pid_rusage`. Los de otros usuarios (root) niegan el acceso
/// sin sudo y simplemente no aparecen. Solo se usa con el panel abierto.
final class ProcessSampler {
    private var previous: [Int32: UInt64] = [:]
    private var previousAt: Date?
    private let timebase: mach_timebase_info_data_t

    init() {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        timebase = info
    }

    /// Olvida la base de CPU: tras un rato sin muestrear, el delta ya no mide el intervalo reciente.
    func reset() {
        previous = [:]
        previousAt = nil
    }

    func sample(now: Date = Date()) -> [ProcessUsage] {
        let wall = previousAt.map { now.timeIntervalSince($0) }
        var current: [Int32: UInt64] = [:]
        var result: [ProcessUsage] = []
        for pid in ProcessSampler.allPids() where pid > 0 {
            guard let usage = ProcessSampler.rusage(pid) else { continue }
            let cpuNs = ProcessSampler.nanoseconds(machTicks: usage.cpuTicks, timebase: timebase)
            current[pid] = cpuNs
            var percent: Double?
            if let before = previous[pid], let wall = wall {
                percent = ProcessSampler.cpuPercent(previousNs: before, currentNs: cpuNs, wallSeconds: wall)
            }
            result.append(ProcessUsage(pid: pid, name: ProcessSampler.name(pid), footprint: usage.footprint, cpuPercent: percent))
        }
        previous = current
        previousAt = now
        return result
    }

    /// Unidades de tiempo mach → nanosegundos.
    static func nanoseconds(machTicks: UInt64, timebase: mach_timebase_info_data_t) -> UInt64 {
        guard timebase.denom != 0 else { return machTicks }
        return UInt64(Double(machTicks) * Double(timebase.numer) / Double(timebase.denom))
    }

    /// % de un núcleo entre dos lecturas. nil si el contador retrocede (pid reciclado) o no hay tiempo.
    static func cpuPercent(previousNs: UInt64, currentNs: UInt64, wallSeconds: Double) -> Double? {
        guard currentNs >= previousNs, wallSeconds > 0 else { return nil }
        return Double(currentNs - previousNs) / (wallSeconds * 1_000_000_000) * 100
    }

    private static func allPids() -> [Int32] {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return [] }
        var pids = [Int32](repeating: 0, count: Int(estimate) * 2)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<Int32>.stride))
        guard count > 0 else { return [] }
        return Array(pids.prefix(Int(count)))
    }

    private static func rusage(_ pid: Int32) -> (footprint: UInt64, cpuTicks: UInt64)? {
        var info = rusage_info_current()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_CURRENT, $0)
            }
        }
        guard status == 0 else { return nil }
        return (info.ri_phys_footprint, info.ri_user_time &+ info.ri_system_time)
    }

    private static func name(_ pid: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return "pid \(pid)" }
        return String(cString: buffer)
    }
}
