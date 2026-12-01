import SwiftUI

/// What Add Host tells someone who has not connected a Mac yet: the setup in
/// the order it is done, and, after a connection fails, the two things that
/// most often stand in the way. Each hint is shown only where the failure can
/// mean it.
enum NewHostSetupGuide {
    /// The steps, in the order someone does them. The raw value names the step
    /// for tests and accessibility.
    enum Step: String, CaseIterable, Identifiable {
        case tailscale, remoteLogin, address, user, signIn, cmux, afterServers

        var id: String { rawValue }

        var title: String {
            switch self {
            case .tailscale: String(localized: "Install Tailscale on the Mac and on this device")
            case .remoteLogin: String(localized: "On the Mac, turn on Remote Login")
            case .address: String(localized: "Use the Mac's Tailscale name as the Address")
            case .user: String(localized: "Enter the Mac's account name as the User")
            case .signIn: String(localized: "Sign in with the Device Key")
            case .cmux: String(localized: "Using cmux? Allow automation")
            case .afterServers: String(localized: "After Kevin lists the Servers")
            }
        }

        var detail: String {
            switch self {
            case .tailscale:
                String(localized: "Sign in to the same Tailscale account on both. This is the recommended way: it works away from home and opens no port on your router.")
            case .remoteLogin:
                String(localized: "Open System Settings, General, Sharing, and turn on Remote Login. Make sure Allow access for includes your user.")
            case .address:
                String(localized: "Find the Mac's machine name in the Tailscale app on the Mac, or on the Machines page of the Tailscale admin console. Type that name, or the Mac's 100.x address, as the Address in Add Host. Either works from anywhere. A local address works only on the same Wi-Fi.")
            case .user:
                String(localized: "In Terminal on the Mac, run whoami and type what it prints.")
            case .signIn:
                String(localized: "In Add Host, under Authentication, tap Copy authorized_keys Line, then add that line to ~/.ssh/authorized_keys on the Mac. Create the folder first with mkdir -p ~/.ssh if it is missing. Or choose Password, if the Mac allows password login.")
            case .cmux:
                String(localized: "In cmux, open Settings, Automation, and set Socket Control Mode to Automation mode. Until then, cmux accepts only processes started inside its own terminals, which Kevin is not.")
            case .afterServers:
                String(localized: "Open the Host's details and install the Host Helper, then turn on notifications in Settings › Notifications. Notifications also need an Apple push key on the Mac.")
            }
        }
    }

    /// Tailscale's own pages: the iOS app's App Store listing and the download
    /// page, which lists the Mac's installers. Both loaded when checked.
    static let tailscaleAppStoreURL = URL(string: "https://apps.apple.com/app/tailscale/id1470499037")
    static let tailscaleDownloadURL = URL(string: "https://tailscale.com/download")

    /// The line for someone who does not want the Tailscale app.
    static var alternative: String {
        String(localized: "Rather not install the Tailscale app? Kevin can join your tailnet itself: open More Options, or Settings › Overlay Networks.")
    }

    /// Which of the two addresses the field takes does what.
    static var addressKinds: String {
        String(localized: "A Tailscale name or 100.x address works from anywhere. A local address works only on the same Wi-Fi.")
    }

    enum Presentation: Equatable {
        /// Above the address, until the first Host is added.
        case inline
        /// Behind a button on the toolbar.
        case helpButton
    }

    /// When the steps are collapsed, only the first is open.
    static func opensFirst(_ step: Step) -> Bool {
        step == Step.allCases.first
    }

    static func presentation(hostCount: Int) -> Presentation {
        hostCount == 0 ? .inline : .helpButton
    }

    /// Why a connection that did not get as far as SSH's login failed, as far
    /// as the error says.
    enum ReachProblem: Equatable, Sendable {
        /// Nothing answered before the deadline.
        case noAnswer
        /// The connection could not be made: refused, no route, or dropped
        /// before login.
        case couldNotConnect
    }

    /// Tailscale's IPv4 range is 100.64.0.0/10, and a tailnet's names end in
    /// `.ts.net`.
    static func isTailscaleAddress(_ address: String) -> Bool {
        var name = address.trimmingCharacters(in: .whitespaces).lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        if name.hasSuffix(".ts.net") { return name.count > ".ts.net".count }
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        let octets = parts.compactMap { part -> Int? in
            guard !part.isEmpty, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber) else { return nil }
            return Int(part).flatMap { (0...255).contains($0) ? $0 : nil }
        }
        guard octets.count == 4 else { return false }
        return octets[0] == 100 && (64...127).contains(octets[1])
    }

    struct Advice: Equatable {
        let checkTailscale: Bool
        let checkRemoteLogin: Bool

        var message: String {
            var sentences: [String] = []
            if checkTailscale {
                sentences.append(String(localized: "Check that Tailscale is on, on this device and on the Mac."))
            }
            if checkRemoteLogin {
                sentences.append(
                    checkTailscale
                        ? String(localized: "If it is, check that Remote Login is on in System Settings, General, Sharing on the Mac.")
                        : String(localized: "Check that Remote Login is on in System Settings, General, Sharing on the Mac."))
            }
            return sentences.joined(separator: " ")
        }
    }

    /// Tailscale for a Tailscale address that could not be reached, Remote
    /// Login for a connection that could not be made. Nothing for any other
    /// failure.
    static func advice(for problem: ReachProblem?, address: String) -> Advice? {
        guard let problem else { return nil }
        let checkTailscale = isTailscaleAddress(address)
        let checkRemoteLogin = problem == .couldNotConnect
        guard checkTailscale || checkRemoteLogin else { return nil }
        return Advice(checkTailscale: checkTailscale, checkRemoteLogin: checkRemoteLogin)
    }
}

extension TransportError {
    /// What a failure to get as far as the login says about the connection, nil
    /// for any failure that got further or never tried.
    var reachProblem: NewHostSetupGuide.ReachProblem? {
        switch self {
        case .timedOut:
            return .noAnswer
        case .sshUnreachable:
            return .couldNotConnect
        case .noRouteReached(let failures):
            let problems = failures.map(\.error.reachProblem)
            guard !problems.isEmpty, !problems.contains(nil) else { return nil }
            return problems.contains(.couldNotConnect) ? .couldNotConnect : .noAnswer
        default:
            return nil
        }
    }
}

/// The steps as rows of a form. On the first step of Add Host they are
/// `collapsible`: each shows its title, and only the first is open. The help
/// sheet keeps every step open.
struct NewHostSetupGuideSection: View {
    var collapsible = false

    var body: some View {
        Section {
            ForEach(Array(NewHostSetupGuide.Step.allCases.enumerated()), id: \.element) { index, step in
                if collapsible {
                    NewHostSetupDisclosureRow(number: index + 1, step: step)
                } else {
                    NewHostSetupStepRow(number: index + 1, step: step)
                }
            }
        } header: {
            Text("Set up your Mac")
        } footer: {
            Text(NewHostSetupGuide.alternative)
        }
    }
}

/// A step with its title and detail always shown.
private struct NewHostSetupStepRow: View {
    let number: Int
    let step: NewHostSetupGuide.Step

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            NewHostSetupStepNumber(number: number)
            VStack(alignment: .leading, spacing: 6) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(step.title)
                        .font(.subheadline.weight(.semibold))
                    Text(step.detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(
                    String(localized: "Step \(number) of \(NewHostSetupGuide.Step.allCases.count). \(step.title). \(step.detail)"))
                .accessibilityIdentifier("hosts.wizard.setup.\(step.rawValue)")
                if step == .tailscale {
                    NewHostTailscaleLinks()
                }
            }
        }
    }
}

/// A step that opens on a tap: the title is the label, and the detail and any
/// links are what opens. The disclosure says expanded or collapsed to VoiceOver.
private struct NewHostSetupDisclosureRow: View {
    let number: Int
    let step: NewHostSetupGuide.Step
    @State private var isExpanded: Bool

    init(number: Int, step: NewHostSetupGuide.Step) {
        self.number = number
        self.step = step
        _isExpanded = State(initialValue: NewHostSetupGuide.opensFirst(step))
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 6) {
                Text(step.detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if step == .tailscale {
                    NewHostTailscaleLinks()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                NewHostSetupStepNumber(number: number)
                Text(step.title)
                    .font(.subheadline.weight(.semibold))
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(
                String(localized: "Step \(number) of \(NewHostSetupGuide.Step.allCases.count). \(step.title)"))
        }
        .accessibilityIdentifier("hosts.wizard.setup.\(step.rawValue)")
    }
}

private struct NewHostSetupStepNumber: View {
    let number: Int

    var body: some View {
        Text(verbatim: "\(number)")
            .font(.subheadline.weight(.semibold).monospacedDigit())
            .foregroundStyle(.tint)
            .accessibilityHidden(true)
    }
}

/// Each link is a borderless button of its own, so a tap on the row opens
/// nothing and VoiceOver reaches both. Their text lines up with the step's at
/// every text size.
private struct NewHostTailscaleLinks: View {
    var body: some View {
        if let url = NewHostSetupGuide.tailscaleAppStoreURL {
            link("Tailscale on the App Store", url)
        }
        if let url = NewHostSetupGuide.tailscaleDownloadURL {
            link("Tailscale for Mac", url)
        }
    }

    private func link(_ title: LocalizedStringKey, _ url: URL) -> some View {
        Link(destination: url) {
            Text(title)
                .font(.footnote)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.borderless)
    }
}

/// The button that brings the guide back once a Host has been added.
struct NewHostSetupHelpButton: View {
    @State private var isShowing = false

    var body: some View {
        Button {
            isShowing = true
        } label: {
            Image(systemName: "questionmark.circle")
        }
        .accessibilityLabel("Set Up Your Mac")
        .accessibilityIdentifier("hosts.wizard.setup.help")
        .sheet(isPresented: $isShowing) {
            NavigationStack {
                Form { NewHostSetupGuideSection() }
                    .navigationTitle("Set Up Your Mac")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { isShowing = false }
                        }
                    }
            }
        }
    }
}

/// The footer under the Address fields: which address works where, then what
/// More Options holds.
struct NewHostAddressFooter: View {
    let moreOptions: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(NewHostSetupGuide.addressKinds)
            Text(moreOptions)
        }
    }
}

/// What to check after a connection failed, under the failure it explains.
struct NewHostFailureAdvice: View {
    let problem: NewHostSetupGuide.ReachProblem?
    let address: String

    var body: some View {
        if let advice = NewHostSetupGuide.advice(for: problem, address: address) {
            Label {
                Text(advice.message)
                    .font(.subheadline)
            } icon: {
                Image(systemName: "lightbulb")
                    .foregroundStyle(.tint)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("hosts.wizard.failure.advice")
        }
    }
}
