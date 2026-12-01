import Foundation

/// Every name that derives from this app's bundle identifier, so a change of
/// owner is one edit here plus `project.yml`, the entitlements and Info.plist
/// (`AppIdentityTests` holds them to this file).
enum AppIdentity {
    static let bundleID = "com.samuelreed.kevin"
    static let appGroup = "group.\(bundleID).shared"
    static let urlScheme = "kevin"

    /// Whether the app offers to install or update the Herdr plugin and shows
    /// the Setup Guide that walks through it. Off: the plugin's published
    /// branch is another project's, so no screen names its repository as
    /// something to install. Hosts that already run a plugin stay readable.
    static let offersHerdrPlugin = false

    static func qualified(_ suffix: String) -> String {
        "\(bundleID).\(suffix)"
    }

    /// The GitHub repository the app's links and the Herdr plugin install point
    /// at. Today it is Heeler's, the only public home of this code; set it to
    /// the fork's own once that exists, and publish the plugin branch from it
    /// first (`make plugin`), because the plugin branch of another repository
    /// carries that repository's defaults.
    static let repositorySlug = "ZingerLittleBee/Heeler"
    static let repositoryURL = "https://github.com/\(repositorySlug)"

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
