import Foundation

/// Backspin 1.4.0 and earlier restarted after an update by exec'ing the new copy in the same
/// process, and macOS 27 never shows the menu bar item of a process that has exec'd. A copy
/// started that way restarts once more, as a process of its own.
public enum ExecRecovery {
    /// How long after one such restart another isn't tried, in case the times below mislead.
    public static let quietPeriod: TimeInterval = 2 * 60

    /// Whether this process should restart as a fresh one.
    ///
    /// - Parameters:
    ///   - processStart: when this process started. `execv` keeps it.
    ///   - executableChanged: the status-change time of this process's executable, which is when
    ///     the update unzipped it. Unlike the modification time, it can't be set to an earlier one.
    ///   - lastRestart: when this last restarted for this reason, if ever.
    ///
    /// An executable written after the process started means an earlier copy exec'd into it. A
    /// process opened normally always starts after its executable was written.
    public static func shouldRestart(processStart: Date, executableChanged: Date, now: Date, lastRestart: Date?) -> Bool {
        guard executableChanged > processStart else { return false }
        if let lastRestart, lastRestart <= now, now.timeIntervalSince(lastRestart) < quietPeriod { return false }
        return true
    }
}
