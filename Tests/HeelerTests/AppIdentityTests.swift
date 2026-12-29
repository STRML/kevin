import Foundation
import Testing
import UIKit

@testable import Heeler

@Suite("App identity")
struct AppIdentityTests {
    private static let stockPrefixes = ["dev.bybee", "group.dev.bybee"]

    @Test func bundleMatchesTheIdentityConstant() {
        #expect(Bundle.main.bundleIdentifier == AppIdentity.bundleID)
    }

    @Test func appGroupDerivesFromTheBundleID() {
        #expect(AppIdentity.appGroup == "group.\(AppIdentity.bundleID).shared")
        #expect(NotificationKeyStore.sharedAccessGroup == AppIdentity.appGroup)
    }

    @Test func watchNamesDeriveFromTheBundleID() {
        #expect(AppIdentity.watchBundleID == "com.samuelreed.kevin.watchkitapp")
        #expect(AppIdentity.watchAppGroup == "group.com.samuelreed.kevin.watch.shared")
        #expect(WatchWidgetKinds.needsYou == "com.samuelreed.kevin.watch.needs-you")
        #expect(WatchWidgetKinds.agents == "com.samuelreed.kevin.watch.agents")
        #expect(WatchWidgetKinds.usage == "com.samuelreed.kevin.watch.usage")
        #expect(WatchWidgetKinds.usageLimits == "com.samuelreed.kevin.watch.usage-limits")
    }

    @Test func infoPlistRegistersTheNamesTheCodeUses() throws {
        let info = try #require(Bundle.main.infoDictionary)
        let urlTypes = try #require(info["CFBundleURLTypes"] as? [[String: Any]])
        let schemes = urlTypes.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        #expect(schemes.contains(AgentActivityLink.scheme))
        #expect(AgentActivityLink.scheme == AppIdentity.urlScheme)

        let activityTypes = try #require(info["NSUserActivityTypes"] as? [String])
        #expect(activityTypes.contains(AgentRoute.activityType))

        let tasks = try #require(info["BGTaskSchedulerPermittedIdentifiers"] as? [String])
        #expect(tasks.contains(AgentUsageBackgroundRefresh.identifier))
    }

    @MainActor @Test func infoPlistDisablesMultipleScenes() throws {
        let info = try #require(Bundle.main.infoDictionary)
        let manifest = try #require(info["UIApplicationSceneManifest"] as? [String: Any])
        #expect(manifest["UIApplicationSupportsMultipleScenes"] as? Bool == false)
        #expect(!UIApplication.shared.supportsMultipleScenes)
    }

    @Test func hostHelperNamesDoNotCollideWithTheStockHelper() {
        #expect(HostHelperLaunchAgent.label == "com.samuelreed.kevin.host-helper")
        #expect(HostHelperScript.helperDirectorySuffix == "kevin/host-helper")
        #expect(HostHelperScript.unitName == "kevin-host-helper.service")
    }

    @MainActor @Test func hostSideFilesAndLabelsDoNotCollideWithStockHeeler() {
        #expect(HostHelperScript.extensionFileName == "kevin-session.js")
        #expect(HostHelperScript.rexSessionFolderName == "kevin-session")
        #expect(HerdrCoreWindowsExtensions.fileName == "kevin-session.js")
        #expect(HerdrCoreSessionHint.sessionLabel == "kevin.session")
        #expect(HerdrCoreSessionHint.pickLabel == "kevin.chat")
        #expect(OpenCodePluginEdit.folderName == "kevin-opencode")
        #expect(DroidChatHook.fileName == "kevin-droid.py")
    }

    @Test func theAppNeverOffersToInstallThePluginOfAnotherRepository() {
        #expect(!AppIdentity.offersHerdrPlugin)
    }

    @Test func derivedNamesCarryNoStockPrefix() {
        let names = [
            AppIdentity.bundleID, AppIdentity.appGroup, AppIdentity.qualified("ssh"),
            AgentRoute.activityType, AgentUsageBackgroundRefresh.identifier,
            HostHelperLaunchAgent.label, NotificationKeyStore.service,
            UsageWidgetSnapshotStore.usageKind, UsageWidgetSnapshotStore.limitsKind,
            AppIdentity.watchBundleID, AppIdentity.watchAppGroup, WatchWidgetKinds.needsYou,
            WatchWidgetKinds.agents, WatchWidgetKinds.usage, WatchWidgetKinds.usageLimits,
        ]
        for name in names {
            for prefix in Self.stockPrefixes {
                #expect(!name.hasPrefix(prefix), "\(name)")
            }
        }
    }

    @Test func guideLinksOpenTheRepositoryNotAHostedDocsSite() throws {
        #expect(
            AppIdentity.guideURL(file: "updates.md", fragment: "when-an-update-fails")?.absoluteString
                == "https://github.com/STRML/kevin/blob/main/docs/guides/updates.md#when-an-update-fails")
        #expect(AppIdentity.documentationURL == "https://github.com/STRML/kevin/tree/main/docs/guides")
        #expect(
            AppIdentity.guideURL(file: "chat-troubleshooting.md", fragment: "cant-tell-the-conversation")?.absoluteString
                == "https://github.com/STRML/kevin/blob/main/docs/guides/chat-troubleshooting.md#cant-tell-the-conversation")
    }
}
