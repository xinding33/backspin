import Foundation

/// Start at Login is a LaunchAgent, which also relaunches the app if it crashes.
public struct LaunchAgent {
    /// The app's bundle identifier, which names the agent too.
    public let label: String
    public let url: URL

    public init(label: String, directory: URL) {
        self.label = label
        url = directory.appendingPathComponent("\(label).plist")
    }

    public var isInstalled: Bool { FileManager.default.fileExists(atPath: url.path) }

    /// The program the installed agent starts, or nil if there's no readable agent.
    public var executable: String? {
        (installedPropertyList?["ProgramArguments"] as? [String])?.first
    }

    private var installedPropertyList: [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }

    public func propertyList(executable: String) -> [String: Any] {
        [
            "Label": label,
            "ProgramArguments": [executable],
            // Lists the agent under the app's name in System Settings › General › Login Items.
            "AssociatedBundleIdentifiers": [label],
            "RunAtLoad": true,
            // Started again after a crash, left alone after Quit.
            "KeepAlive": ["SuccessfulExit": false],
            "ProcessType": "Interactive",
            // Only in a login session with a menu bar, not over SSH.
            "LimitLoadToSessionType": "Aqua",
        ]
    }

    public func install(executable: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let plist = propertyList(executable: executable)
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: url, options: .atomic)
    }

    /// Rewrites an installed agent that doesn't start `executable` the way `install` would, as
    /// after the app has moved or an update changed what the agent says. An agent that's already
    /// right is left untouched. Returns whether it was rewritten.
    @discardableResult
    public func correct(executable: String) throws -> Bool {
        guard isInstalled else { return false }
        let wanted = propertyList(executable: executable)
        if let current = installedPropertyList, NSDictionary(dictionary: current).isEqual(to: wanted) { return false }
        try install(executable: executable)
        return true
    }

    /// Why a login item mustn't start `executable`, or nil if it may.
    public static func problem(withExecutable executable: String) -> String? {
        // macOS runs an app opened straight from where it was downloaded from a random, read-only
        // copy, which is gone after a restart.
        if executable.contains("/AppTranslocation/") {
            return "Move Backspin to the Applications folder and open it from there. "
                + "Opened from where it was downloaded, it runs from a temporary copy that's gone after a restart."
        }
        // A program built from source and run by itself mustn't take the installed app's place at login.
        if !executable.contains(".app/Contents/MacOS/") {
            return "Start at Login needs Backspin.app, and this copy is a bare program."
        }
        return nil
    }

    public func remove() throws {
        try FileManager.default.removeItem(at: url)
    }
}

/// Moves state left by an earlier name of the app (Backspin was ScrollFlip before 1.3.0).
/// Each step does nothing once the old state is gone, so it's safe to run at every launch.
public enum LegacyMigration {
    /// Renames the old log, unless there's already a new one.
    public static func moveLog(from old: URL, to new: URL) {
        let files = FileManager.default
        guard files.fileExists(atPath: old.path), !files.fileExists(atPath: new.path) else { return }
        try? files.moveItem(at: old, to: new)
    }

    /// Whether the old preferences domain has any settings. Once removed, it reads as empty, not nil.
    public static func hasSettings(in oldDomain: String, _ defaults: UserDefaults) -> Bool {
        !(defaults.persistentDomain(forName: oldDomain) ?? [:]).isEmpty
    }

    /// Copies the settings `defaults` doesn't have yet from the old preferences domain, then
    /// deletes that domain. Returns whether there were any.
    @discardableResult
    public static func moveSettings(from oldDomain: String, to defaults: UserDefaults) -> Bool {
        guard let old = defaults.persistentDomain(forName: oldDomain), !old.isEmpty else { return false }
        for (key, value) in old where defaults.object(forKey: key) == nil {
            defaults.set(value, forKey: key)
        }
        defaults.removePersistentDomain(forName: oldDomain)
        return true
    }

    /// Turns Start at Login on for the new agent if the old one had it, then removes the old
    /// agent. Doesn't load or unload anything in launchd. Returns whether there was an old agent.
    @discardableResult
    public static func moveLaunchAgent(from old: LaunchAgent, to new: LaunchAgent, executable: String) throws -> Bool {
        guard old.isInstalled else { return false }
        if !new.isInstalled { try new.install(executable: executable) }
        try old.remove()
        return true
    }
}
