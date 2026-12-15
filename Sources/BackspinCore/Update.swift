import Foundation
import Security

/// A version like 1.3.0, compared part by part, so 1.10 comes after 1.9 and 1.3 equals 1.3.0.
public struct Version: Comparable, CustomStringConvertible {
    public let parts: [Int]
    public let description: String

    /// Parses "1.3.0" or a tag like "v1.3.0".
    public init?(_ string: String) {
        let text = string.hasPrefix("v") ? String(string.dropFirst()) : string
        let parts = text.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard parts.allSatisfy({ $0 != nil }) else { return nil }
        self.parts = parts.compactMap { $0 }
        description = text
    }

    private func padded(to count: Int) -> [Int] {
        parts + Array(repeating: 0, count: max(0, count - parts.count))
    }

    public static func == (a: Version, b: Version) -> Bool {
        let count = max(a.parts.count, b.parts.count)
        return a.padded(to: count) == b.padded(to: count)
    }

    public static func < (a: Version, b: Version) -> Bool {
        let count = max(a.parts.count, b.parts.count)
        return a.padded(to: count).lexicographicallyPrecedes(b.padded(to: count))
    }
}

public enum UpdateError: LocalizedError, Equatable {
    case noDownload, httpStatus(Int), unzipFailed, badSignature, wrongVersion, notWritable(String)

    public var errorDescription: String? {
        switch self {
        case .noDownload: "The latest release has no Backspin download."
        case .httpStatus(let status): "GitHub responded with HTTP status \(status)."
        case .unzipFailed: "The download couldn't be unzipped."
        case .badSignature: "The download isn't signed by Backspin's developer."
        case .wrongVersion: "The download isn't the version it should be."
        case .notWritable(let path): "Backspin can't replace itself at \(path)."
        }
    }
}

/// A published release on GitHub.
public struct Release {
    public let version: Version
    /// The release notes.
    public let page: URL
    /// Backspin-VERSION.zip.
    public let download: URL

    /// Parses a response from GitHub's latest release API.
    public init(gitHubJSON data: Data) throws {
        struct Response: Decodable {
            struct Asset: Decodable {
                let name: String
                let browserDownloadUrl: URL
            }
            let tagName: String
            let htmlUrl: URL
            let assets: [Asset]
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let response = try decoder.decode(Response.self, from: data)
        guard let version = Version(response.tagName),
              let asset = response.assets.first(where: { $0.name == "Backspin-\(version).zip" })
        else { throw UpdateError.noDownload }
        self.version = version
        page = response.htmlUrl
        download = asset.browserDownloadUrl
    }
}

/// Updates Backspin in place from its GitHub releases. An update is installed only if it's
/// signed the same way as the app it replaces, so a source build never takes a release build.
public enum Updater {
    public static let latestReleaseURL = URL(string: "https://api.github.com/repos/xinding33/backspin/releases/latest")!

    public static func latestRelease() async throws -> Release {
        var request = URLRequest(url: latestReleaseURL, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        try check(response)
        return try Release(gitHubJSON: data)
    }

    /// Downloads `release` and installs it in place of `app`. Relaunch afterwards to run it.
    public static func install(_ release: Release, replacing app: URL) async throws {
        // Before downloading anything that couldn't be put in place.
        try checkReplaceable(app)
        let (zip, response) = try await URLSession.shared.download(from: release.download)
        defer { try? FileManager.default.removeItem(at: zip) }
        try check(response)
        try install(zip: zip, version: release.version, replacing: app)
    }

    /// Unzips Backspin.app from `zip`, checks that it's `version` and is signed to satisfy `app`'s
    /// designated requirement, then swaps it in for `app`.
    public static func install(zip: URL, version: Version, replacing app: URL) throws {
        try checkReplaceable(app)
        let requirement = try designatedRequirement(of: app)
        let files = FileManager.default
        // On the same volume as the app, so the swap is a rename.
        let staging = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        defer { try? files.removeItem(at: staging) }

        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", zip.path, staging.path]
        try unzip.run()
        unzip.waitUntilExit()
        guard unzip.terminationStatus == 0 else { throw UpdateError.unzipFailed }

        let update = staging.appendingPathComponent("Backspin.app")
        guard satisfies(update, requirement) else { throw UpdateError.badSignature }
        let info = NSDictionary(contentsOf: update.appendingPathComponent("Contents/Info.plist"))
        guard let updateVersion = (info?["CFBundleShortVersionString"] as? String).flatMap(Version.init),
              updateVersion == version
        else { throw UpdateError.wrongVersion }

        _ = try files.replaceItemAt(app, withItemAt: update)
    }

    /// Fails unless this user can swap another bundle in for `app`. A copy macOS runs from where it
    /// was downloaded (App Translocation) is read-only, and so is one in a folder the user can't write to.
    public static func checkReplaceable(_ app: URL) throws {
        let files = FileManager.default
        guard app.pathExtension == "app", files.isWritableFile(atPath: app.path),
              files.isWritableFile(atPath: app.deletingLastPathComponent().path)
        else { throw UpdateError.notWritable(app.path) }
    }

    /// Whether `app` is signed with a Developer ID, as releases are. Source builds aren't, and
    /// can't install releases.
    public static func isDeveloperIDSigned(_ app: URL) -> Bool {
        var requirement: SecRequirement?
        let developerID = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        guard SecRequirementCreateWithString(developerID as CFString, [], &requirement) == errSecSuccess,
              let requirement
        else { return false }
        return satisfies(app, requirement)
    }

    static func designatedRequirement(of app: URL) throws -> SecRequirement {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess, let requirement
        else { throw UpdateError.badSignature }
        return requirement
    }

    static func satisfies(_ app: URL, _ requirement: SecRequirement) -> Bool {
        var code: SecStaticCode?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        return SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess && code != nil
            && SecStaticCodeCheckValidity(code!, flags, requirement) == errSecSuccess
    }

    private static func check(_ response: URLResponse) throws {
        if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 {
            throw UpdateError.httpStatus(status)
        }
    }
}
