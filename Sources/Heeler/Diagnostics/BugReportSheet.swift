import PhotosUI
import SwiftUI
import UIKit

/// Half-height bug-report composer opened from the Composer `+` menu.
///
/// The screenshot and live app-state snapshot are already captured before this
/// sheet opens so neither the `+` menu nor this sheet appears in the frame.
struct BugReportSheet: View {
    @State private var store: BugReportStore
    let hosts: [Host]
    let connectedHostIDs: Set<Host.ID>
    let onOpenAgent: (ConsoleAgent.ID) -> Void

    @State private var isNoteFocused = false
    @State private var previewImageData: Data?
    @State private var isShowingPhotoPicker = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var isShowingCamera = false
    @State private var isShowingCameraAccessAlert = false
    @State private var isLoadingPhotos = false
    @State private var hasClipboardImages = UIPasteboard.general.hasImages
    @Environment(\.dismiss) private var dismiss
    @Environment(\.fitsAgentDetailToWindow) private var isDuoOuter

    private static let launchableKinds: [SupportedAgentKind] = [
        .claude, .antigravity, .codex, .omp, .pi, .opencode, .gemini,
    ]

    init(
        store: BugReportStore,
        hosts: [Host],
        connectedHostIDs: Set<Host.ID>,
        onOpenAgent: @escaping (ConsoleAgent.ID) -> Void
    ) {
        _store = State(initialValue: store)
        self.hosts = hosts
        self.connectedHostIDs = connectedHostIDs
        self.onOpenAgent = onOpenAgent
    }

    var body: some View {
        @Bindable var store = store
        NavigationStack {
            Group {
                if case .completed(let result) = store.phase {
                    completedView(result)
                } else {
                    composeForm(store)
                }
            }
            .navigationTitle("Report Bug")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if case .completed = store.phase {
                        EmptyView()
                    } else {
                        Button("Cancel") { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if case .completed = store.phase {
                        Button("Done") { dismiss() }
                            .fontWeight(.semibold)
                    } else {
                        Button("Send") {
                            isNoteFocused = false
                            Task { await store.submit() }
                        }
                        .fontWeight(.semibold)
                        .disabled(!store.canSubmit)
                        .accessibilityIdentifier("bugReport.send")
                    }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    if case .completed = store.phase {
                        EmptyView()
                    } else {
                        Button("Send") {
                            isNoteFocused = false
                            Task { await store.submit() }
                        }
                        .fontWeight(.semibold)
                        .disabled(!store.canSubmit)
                    }
                }
            }
            .onAppear {
                hasClipboardImages = UIPasteboard.general.hasImages
                if case .composing = store.phase {
                    isNoteFocused = true
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in
                hasClipboardImages = UIPasteboard.general.hasImages
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                hasClipboardImages = UIPasteboard.general.hasImages
            }
            .onDisappear { store.cancel() }
            .photosPicker(
                isPresented: $isShowingPhotoPicker,
                selection: $selectedPhotoItems,
                maxSelectionCount: max(1, store.remainingPhotoSlots),
                selectionBehavior: .ordered,
                matching: .images)
            .onChange(of: selectedPhotoItems) { _, items in
                guard !items.isEmpty else { return }
                selectedPhotoItems = []
                Task { await loadPickedPhotos(items) }
            }
            .background {
                Color.clear
                    .fullScreenCover(isPresented: $isShowingCamera) {
                        CameraPhotoPicker(
                            onCapture: { image in
                                isShowingCamera = false
                                Task { await loadCapturedPhoto(image) }
                            },
                            onCancel: {
                                isShowingCamera = false
                            })
                        .ignoresSafeArea()
                    }
            }
            .alert("Camera Access Needed", isPresented: $isShowingCameraAccessAlert) {
                Button("Open Settings") { CameraAccess.openSettings() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Allow camera access in Settings to take and attach photos.")
            }
            .sheet(
                isPresented: Binding(
                    get: { previewImageData != nil },
                    set: { if !$0 { previewImageData = nil } })
            ) {
                if let data = previewImageData, let image = UIImage(data: data) {
                    NavigationStack {
                        ScrollView([.horizontal, .vertical]) {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: .infinity)
                        }
                        .background(Color.black)
                        .navigationTitle("Attached Image")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { previewImageData = nil }
                            }
                        }
                    }
                }
            }
        }
        .presentationDetents(isDuoOuter ? [.large] : [.medium, .large])
    }

    @ViewBuilder
    private func composeForm(_ store: BugReportStore) -> some View {
        @Bindable var bindable = store
        List {
            if case .failed(let message) = store.phase {
                Section {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.errorInk)
                }
            }

            if case .sending(let statusText) = store.phase {
                Section {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text(statusText)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                BugReportNoteField(
                    placeholder: String(localized: "What went wrong?"),
                    text: $bindable.note,
                    isFocused: $isNoteFocused,
                    isDisabled: store.isSending,
                    onPasteImages: {
                        guard store.remainingPhotoSlots > 0, !store.isSending else { return }
                        let attachments = ClipboardAttachment.currentAll()
                        Task { await loadPastedAttachments(attachments) }
                    })
                    .accessibilityIdentifier("bugReport.note")

                attachmentsStrip(store)
            }

            Section {
                if hosts.isEmpty {
                    Text("Add and connect a Host first to send bug reports.")
                        .foregroundStyle(.secondary)
                } else {
                    Picker(
                        "Host",
                        selection: Binding(
                            get: { store.selectedHostID },
                            set: { store.selectHost($0) })
                    ) {
                        ForEach(hosts) { host in
                            let connected = connectedHostIDs.contains(host.id)
                            Text(connected ? "\(host.hostName) (Connected)" : "\(host.hostName) (Offline)")
                                .tag(Optional(host.id))
                        }
                    }
                    .disabled(store.isSending)
                    .accessibilityIdentifier("bugReport.hostPicker")

                    if store.isSelectedHostConnected {
                        Picker("Deliver To", selection: $bindable.deliveryMode) {
                            let kevinAgents = store.matchingKevinAgents
                            if !kevinAgents.isEmpty {
                                Section("Kevin Sessions") {
                                    ForEach(kevinAgents) { agent in
                                        Text(agentOptionLabel(agent))
                                            .tag(BugReportDeliveryMode.existingAgent(agent.id))
                                    }
                                }
                            }
                            if store.selectedHostCanStartAgents {
                                Text(createSessionLabel)
                                    .tag(BugReportDeliveryMode.createSession)
                            }
                            let others = store.otherLiveAgentsOnSelectedHost
                            if !others.isEmpty {
                                Section("Other Agents") {
                                    ForEach(others) { agent in
                                        Text(agentOptionLabel(agent))
                                            .tag(BugReportDeliveryMode.existingAgent(agent.id))
                                    }
                                }
                            }
                            Text("Save Files Only")
                                .tag(BugReportDeliveryMode.saveFilesOnly)
                        }
                        .disabled(store.isSending)
                        .accessibilityIdentifier("bugReport.deliveryPicker")

                        if store.deliveryMode == .createSession {
                            Picker("Agent Harness", selection: $bindable.newSessionKind) {
                                ForEach(Self.launchableKinds) { kind in
                                    Text(kind.displayName).tag(kind)
                                }
                            }
                            .disabled(store.isSending)

                            if store.matchingKevinWorkspace == nil {
                                TextField(
                                    "Repo path (blank auto-finds ~/git/oss/kevin)",
                                    text: $bindable.newSessionDirectory
                                )
                                .font(.footnote.monospaced())
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .disabled(store.isSending)
                            }
                        }
                    } else if let host = store.selectedHost {
                        Label(
                            "\(host.hostName) is offline. Pick a connected Host to send.",
                            systemImage: "wifi.slash"
                        )
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text(
                    "Saves screenshot, full sanitized app state (app-state.json), recent logs, and crash reports to ~/.kevin/bug-reports/ on the chosen Host."
                )
            }
        }
        .contentMargins(.top, 8, for: .scrollContent)
    }

    @ViewBuilder
    private func completedView(_ result: BugReportResult) -> some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Label(completionHeadline(result), systemImage: completionIcon(result))
                        .font(.headline)
                        .foregroundStyle(completionTint(result))
                    Text(completionDetail(result))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text(result.uploaded.folderPath)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                .padding(.vertical, 4)
            }

            if let targetAgentID = completedAgentID(result) {
                Section {
                    Button {
                        onOpenAgent(targetAgentID)
                        dismiss()
                    } label: {
                        Label("Open Kevin Session", systemImage: "arrow.right.circle")
                    }
                }
            }
        }
    }

    private var createSessionLabel: String {
        if let ws = store.matchingKevinWorkspace {
            return String(localized: "New Agent in \(ws.label)")
        }
        return String(localized: "Create New \(store.settings.sessionMatchQuery) Session")
    }

    @ViewBuilder
    private func attachmentsStrip(_ store: BugReportStore) -> some View {
        @Bindable var bindable = store
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 10) {
                if let png = store.request.screenshotPNG, let image = UIImage(data: png) {
                    VStack(spacing: 4) {
                        Button {
                            previewImageData = png
                        } label: {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 60, height: 84)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(.separator, lineWidth: 1))
                                .opacity(store.includeScreenshot ? 1.0 : 0.35)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Preview screenshot")

                        Button {
                            bindable.includeScreenshot.toggle()
                        } label: {
                            Label(
                                store.includeScreenshot ? "Shot" : "No Shot",
                                systemImage: store.includeScreenshot ? "checkmark.circle.fill" : "circle"
                            )
                            .font(.caption2)
                            .foregroundStyle(store.includeScreenshot ? Color.accentColor : .secondary)
                        }
                        .buttonStyle(.plain)
                        .disabled(store.isSending)
                    }
                }

                ForEach(store.extraPhotos) { photo in
                    if let image = UIImage(data: photo.data) {
                        ZStack(alignment: .topTrailing) {
                            Button {
                                previewImageData = photo.data
                            } label: {
                                Image(uiImage: image)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 60, height: 84)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(.separator, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Preview attached photo")

                            Button {
                                store.removePhoto(id: photo.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 18))
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, Color.black.opacity(0.75))
                            }
                            .buttonStyle(.plain)
                            .offset(x: 5, y: -5)
                            .disabled(store.isSending)
                            .accessibilityLabel("Remove attached photo")
                        }
                    }
                }

                if store.remainingPhotoSlots > 0 {
                    if hasClipboardImages {
                        Button {
                            let attachments = ClipboardAttachment.currentAll()
                            Task { await loadPastedAttachments(attachments) }
                        } label: {
                            VStack(spacing: 4) {
                                Image(systemName: "doc.on.clipboard")
                                    .font(.system(size: 20))
                                Text("Paste")
                                    .font(.caption2)
                            }
                            .foregroundStyle(.secondary)
                            .frame(width: 60, height: 84)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(.separator, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                        }
                        .buttonStyle(.plain)
                        .disabled(store.isSending || isLoadingPhotos)
                        .accessibilityLabel("Paste image from clipboard")
                        .accessibilityIdentifier("bugReport.pastePhoto")
                    }

                    Button {
                        isNoteFocused = false
                        isShowingPhotoPicker = true
                    } label: {
                        VStack(spacing: 4) {
                            if isLoadingPhotos {
                                ProgressView()
                            } else {
                                Image(systemName: "photo.badge.plus")
                                    .font(.system(size: 20))
                            }
                            Text("Photos")
                                .font(.caption2)
                        }
                        .foregroundStyle(.secondary)
                        .frame(width: 60, height: 84)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(.separator, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isSending || isLoadingPhotos)
                    .accessibilityLabel("Attach photos")
                    .accessibilityIdentifier("bugReport.addPhotos")

                    if CameraAccess.isAvailable {
                        Button {
                            isNoteFocused = false
                            Task { @MainActor in
                                switch await CameraAccess.request() {
                                case .authorized: isShowingCamera = true
                                case .denied: isShowingCameraAccessAlert = true
                                case .unavailable: break
                                }
                            }
                        } label: {
                            VStack(spacing: 4) {
                                Image(systemName: "camera")
                                    .font(.system(size: 20))
                                Text("Camera")
                                    .font(.caption2)
                            }
                            .foregroundStyle(.secondary)
                            .frame(width: 60, height: 84)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(.separator, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                        }
                        .buttonStyle(.plain)
                        .disabled(store.isSending || isLoadingPhotos)
                        .accessibilityLabel("Take photo")
                        .accessibilityIdentifier("bugReport.takePhoto")
                    }
                }
            }
            .padding(.top, 6)
            .padding(.bottom, 2)
            .padding(.trailing, 6)
        }
    }

    private func loadPickedPhotos(_ items: [PhotosPickerItem]) async {
        guard !items.isEmpty else { return }
        isLoadingPhotos = true
        defer { isLoadingPhotos = false }
        let preparer = ImagePreparer()
        for item in items {
            guard store.remainingPhotoSlots > 0 else { break }
            let selection = PhotosPickerImageSelection(item: item)
            guard let prepared = try? await preparer.prepare(selection) else { continue }
            defer { try? prepared.remove() }
            guard let data = try? Data(contentsOf: prepared.fileURL), !data.isEmpty else { continue }
            store.appendPhoto(BugReportPhotoAttachment(data: data, fileExtension: prepared.format.fileExtension))
        }
    }

    private func loadCapturedPhoto(_ image: UIImage) async {
        guard store.remainingPhotoSlots > 0 else { return }
        isLoadingPhotos = true
        defer { isLoadingPhotos = false }
        let preparer = ImagePreparer()
        guard let prepared = try? await preparer.prepare(CameraImageSelection(image: image)) else { return }
        defer { try? prepared.remove() }
        guard let data = try? Data(contentsOf: prepared.fileURL), !data.isEmpty else { return }
        store.appendPhoto(BugReportPhotoAttachment(data: data, fileExtension: prepared.format.fileExtension))
    }

    private func loadPastedAttachments(_ attachments: [ClipboardAttachment]) async {
        guard !attachments.isEmpty, store.remainingPhotoSlots > 0 else { return }
        isLoadingPhotos = true
        defer { isLoadingPhotos = false }
        let preparer = ImagePreparer()
        for attachment in attachments {
            guard store.remainingPhotoSlots > 0 else { break }
            guard case .image(let selection) = attachment else { continue }
            guard let prepared = try? await preparer.prepare(selection) else { continue }
            defer { try? prepared.remove() }
            guard let data = try? Data(contentsOf: prepared.fileURL), !data.isEmpty else { continue }
            store.appendPhoto(BugReportPhotoAttachment(data: data, fileExtension: prepared.format.fileExtension))
        }
    }

    private func agentOptionLabel(_ agent: ConsoleAgent) -> String {
        let title = AgentTerminalView.displayTitle(for: agent)
        let status = agent.agent.status.displayTitle
        var parts: [String] = []
        if let ws = agent.workspaceLabel, !ws.isEmpty, ws.caseInsensitiveCompare(title) != .orderedSame {
            parts.append(ws)
        }
        parts.append(title)
        if let status {
            parts.append("(\(status))")
        }
        return parts.joined(separator: " · ")
    }

    private func completedAgentID(_ result: BugReportResult) -> ConsoleAgent.ID? {
        switch result.delivery {
        case .sent(let id), .sentUncertain(let id), .stagedInComposer(let id, _):
            return id
        case .savedFilesOnly:
            return nil
        }
    }

    private func completionHeadline(_ result: BugReportResult) -> String {
        switch result.delivery {
        case .sent:
            String(localized: "Bug Report Sent")
        case .sentUncertain:
            String(localized: "Bug Report Uploaded")
        case .stagedInComposer:
            String(localized: "Staged in Composer")
        case .savedFilesOnly:
            String(localized: "Bug Report Saved")
        }
    }

    private func completionIcon(_ result: BugReportResult) -> String {
        switch result.delivery {
        case .sent, .savedFilesOnly: "checkmark.circle.fill"
        case .sentUncertain, .stagedInComposer: "exclamationmark.circle.fill"
        }
    }

    private func completionTint(_ result: BugReportResult) -> Color {
        switch result.delivery {
        case .sent, .savedFilesOnly: .green
        case .sentUncertain, .stagedInComposer: .orange
        }
    }

    private func completionDetail(_ result: BugReportResult) -> String {
        switch result.delivery {
        case .sent:
            String(localized: "Uploaded to \(result.hostName) and sent directly to the session.")
        case .sentUncertain:
            String(localized: "Uploaded to \(result.hostName). The prompt left the device, but the Host did not confirm receipt.")
        case .stagedInComposer(_, let reason):
            String(localized: "Uploaded to \(result.hostName). Direct send was held (\(reason)), so the prompt was staged in the Agent's Composer.")
        case .savedFilesOnly:
            String(localized: "Saved the screenshot, full app state, and recent logs on \(result.hostName).")
        }
    }
}

/// Presents `BugReportSheet` from an Agent's detail surface (Chat or Terminal).
struct BugReportSheetPresenter: ViewModifier {
    @Binding var request: BugReportRequest?
    let console: ConsoleStore
    let hosts: [Host]
    let onOpenAgent: (ConsoleAgent.ID) -> Void

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    func body(content: Content) -> some View {
        content.sheet(item: $request) { request in
            let connected = Set(
                hosts.map(\.id).filter {
                    console.hostStatuses[$0] == .connected && !console.hostsAwaitingSnapshot.contains($0)
                })
            ConsoleSheetContent(ConsoleSheetPresentation(horizontalSizeClass: horizontalSizeClass)) { presentation in
                BugReportSheet(
                    store: console.makeBugReportStore(request: request, hosts: hosts),
                    hosts: hosts,
                    connectedHostIDs: connected,
                    onOpenAgent: onOpenAgent
                )
                .modifier(ConsoleSheetPresentationModifier(presentation: presentation))
            }
        }
    }
}

/// Multiline note editor for `BugReportSheet` that accepts pasted clipboard
/// images directly via Paste / ⌘V in addition to normal text input.
private struct BugReportNoteField: UIViewRepresentable {
    let placeholder: String
    @Binding var text: String
    @Binding var isFocused: Bool
    let isDisabled: Bool
    let onPasteImages: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> BugReportNoteUITextView {
        let view = BugReportNoteUITextView()
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textColor = .label
        view.textContainerInset = UIEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
        view.textContainer.lineFragmentPadding = 0
        view.isScrollEnabled = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.placeholderText = placeholder
        view.text = text
        view.isEditable = !isDisabled
        view.onPasteImages = onPasteImages
        view.accessibilityIdentifier = "bugReport.note"
        return view
    }

    func updateUIView(_ view: BugReportNoteUITextView, context: Context) {
        context.coordinator.parent = self
        view.placeholderText = placeholder
        view.isEditable = !isDisabled
        view.onPasteImages = onPasteImages
        if view.text != text {
            view.text = text
            view.updatePlaceholderVisibility()
            view.invalidateIntrinsicContentSize()
        }
        if isFocused, !isDisabled, view.window != nil, !view.isFirstResponder {
            DispatchQueue.main.async {
                if self.isFocused, !self.isDisabled, view.window != nil, !view.isFirstResponder {
                    _ = view.becomeFirstResponder()
                }
            }
        } else if (!isFocused || isDisabled), view.isFirstResponder {
            view.resignFirstResponder()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: BugReportNoteUITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? uiView.bounds.width
        guard width > 0 else { return nil }
        let lineHeight = (uiView.font ?? .preferredFont(forTextStyle: .body)).lineHeight
        let minHeight = ceil(lineHeight * 3 + uiView.textContainerInset.top + uiView.textContainerInset.bottom)
        let maxHeight = ceil(lineHeight * 10 + uiView.textContainerInset.top + uiView.textContainerInset.bottom)
        let measured = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let shouldScroll = measured > maxHeight + 1
        if uiView.isScrollEnabled != shouldScroll {
            uiView.isScrollEnabled = shouldScroll
        }
        return CGSize(width: width, height: min(max(measured, minHeight), maxHeight))
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: BugReportNoteField

        init(parent: BugReportNoteField) {
            self.parent = parent
        }

        func textViewDidChange(_ textView: UITextView) {
            if let noteView = textView as? BugReportNoteUITextView {
                noteView.updatePlaceholderVisibility()
            }
            if parent.text != textView.text {
                parent.text = textView.text ?? ""
            }
            textView.invalidateIntrinsicContentSize()
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            if !parent.isFocused {
                parent.isFocused = true
            }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            if parent.isFocused {
                parent.isFocused = false
            }
        }
    }
}

private final class BugReportNoteUITextView: UITextView {
    var onPasteImages: (() -> Void)?
    private let placeholderLabel = UILabel()

    var placeholderText: String? {
        didSet {
            placeholderLabel.text = placeholderText
            updatePlaceholderVisibility()
        }
    }

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        placeholderLabel.textColor = .placeholderText
        placeholderLabel.font = .preferredFont(forTextStyle: .body)
        placeholderLabel.adjustsFontForContentSizeCategory = true
        placeholderLabel.numberOfLines = 0
        placeholderLabel.isUserInteractionEnabled = false
        addSubview(placeholderLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let inset = textContainerInset
        let width = max(0, bounds.width - inset.left - inset.right)
        let size = placeholderLabel.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        placeholderLabel.frame = CGRect(x: inset.left, y: inset.top, width: width, height: size.height)
    }

    func updatePlaceholderVisibility() {
        placeholderLabel.isHidden = !(text ?? "").isEmpty
    }

    private var pastesImage: Bool {
        guard onPasteImages != nil else { return false }
        let board = UIPasteboard.general
        return board.hasImages && !board.hasStrings
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(UIResponderStandardEditActions.paste(_:)), pastesImage {
            return true
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        if pastesImage, let onPasteImages {
            onPasteImages()
            return
        }
        super.paste(sender)
    }
}
