import Foundation

actor LogRateLimiter {
    private let maxLogsCount: Int
    private let timeDuration: TimeInterval
    private let cooldown: TimeInterval
    private let uptime: @Sendable () -> TimeInterval
    private var logCount = 0
    private var windowStart: TimeInterval?
    private var blockedUntil: TimeInterval?

    init(
        maxLogsCount: Int = 20_000,
        timeDuration: TimeInterval = 5,
        cooldown: TimeInterval = 60,
        uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.maxLogsCount = maxLogsCount
        self.timeDuration = timeDuration
        self.cooldown = cooldown
        self.uptime = uptime
    }

    // Drop excess log messages only; the core and other streams remain operational.
    func processLog() -> Bool {
        let now = uptime()
        if let blockedUntil {
            guard now >= blockedUntil else { return false }
            self.blockedUntil = nil
            windowStart = nil
            Logger.log("Log stream rate limit ended; displaying logs again.", level: .info)
        }

        if windowStart.map({ now - $0 >= timeDuration }) ?? true {
            windowStart = now
            logCount = 0
        }

        guard logCount < maxLogsCount else {
            blockedUntil = now + cooldown
            Logger.log("Log stream rate limit reached: \(maxLogsCount) messages in \(timeDuration)s; suppressing logs for \(cooldown)s.", level: .info)
            return false
        }
        logCount += 1
        return true
    }
}
