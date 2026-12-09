import Foundation
import Testing

@testable import Heeler

/// The disclosure copy is a cross-surface contract (ADR 0069, #76): the
/// explainer and the settings section render the same strings, and the ticket
/// pins the load-bearing claims. These assertions guard those claims so a
/// well-meaning copy edit cannot quietly drop one.
@Suite("Notification privacy copy")
struct NotificationPrivacyCopyTests {
    private var allProse: String {
        (
            [
                NotificationPrivacyCopy.summary,
                NotificationPrivacyCopy.appleSeesTitle,
                NotificationPrivacyCopy.appleCannotSeeTitle,
                NotificationPrivacyCopy.explainerTitle,
            ] + NotificationPrivacyCopy.appleSees + NotificationPrivacyCopy.appleCannotSee
        ).joined(separator: "\n")
    }

    @Test func saysTheHostSendsStraightToAppleWithNoRelay() {
        let summary = NotificationPrivacyCopy.summary
        #expect(summary.localizedCaseInsensitiveContains("straight to Apple"))
        #expect(summary.localizedCaseInsensitiveContains("no relay"))
        #expect(!NotificationPrivacyCopy.appleSees.joined().localizedCaseInsensitiveContains("relay"))
        #expect(!NotificationPrivacyCopy.appleCannotSee.joined().localizedCaseInsensitiveContains("relay"))
        #expect(!allProse.localizedCaseInsensitiveContains("server"))
    }

    @Test func statesWhatAppleSees() {
        let sees = NotificationPrivacyCopy.appleSees.joined(separator: "\n")
        #expect(sees.localizedCaseInsensitiveContains("push token"))
        #expect(sees.localizedCaseInsensitiveContains("ciphertext"))
        #expect(sees.localizedCaseInsensitiveContains("IP"))
        #expect(sees.localizedCaseInsensitiveContains("how often"))
        #expect(sees.localizedCaseInsensitiveContains("status counts"))
        #expect(sees.localizedCaseInsensitiveContains("plaintext"))
        #expect(sees.localizedCaseInsensitiveContains("event timing"))
    }

    @Test func statesWhatAppleCannotSee() {
        let cannot = NotificationPrivacyCopy.appleCannotSee.joined(separator: "\n")
        // The exact plaintext fields, so the claim is concrete, not hand-wavy.
        #expect(cannot.localizedCaseInsensitiveContains("project name"))
        #expect(cannot.localizedCaseInsensitiveContains("task title"))
        #expect(cannot.localizedCaseInsensitiveContains("agent type"))
        #expect(cannot.localizedCaseInsensitiveContains("Host name"))
        #expect(cannot.localizedCaseInsensitiveContains("pane ID"))
        #expect(cannot.localizedCaseInsensitiveContains("per-agent details"))
        #expect(cannot.localizedCaseInsensitiveContains("Notification Key"))
    }

    @Test func linksToThePrivacyPolicy() throws {
        #expect(NotificationPrivacyCopy.privacyPolicyURL?.absoluteString == "https://github.com/STRML/kevin/blob/main/PRIVACY.md")
    }
}
