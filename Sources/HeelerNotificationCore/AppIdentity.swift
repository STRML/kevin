import Foundation

/// Every name that derives from this app's bundle identifier, so a change of
/// owner is one edit here plus `project.yml`, the entitlements and Info.plist
/// (`AppIdentityTests` holds them to this file).
enum AppIdentity {
    static let bundleID = "com.samuelreed.kevin"
    static let appGroup = "group.\(bundleID).shared"
    static let urlScheme = "kevin"
    static let watchBundleID = "\(bundleID).watchkitapp"
    /// Shared by the Watch app and its complications, on the Watch only.
    static let watchAppGroup = "group.\(bundleID).watch.shared"

    /// Whether the app registers a Herdr plugin and counts it for Live
    /// Activities. Off: the plugin's published branch is another project's, so
    /// the app never installs or updates it. Hosts that already run a plugin
    /// stay readable.
    static let offersHerdrPlugin = false

    static func qualified(_ suffix: String) -> String {
        "\(bundleID).\(suffix)"
    }

    /// Kevin's own GitHub repository. Links for GitHub, Documentation, the
    /// Privacy Policy, and in-app guides resolve against this repository.
    static let repositorySlug: String? = "STRML/kevin"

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

/// The Watch complications' WidgetKit kinds.
enum WatchWidgetKinds {
    static let needsYou = AppIdentity.qualified("watch.needs-you")
    static let agents = AppIdentity.qualified("watch.agents")
    static let usage = AppIdentity.qualified("watch.usage")
    static let usageLimits = AppIdentity.qualified("watch.usage-limits")
}
