import Foundation

/// Every name that derives from this app's bundle identifier, so a change of
/// owner is one edit here plus `project.yml`, the entitlements and Info.plist
/// (`AppIdentityTests` holds them to this file).
enum AppIdentity {
    static let bundleID = "com.samuelreed.kevin"
    static let appGroup = "group.\(bundleID).shared"
    static let urlScheme = "kevin"

    static func qualified(_ suffix: String) -> String {
        "\(bundleID).\(suffix)"
    }

    private static let repositoryURL = "https://github.com/ZingerLittleBee/Heeler"

    /// The guides folder the Documentation row opens.
    static let documentationURL = "\(repositoryURL)/tree/main/docs/guides"

    /// A guide the app links to by heading. Each fragment is a heading of the
    /// Markdown file as GitHub slugs it.
    static func guideURL(file: String, fragment: String) -> URL? {
        var components = URLComponents(string: "\(repositoryURL)/blob/main/docs/guides/\(file)")
        components?.fragment = fragment
        return components?.url
    }
}
