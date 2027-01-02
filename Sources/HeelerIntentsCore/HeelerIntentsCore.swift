import Foundation

/// Shared navigation-only AppIntents and privacy-safe widget snapshot models
/// compiled into both the `Heeler` app target and `HeelerWidgets` extension.
///
/// Security invariant (S1 / G1):
/// - Intents and widgets only navigate or display counts/kind/as-of metadata;
///   they never send terminal keys or expose pane titles, commands, or paths.
public enum HeelerIntentsCore {
    public static let appGroupIdentifier = "group.com.samuelreed.kevin.shared"
}
