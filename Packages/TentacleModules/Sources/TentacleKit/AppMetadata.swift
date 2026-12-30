import Foundation

/// Shared app-level links and version formatting helpers used by both iOS and macOS targets.
public enum AppMetadata {
    public static let telegramHandle = "t.me/takosoftware"
    public static let telegramURL = URL(string: "https://t.me/takosoftware")!
    public static let appStoreID = "6840213965"
    public static let appStoreURL = URL(string: "https://apps.apple.com/app/id\(appStoreID)")!
    public static let appStoreReviewURL = URL(string: "https://apps.apple.com/app/id\(appStoreID)?action=write-review")!

    /// Formats the app version in compact `1.0(2)` notation.
    public static func formattedVersion(shortVersion: String?, build: String?) -> String {
        let version = shortVersion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let buildNumber = build?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch (version.isEmpty, buildNumber.isEmpty) {
        case (false, false):
            return "\(version)(\(buildNumber))"
        case (false, true):
            return version
        case (true, false):
            return buildNumber
        case (true, true):
            return "—"
        }
    }

    public static func currentBundleVersion(in bundle: Bundle = .main) -> String {
        formattedVersion(
            shortVersion: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            build: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        )
    }
}
