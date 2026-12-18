// Stand-ins for the two pieces of Apple's `os` module that GlideCore uses, so the same sources build on Linux.
// On Apple platforms this file compiles to nothing.

#if !canImport(os)
import Foundation

/// Mirrors `OSLogPrivacy`. Linux has no unified log, so messages go to standard error and values marked
/// private (the default, as on macOS) are replaced by `<private>`.
public enum LogPrivacy: Sendable {
    case `public`, `private`, auto
}

/// A log line built with string interpolation, accepting the same `privacy:` argument as `OSLogMessage`.
public struct LogMessage: ExpressibleByStringInterpolation, Sendable {
    public struct StringInterpolation: StringInterpolationProtocol, Sendable {
        var text = ""

        public init(literalCapacity: Int, interpolationCount: Int) {
            text.reserveCapacity(literalCapacity)
        }

        public mutating func appendLiteral(_ literal: String) {
            text += literal
        }

        public mutating func appendInterpolation<T>(_ value: @autoclosure () -> T, privacy: LogPrivacy = .auto) {
            switch privacy {
            case .public: text += String(describing: value())
            case .private: text += "<private>"
            // `auto` shows numbers and hides everything else, as the unified log does.
            case .auto: text += Self.isScalar(T.self) ? String(describing: value()) : "<private>"
            }
        }

        private static func isScalar(_ type: Any.Type) -> Bool {
            type is any BinaryInteger.Type || type is any BinaryFloatingPoint.Type || type == Bool.self
        }
    }

    let text: String

    public init(stringLiteral value: String) {
        text = value
    }

    public init(stringInterpolation: StringInterpolation) {
        text = stringInterpolation.text
    }
}

/// The subset of `os.Logger` that GlideCore calls. Writes one line per message to standard error.
public struct Logger: Sendable {
    private let category: String

    public init(subsystem: String, category: String) {
        self.category = category
    }

    public func debug(_ message: @autoclosure () -> LogMessage) {
        // Debug lines are dropped unless asked for, as they are when the unified log isn't being streamed.
        guard ProcessInfo.processInfo.environment["GLIDE_DEBUG_LOG"] != nil else { return }
        write("debug", message())
    }

    public func info(_ message: @autoclosure () -> LogMessage) {
        write("info", message())
    }

    public func error(_ message: @autoclosure () -> LogMessage) {
        write("error", message())
    }

    private func write(_ level: String, _ message: LogMessage) {
        FileHandle.standardError.write(Data("[glide:\(category)] \(level): \(message.text)\n".utf8))
    }
}

/// The subset of `OSAllocatedUnfairLock` that GlideCore calls: a value guarded by a lock.
public final class OSAllocatedUnfairLock<State>: @unchecked Sendable {
    private let lock = NSLock()
    private var state: State

    public init(initialState: State) {
        state = initialState
    }

    public func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&state)
    }
}
#endif
