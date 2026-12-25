import Foundation

enum LGWakeCopy {
    static let waking = "Waking TV…"
    static let failed = "The LG didn't wake up. Turn on Mobile TV On / Turn on via Wi-Fi, then try again."
}

enum LGWakeResult: Equatable {
    case connected
    case gaveUp
    case cancelled
    case burstsOnly
}

struct LGWakeTiming: Equatable {
    var window: TimeInterval
    var pauseNanoseconds: UInt64
    var probeTimeout: TimeInterval
    var connectWaitNanoseconds: UInt64

    /// Quick Start LG sets often need more than a few seconds after Wake-on-LAN
    /// before ports 3000/3001 accept SSAP. Keep waking through that window.
    static let live = LGWakeTiming(
        window: 22,
        pauseNanoseconds: 1_000_000_000,
        probeTimeout: 0.6,
        connectWaitNanoseconds: 12_000_000_000
    )

    /// The previous wake loop stopped after four closed polls, which is shorter
    /// than a normal LG power-on.
    static let legacyPollLimit = 4
}

enum LGWakeBanner {
    /// The red status line appears after a finished failure. An in-progress wake stays on the connecting state.
    static func showsError(linkState: RemoteSession.LinkState) -> Bool {
        switch linkState {
        case .notFound, .lost:
            return true
        default:
            return false
        }
    }

    static func shouldSuppressConnectFailure(wakeInProgress: Bool) -> Bool {
        wakeInProgress
    }

    static func shouldShowWakeFailure(_ result: LGWakeResult) -> Bool {
        result == .gaveUp
    }
}

/// Sends Wake-on-LAN, waits until the LG control port opens, then connects.
/// A transient handshake miss while the set is still coming up stays inside the window.
struct LGWakeRunner {
    var timing: LGWakeTiming
    var now: () -> Date
    var sleep: (UInt64) async -> Void
    var isCancelled: () -> Bool
    var isConnected: () -> Bool
    var sendBurst: (Int) async -> Void
    var portOpen: () async -> Bool
    var connectAndWait: () async -> Bool

    func run(reconnect: Bool) async -> LGWakeResult {
        let deadline = now().addingTimeInterval(timing.window)
        var burst = 0
        var sawPort = false

        while true {
            if isCancelled() { return .cancelled }
            if isConnected() { return .connected }

            await sendBurst(burst)
            burst += 1

            if reconnect {
                if await portOpen() {
                    sawPort = true
                    if isCancelled() { return .cancelled }
                    if await connectAndWait() || isConnected() {
                        return .connected
                    }
                }
            }

            if isCancelled() { return .cancelled }
            if isConnected() { return .connected }
            if now() >= deadline { break }
            await sleep(timing.pauseNanoseconds)
        }

        if !reconnect { return .burstsOnly }
        if isConnected() { return .connected }
        if sawPort {
            if await connectAndWait() || isConnected() {
                return .connected
            }
        }
        return .gaveUp
    }
}
