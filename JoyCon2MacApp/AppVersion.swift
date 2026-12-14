import Foundation

/// The version stamped into Info.plist at build time by version.sh, which
/// takes it from the release tag. The About section used to show "1.0.0" and
/// "2026.05.05" typed into the view, so every release reported the same thing.
struct AppVersion {
    let version: String
    let build: String
    let commit: String
    let commitsSinceRelease: Int
    let isDirty: Bool

    static let current = AppVersion(info: Bundle.main.infoDictionary ?? [:])

    init(info: [String: Any]) {
        version = info["CFBundleShortVersionString"] as? String ?? "0.0.0"
        build = info["CFBundleVersion"] as? String ?? "0"
        commit = info["JoyCon2MacCommit"] as? String ?? ""
        commitsSinceRelease = (info["JoyCon2MacCommitsSinceRelease"] as? NSNumber)?.intValue ?? 0
        isDirty = (info["JoyCon2MacDirtyBuild"] as? NSNumber)?.boolValue ?? false
    }

    /// "0.1.6" for a release build; "0.1.6 + 3 commits" or "(modified)" for
    /// development builds, so a dev build is never mistaken for the release.
    var displayVersion: String {
        var text = version
        if commitsSinceRelease > 0 {
            text += " + \(commitsSinceRelease) commit\(commitsSinceRelease == 1 ? "" : "s")"
        }
        if isDirty { text += " (modified)" }
        return text
    }

    /// "45 · 2ee6ef1"
    var displayBuild: String {
        commit.isEmpty ? build : "\(build) · \(commit)"
    }

    var releaseURL: URL? {
        guard commitsSinceRelease == 0, !isDirty, version != "0.0.0" else { return nil }
        return URL(string: "https://github.com/OZORDI/JoyCon2Mac/releases/tag/v\(version)")
    }

    var commitURL: URL? {
        guard !commit.isEmpty else { return nil }
        return URL(string: "https://github.com/OZORDI/JoyCon2Mac/commit/\(commit)")
    }
}
