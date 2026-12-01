import Foundation
import Testing

@testable import Heeler

/// The guide Add Host shows on its first step, and the two hints a failed
/// connection earns: Tailscale and Remote Login, each only where the error
/// can mean it.
@Suite("New Host setup guide")
struct NewHostSetupGuideTests {
    @Test(arguments: [
        "100.64.0.1", "100.100.100.100", "100.127.255.254", "my-mac.tailnet-name.ts.net",
        "MY-MAC.TAILNET-NAME.TS.NET", "my-mac.tailnet-name.ts.net.", " 100.101.102.103 ",
    ])
    func recognisesATailscaleAddress(_ address: String) {
        #expect(NewHostSetupGuide.isTailscaleAddress(address))
    }

    @Test(arguments: [
        "", "mac", "mac.local", "192.168.1.20", "10.0.0.4", "100.63.255.255", "100.128.0.1",
        "100.64.0", "100.64.0.1.example.com", "100.64.0.256", "ts.net", "notts.net",
        "my-mac.ts.net.example.com",
    ])
    func doesNotTakeAnotherAddressForTailscale(_ address: String) {
        #expect(!NewHostSetupGuide.isTailscaleAddress(address))
    }

    @Test func aTimeoutMeansNoAnswer() {
        #expect(TransportError.timedOut.reachProblem == .noAnswer)
    }

    @Test func aConnectionThatCouldNotBeMadeIsNotAnAnswer() {
        #expect(TransportError.sshUnreachable(detail: "connectionFailed").reachProblem == .couldNotConnect)
    }

    @Test(arguments: [
        TransportError.authenticationFailed, .deviceKeyCorrupt, .cancelled,
        .hostKeyMismatch(
            known: HostKeyFingerprint(publicKeyBlob: Data("a".utf8)),
            presented: HostKeyFingerprint(publicKeyBlob: Data("b".utf8))),
        .jumpHostFailed(.sshUnreachable(detail: "x")),
        .overlayFailed(network: "n", reason: .timedOut),
        .socketNotFound(path: "/tmp/x"),
    ])
    func otherFailuresAreNotAReachProblem(_ error: TransportError) {
        #expect(error.reachProblem == nil)
    }

    @Test func everyRouteThatDidNotConnectIsOneReachProblem() {
        let error = TransportError.noRouteReached([
            RouteFailure(route: "a", mayNameAnotherMachine: false, error: .timedOut),
            RouteFailure(route: "b", mayNameAnotherMachine: false, error: .sshUnreachable(detail: "x")),
        ])
        #expect(error.reachProblem == .couldNotConnect)
        let silent = TransportError.noRouteReached([
            RouteFailure(route: "a", mayNameAnotherMachine: false, error: .timedOut)
        ])
        #expect(silent.reachProblem == .noAnswer)
    }

    @Test func aRouteThatGotFurtherKeepsTheCauseOutOfTheHint() {
        let error = TransportError.noRouteReached([
            RouteFailure(route: "a", mayNameAnotherMachine: false, error: .timedOut),
            RouteFailure(route: "b", mayNameAnotherMachine: false, error: .authenticationFailed),
        ])
        #expect(error.reachProblem == nil)
    }

    @Test func aFailedLookCarriesTheProblemItsErrorMeans() {
        let host = Host(name: "Studio", address: "studio.example", username: "dev")
        #expect(
            HostServerScanner.Failure(unableToConnect: TransportError.timedOut, host: host).reachProblem
                == .noAnswer)
        #expect(
            HostServerScanner.Failure(unableToConnect: TransportError.authenticationFailed, host: host)
                .reachProblem == nil)
        #expect(HostServerScanner.Failure(TransportError.timedOut, host: host).reachProblem == nil)
    }

    @Test func tailscaleIsNamedForATailscaleAddressThatDidNotAnswer() throws {
        let advice = try #require(NewHostSetupGuide.advice(for: .noAnswer, address: "100.64.0.9"))
        #expect(advice.checkTailscale)
        #expect(!advice.checkRemoteLogin)
        #expect(advice.message.contains("Tailscale"))
        #expect(!advice.message.contains("Remote Login"))
    }

    @Test func remoteLoginIsNamedWhereTheConnectionCouldNotBeMade() throws {
        let advice = try #require(NewHostSetupGuide.advice(for: .couldNotConnect, address: "100.64.0.9"))
        #expect(advice.checkTailscale)
        #expect(advice.checkRemoteLogin)
        let local = try #require(NewHostSetupGuide.advice(for: .couldNotConnect, address: "mac.local"))
        #expect(!local.checkTailscale)
        #expect(local.checkRemoteLogin)
        #expect(local.message.contains("Remote Login"))
        #expect(!local.message.contains("Tailscale"))
        #expect(local.message.hasPrefix("Check that Remote Login"))
        #expect(!local.message.contains("If it is"))
        #expect(advice.message.contains("If it is, check that Remote Login"))
    }

    @Test func aNameThatIsNotTailscaleGetsNoTailscaleHintForSilence() {
        #expect(NewHostSetupGuide.advice(for: .noAnswer, address: "mac.local") == nil)
    }

    @Test func noHintWithoutAReachProblem() {
        #expect(NewHostSetupGuide.advice(for: nil, address: "100.64.0.9") == nil)
        #expect(NewHostSetupGuide.advice(for: nil, address: "mac.local") == nil)
    }

    @Test func theGuideIsOpenUntilTheFirstHostIsAdded() {
        #expect(NewHostSetupGuide.presentation(hostCount: 0) == .inline)
        #expect(NewHostSetupGuide.presentation(hostCount: 1) == .helpButton)
        #expect(NewHostSetupGuide.presentation(hostCount: 12) == .helpButton)
    }

    @Test func collapsedStepsOpenOnlyTheFirst() {
        let open = NewHostSetupGuide.Step.allCases.filter(NewHostSetupGuide.opensFirst)
        #expect(open == [.tailscale])
    }

    @Test func theStepsRunInTheOrderOfTheSetup() {
        #expect(
            NewHostSetupGuide.Step.allCases.map(\.rawValue) == [
                "tailscale", "remoteLogin", "address", "user", "signIn", "cmux", "afterServers",
            ])
    }

    @Test func everyStepSaysWhatToDo() {
        for step in NewHostSetupGuide.Step.allCases {
            #expect(!step.title.isEmpty, "\(step)")
            #expect(!step.detail.isEmpty, "\(step)")
        }
    }

    @Test func theCmuxStepNamesTheSettingAndValueTheErrorsName() {
        let detail = NewHostSetupGuide.Step.cmux.detail
        #expect(detail.contains("Settings, Automation"))
        #expect(detail.contains("Socket Control Mode"))
        #expect(detail.contains("Automation mode"))
    }

    @Test func theLinksStayOnTailscaleAndTheAppStore() {
        #expect(NewHostSetupGuide.tailscaleAppStoreURL?.scheme == "https")
        #expect(NewHostSetupGuide.tailscaleAppStoreURL?.host() == "apps.apple.com")
        #expect(NewHostSetupGuide.tailscaleDownloadURL?.scheme == "https")
        #expect(NewHostSetupGuide.tailscaleDownloadURL?.host() == "tailscale.com")
    }

    @Test func noStepCarriesAnAddressOrAccountOfAPerson() {
        let text = NewHostSetupGuide.Step.allCases.map { "\($0.title) \($0.detail)" }.joined(separator: " ")
        #expect(text.range(of: #"\b\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}\b"#, options: .regularExpression) == nil)
        #expect(!text.localizedCaseInsensitiveContains("samuel"))
        #expect(!text.localizedCaseInsensitiveContains("bybee"))
    }
}
