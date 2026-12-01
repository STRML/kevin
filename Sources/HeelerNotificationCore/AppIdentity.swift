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

    /// Kevin's own GitHub repository, nil until it has one. Every link that would
    /// present a repository as Kevin's own (Documentation, Star on GitHub, the
    /// Privacy Policy, the update guide) is hidden while this is nil.
    static let repositorySlug: String? = nil

    static var repositoryURL: String? {
        repositorySlug.map { "https://github.com/\($0)" }
    }

    /// The guides folder the Documentation row opens.
    static var documentationURL: String? {
        repositoryURL.map { "\($0)/tree/main/docs/guides" }
    }

    /// A guide of Kevin's own, by heading. Each fragment is a heading of the
    /// Markdown file as GitHub slugs it. Nil while Kevin has no repository, so
    /// no screen links to a page written for another app.
    static func guideURL(file: String, fragment: String) -> URL? {
        guard let repositoryURL else { return nil }
        var components = URLComponents(string: "\(repositoryURL)/blob/main/docs/guides/\(file)")
        components?.fragment = fragment
        return components?.url
    }
}
