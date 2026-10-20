import Foundation

/// Qué se oculta de un comando antes de guardarlo, escribirlo en un log o copiarlo.
enum PortRedaction {
    static let marker = "***"

    static func redact(_ command: String) -> String {
        command
    }

    static func hasMarker(_ command: String) -> Bool {
        command.contains(marker)
    }
}
