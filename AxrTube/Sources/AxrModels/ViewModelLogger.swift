import Foundation
import os

// MARK: - ViewModelLogger
//
// Foundation-only logger for ViewModels that live in iPocketTubeCore.
// Matches the CrashlyticsLogger interface so moved ViewModels need only
// a type-name substitution.  In production the iPocketTube layer wires
// up Crashlytics separately via its own CrashlyticsLogger.

package struct ViewModelLogger: Sendable {
    private let logger: Logger

    package init(subsystem: String = appSubsystem, category: String) {
        logger = Logger(subsystem: subsystem, category: category)
    }

    package func notice(_ message: String) {
        logger.notice("\(message, privacy: .public)")
    }

    package func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
    }

    package func debug(_ message: String) {
        logger.debug("\(message, privacy: .public)")
    }
}
