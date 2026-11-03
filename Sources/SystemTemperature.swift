import Foundation
import IOKit

/// Temperatura legible: del SoC (sensores `tdie`) o, sin ellos, de la batería.
struct TemperatureReading: Equatable, Codable {
    enum Source: String, Codable { case soc, battery }

    var celsius: Double
    var source: Source
    /// Cuántos sensores de die aportaron al máximo (solo SoC).
    var sensorCount: Int
    var hottestSensor: String?

    /// Rango físico aceptado: el M5 devuelve basura como -9201 °C en algunos `tdev`.
    static func plausible(_ celsius: Double) -> Bool { celsius > 0 && celsius < 150 }

    /// SoC = máximo de los sensores de die (`PMU tdie*`, `PMU2 tdie*`). Se ignoran `tcal`, `tdev`,
    /// NAND y batería: no son el silicio. Sin ningún die válido devuelve nil.
    static func soc(from sensors: [(name: String, celsius: Double)]) -> TemperatureReading? {
        let dies = sensors.filter { $0.name.lowercased().contains("tdie") && plausible($0.celsius) }
        guard let hottest = dies.max(by: { $0.celsius < $1.celsius }) else { return nil }
        return TemperatureReading(
            celsius: hottest.celsius, source: .soc, sensorCount: dies.count, hottestSensor: hottest.name
        )
    }

    /// `AppleSmartBattery` informa `Temperature` en centésimas de °C.
    static func battery(centiDegrees: Int) -> TemperatureReading? {
        let celsius = Double(centiDegrees) / 100
        guard plausible(celsius) else { return nil }
        return TemperatureReading(celsius: celsius, source: .battery, sensorCount: 0, hottestSensor: nil)
    }
}

/// Lee sensores térmicos sin privilegios con `IOHIDEventSystemClient` (API privada, resuelta con
/// `dlsym`): page 0xff00, usage 5, evento tipo 15 (temperatura). Si el símbolo no existe o no hay
/// servicios, `readings()` devuelve vacío y el llamador cae a la batería.
final class TemperatureSensors {
    private typealias CreateFn = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
    private typealias SetMatchingFn = @convention(c) (CFTypeRef, CFDictionary) -> Int32
    private typealias CopyServicesFn = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?
    private typealias CopyPropertyFn = @convention(c) (CFTypeRef, CFString) -> Unmanaged<CFTypeRef>?
    private typealias CopyEventFn = @convention(c) (CFTypeRef, Int64, Int32, Int64) -> Unmanaged<CFTypeRef>?
    private typealias FloatValueFn = @convention(c) (CFTypeRef, Int32) -> Double

    private static let temperatureEvent: Int64 = 15
    private static let temperatureField: Int32 = 15 << 16

    private var client: CFTypeRef?
    private var services: [CFTypeRef] = []
    private var names: [String] = []
    private var copyEvent: CopyEventFn?
    private var floatValue: FloatValueFn?

    init() { connect() }

    /// Tras dormir el Mac el cliente IOHID queda con servicios muertos y `copyEvent` deja de dar
    /// lecturas: se descarta y se crea de nuevo (también se llama al despertar).
    func reconnect() {
        client = nil
        services = []
        names = []
        copyEvent = nil
        floatValue = nil
        connect()
    }

    private func connect() {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW),
              let create = TemperatureSensors.symbol(handle, "IOHIDEventSystemClientCreate", CreateFn.self),
              let setMatching = TemperatureSensors.symbol(handle, "IOHIDEventSystemClientSetMatching", SetMatchingFn.self),
              let copyServices = TemperatureSensors.symbol(handle, "IOHIDEventSystemClientCopyServices", CopyServicesFn.self),
              let copyProperty = TemperatureSensors.symbol(handle, "IOHIDServiceClientCopyProperty", CopyPropertyFn.self),
              let copyEvent = TemperatureSensors.symbol(handle, "IOHIDServiceClientCopyEvent", CopyEventFn.self),
              let floatValue = TemperatureSensors.symbol(handle, "IOHIDEventGetFloatValue", FloatValueFn.self),
              let client = create(kCFAllocatorDefault)?.takeRetainedValue()
        else { return }
        _ = setMatching(client, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)
        guard let list = copyServices(client)?.takeRetainedValue() as? [CFTypeRef] else { return }
        self.client = client
        self.copyEvent = copyEvent
        self.floatValue = floatValue
        services = list
        names = list.map { (copyProperty($0, "Product" as CFString)?.takeRetainedValue() as? String) ?? "?" }
    }

    private static func symbol<T>(_ handle: UnsafeMutableRawPointer, _ name: String, _ type: T.Type) -> T? {
        dlsym(handle, name).map { unsafeBitCast($0, to: type) }
    }

    /// Todos los sensores con lectura, tal como los entrega el sistema (sin filtrar).
    func readings() -> [(name: String, celsius: Double)] {
        guard let copyEvent = copyEvent, let floatValue = floatValue else { return [] }
        var result: [(name: String, celsius: Double)] = []
        for (index, service) in services.enumerated() {
            guard let event = copyEvent(service, TemperatureSensors.temperatureEvent, 0, 0)?.takeRetainedValue()
            else { continue }
            result.append((names[index], floatValue(event, TemperatureSensors.temperatureField)))
        }
        return result
    }

    /// SoC si hay sensores de die; si no, la batería rotulada como tal.
    func read() -> TemperatureReading? {
        TemperatureReading.soc(from: readings()) ?? TemperatureSensors.readBattery()
    }

    static func readBattery() -> TemperatureReading? {
        let service = IOServiceGetMatchingService(mach_port_t(MACH_PORT_NULL), IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let value = IORegistryEntryCreateCFProperty(service, "Temperature" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? NSNumber else { return nil }
        return TemperatureReading.battery(centiDegrees: value.intValue)
    }
}
