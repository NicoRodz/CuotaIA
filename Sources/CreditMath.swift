import Foundation

/// Aritmética del ciclo mensual de créditos (Kiro): fracción transcurrida, proyección al cierre y
/// formato de cifras.
///
/// Sin AppKit y sin leer el reloj, igual que `UsageMath`: cada función recibe `now`.
enum CreditMath {
    /// Una proyección con menos de esta fracción del ciclo transcurrida extrapola ruido.
    static let minimumFraction = 0.10

    /// Fracción del ciclo ya transcurrida. El ciclo de Kiro cierra el día 1 a las 00:00 UTC y dura
    /// un mes calendario, así que el inicio es el reset menos un mes. Nil sin reset, o con un
    /// instante fuera del ciclo (el dato describe uno que ya cerró).
    static func cycleFraction(resetsAt: Date?, now: Date) -> Double? {
        guard let resetsAt = resetsAt else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        guard let start = calendar.date(byAdding: .month, value: -1, to: resetsAt) else { return nil }
        let length = resetsAt.timeIntervalSince(start)
        guard length > 0 else { return nil }
        let fraction = now.timeIntervalSince(start) / length
        guard fraction >= 0, fraction <= 1 else { return nil }
        return fraction
    }

    /// El dato describe un ciclo que ya cerró: su reset quedó atrás y falta la lectura del ciclo
    /// nuevo. Mostrar su gasto sería mostrar el del mes anterior.
    static func isClosed(_ credits: CreditUsage, now: Date) -> Bool {
        credits.resetsAt.map { $0 <= now } ?? false
    }

    /// Créditos con los que cierra el ciclo si el ritmo medio se mantiene. Nil con un dato viejo,
    /// con menos del 10 % del ciclo transcurrido o sin consumo.
    static func projectedCredits(_ credits: CreditUsage, fetchedAt: Date?, now: Date) -> Double? {
        if let fetchedAt = fetchedAt, now.timeIntervalSince(fetchedAt) > UsageMath.staleAfter { return nil }
        guard credits.used > 0,
              let fraction = cycleFraction(resetsAt: credits.resetsAt, now: now),
              fraction >= minimumFraction
        else { return nil }
        return credits.used / fraction
    }

    /// Número con separadores chilenos (`10.000`, `6,1`).
    static func number(_ value: Double, decimals: Int) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "es_CL")
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = decimals
        formatter.maximumFractionDigits = decimals
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }

    /// Porcentaje legible: con 10.000 créditos de tope, un uso normal es una fracción de punto, y
    /// "0 %" no dejaría ver si algo se mueve. Bajo 1 % lleva dos decimales; bajo 10 %, uno.
    static func percentText(_ percent: Double) -> String {
        let decimals = percent < 1 ? 2 : (percent < 10 ? 1 : 0)
        return number(percent, decimals: decimals) + "%"
    }

    /// Créditos con una cifra decimal bajo 10 y enteros desde ahí (`0,5`, `6,1`, `42`).
    static func credits(_ value: Double) -> String {
        value == 0 ? "0" : number(value, decimals: value >= 10 ? 0 : 1)
    }

    /// "2,4 cr/h": ritmo de consumo en créditos por hora.
    static func rateText(_ rate: Double) -> String {
        credits(rate) + " cr/h"
    }
}
