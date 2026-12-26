import Foundation

/// Catches Ctrl-C and the other stop signals while a headless run is live, so the run can be cancelled and its commands
/// stopped. A shell job runs in its own process group, which the terminal's signal does not reach, so dying on the signal
/// would leave the command running. A second signal ends the process at once.
final class InterruptSignals: @unchecked Sendable {
    private let lock = NSLock()
    private var caught: Int32?
    #if !os(Windows)
    private var sources: [DispatchSourceSignal] = []
    private static let watched = [SIGINT, SIGTERM, SIGHUP]
    #endif

    /// The first signal caught, if any.
    var signalNumber: Int32? { lock.withLock { caught } }

    init() {
        #if !os(Windows)
        for number in Self.watched {
            // An empty handler rather than SIG_IGN, which the commands started later would inherit.
            signal(number) { _ in }
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { [weak self] in
                self?.lock.withLock { self?.caught = self?.caught ?? number }
                for other in Self.watched { signal(other, SIG_DFL) }
            }
            source.resume()
            sources.append(source)
        }
        #endif
    }

    func restore() {
        #if !os(Windows)
        for source in sources { source.cancel() }
        sources = []
        for number in Self.watched { signal(number, SIG_DFL) }
        #endif
    }
}
