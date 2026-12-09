import Photos
import UIKit

/// The zoomable sheet a row's thumbnail opens. A long press previews it
/// and becomes the sheet when committed.
@MainActor
final class ChatImagePreviewController: UIViewController, UIScrollViewDelegate {
    typealias Loader = @MainActor (String) async throws -> Data
    /// Turns what was read into the picture to show; a still picture at
    /// most 4,096 pixels on its long edge unless the caller says otherwise.
    typealias Decoder = @Sendable (Data) async throws -> UIImage
    let path: String
    /// The row's thumbnail, shown until the file is read.
    private let placeholder: UIImage?
    private let onDone: (() -> Void)?
    private let loadImage: Loader
    private let decodeImage: Decoder
    /// Whether an animated GIF or PNG plays rather than shows its first
    /// frame.
    private let animatesImages: Bool
    private let scroll = UIScrollView()
    private let imageView = AnimatedImageView()
    private let spinner = UIActivityIndicatorView(style: .large)
    private let message = UILabel()
    private let retry = UIButton(type: .system)
    private var shareBarButton: UIBarButtonItem?
    private var saveBarButton: UIBarButtonItem?
    private var loadTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var feedbackTask: Task<Void, Never>?
    private var lastSize = CGSize.zero
    private(set) var loadedData: Data?
    private(set) var isLoaded = false

    init(
        path: String,
        displayTitle: String? = nil,
        placeholder: UIImage? = nil,
        onDone: (() -> Void)? = nil,
        decodeImage: @escaping Decoder = ChatImagePreviewController.stillImage,
        animatesImages: Bool = false,
        loadImage: @escaping Loader
    ) {
        self.path = path
        self.placeholder = placeholder
        self.onDone = onDone
        self.decodeImage = decodeImage
        self.animatesImages = animatesImages
        self.loadImage = loadImage
        super.init(nibName: nil, bundle: nil)
        title = displayTitle ?? (path as NSString).lastPathComponent
        preferredContentSize = CGSize(width: 340, height: 340)
    }

    required init?(coder: NSCoder) { nil }

    /// A still picture at most 4,096 pixels on its long edge.
    nonisolated static func stillImage(_ data: Data) async throws -> UIImage {
        UIImage(cgImage: try await ChatImagePreviewDecoder.shared.decode(data))
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        view.accessibilityIdentifier = "chat.image-preview"
        scroll.delegate = self
        scroll.maximumZoomScale = 6
        scroll.accessibilityIdentifier = "chat.image-preview.zoom"
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)
        imageView.contentMode = .scaleAspectFit
        imageView.isAccessibilityElement = true
        imageView.accessibilityLabel = title
        scroll.addSubview(imageView)
        view.addSubview(scroll)
        view.addSubview(spinner)
        message.numberOfLines = 0
        message.textAlignment = .center
        message.font = .preferredFont(forTextStyle: .body)
        message.adjustsFontForContentSizeCategory = true
        message.textColor = .secondaryLabel
        message.accessibilityIdentifier = "chat.image-preview.message"
        view.addSubview(message)
        retry.setTitle(String(localized: "Retry"), for: .normal)
        retry.addAction(UIAction { [weak self] _ in self?.startLoading() }, for: .touchUpInside)
        view.addSubview(retry)
        let shareItem = UIBarButtonItem(
            image: UIImage(systemName: "square.and.arrow.up"),
            primaryAction: UIAction { [weak self] _ in self?.shareLoadedImage() })
        shareItem.accessibilityLabel = String(localized: "Share Image")
        shareItem.accessibilityIdentifier = "chat.image-preview.share"
        shareItem.isEnabled = false
        shareBarButton = shareItem

        let saveItem = UIBarButtonItem(
            image: UIImage(systemName: "arrow.down.to.line"),
            primaryAction: UIAction { [weak self] _ in self?.saveLoadedImage() })
        saveItem.accessibilityLabel = String(localized: "Save Image")
        saveItem.accessibilityIdentifier = "chat.image-preview.save"
        saveItem.isEnabled = false
        saveBarButton = saveItem

        navigationItem.leftBarButtonItems = [shareItem, saveItem]
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            systemItem: .done,
            primaryAction: UIAction { [weak self] _ in
                if let onDone = self?.onDone {
                    onDone()
                } else {
                    self?.dismiss(animated: true)
                }
            })
        startLoading()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if !isLoaded, loadTask == nil { startLoading() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        loadTask?.cancel()
        loadTask = nil
        saveTask?.cancel()
        saveTask = nil
        feedbackTask?.cancel()
        feedbackTask = nil
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scroll.frame = view.safeAreaLayoutGuide.layoutFrame
        spinner.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        let textSize = message.sizeThatFits(CGSize(width: max(0, view.bounds.width - 40), height: .greatestFiniteMagnitude))
        message.frame = CGRect(x: 20, y: max(20, view.bounds.midY - textSize.height / 2 - 22),
                               width: max(0, view.bounds.width - 40), height: textSize.height)
        retry.frame = CGRect(x: 20, y: message.frame.maxY + 8, width: max(0, view.bounds.width - 40), height: 44)
        if scroll.bounds.size != lastSize {
            lastSize = scroll.bounds.size
            scroll.zoomScale = 1
            imageView.frame = CGRect(origin: .zero, size: scroll.bounds.size)
            scroll.contentSize = scroll.bounds.size
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
        guard isLoaded || imageView.image != nil else { return }
        if scroll.zoomScale > 1.01 {
            scroll.setZoomScale(1, animated: true)
            return
        }
        let targetScale: CGFloat = 2.5
        let point = recognizer.location(in: imageView)
        let size = CGSize(
            width: scroll.bounds.width / targetScale,
            height: scroll.bounds.height / targetScale)
        let origin = CGPoint(
            x: point.x - size.width / 2,
            y: point.y - size.height / 2)
        scroll.zoom(to: CGRect(origin: origin, size: size), animated: true)
    }

    private func startLoading() {
        loadTask?.cancel()
        message.text = nil
        retry.isHidden = true
        if !isLoaded {
            loadedData = nil
            updateActionButtons(enabled: false)
            imageView.image = placeholder
        }
        spinner.startAnimating()
        loadTask = Task { [weak self, path, loadImage, decodeImage] in
            do {
                let data = try await loadImage(path)
                let decoded = try await decodeImage(data)
                try Task.checkCancellation()
                guard let self else { return }
                loadedData = data
                imageView.image = decoded
                if animatesImages, AnimatedImageView.isAnimated(data) { imageView.animationData = data }
                isLoaded = true
                updateActionButtons(enabled: true)
                spinner.stopAnimating()
                loadTask = nil
                view.setNeedsLayout()
            } catch {
                guard !Task.isCancelled, let self else { return }
                spinner.stopAnimating()
                loadedData = nil
                updateActionButtons(enabled: false)
                imageView.image = nil
                message.text = error.localizedDescription
                retry.isHidden = false
                loadTask = nil
                view.setNeedsLayout()
            }
        }
    }

    private func updateActionButtons(enabled: Bool) {
        shareBarButton?.isEnabled = enabled
        saveBarButton?.isEnabled = enabled
    }

    static func shareFileName(for path: String) -> String {
        let base = (path as NSString).lastPathComponent
        let cleaned = base.replacingOccurrences(of: "/", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != ".", cleaned != ".." else {
            return "image.png"
        }
        return cleaned
    }

    private func writeTemporaryShareFile(for data: Data) -> URL? {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("kevin-share-\(UUID().uuidString)", isDirectory: true)
        let fileURL = directory.appendingPathComponent(Self.shareFileName(for: path))
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
            return fileURL
        } catch {
            try? FileManager.default.removeItem(at: directory)
            return nil
        }
    }

    private func shareLoadedImage() {
        guard let data = loadedData else { return }
        let tempURL = writeTemporaryShareFile(for: data)
        let items: [Any]
        if let tempURL {
            items = [tempURL]
        } else if let image = imageView.image {
            items = [image]
        } else {
            return
        }
        let sheet = UIActivityViewController(activityItems: items, applicationActivities: nil)
        sheet.popoverPresentationController?.barButtonItem = shareBarButton
        if let tempURL {
            let tempDir = tempURL.deletingLastPathComponent()
            sheet.completionWithItemsHandler = { _, _, _, _ in
                try? FileManager.default.removeItem(at: tempDir)
            }
        }
        present(sheet, animated: true)
    }

    private func saveLoadedImage() {
        guard let data = loadedData, saveTask == nil else { return }
        saveBarButton?.isEnabled = false
        saveTask = Task { [weak self] in
            defer {
                self?.saveTask = nil
                self?.saveBarButton?.isEnabled = self?.isLoaded ?? false
            }
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard !Task.isCancelled, let self else { return }
            guard status == .authorized || status == .limited else {
                presentSaveErrorAlert(
                    title: String(localized: "Photos Access Needed"),
                    message: String(
                        localized: "Allow Photos access in Settings to save images directly, or use Share to save to Files."))
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    let request = PHAssetCreationRequest.forAsset()
                    request.addResource(with: .photo, data: data, options: nil)
                }
                guard !Task.isCancelled else { return }
                let haptic = UINotificationFeedbackGenerator()
                haptic.notificationOccurred(.success)
                showSavedCheckmark()
            } catch {
                guard !Task.isCancelled else { return }
                presentSaveErrorAlert(
                    title: String(localized: "Could Not Save Image"),
                    message: error.localizedDescription)
            }
        }
    }

    private func showSavedCheckmark() {
        feedbackTask?.cancel()
        saveBarButton?.image = UIImage(systemName: "checkmark")
        feedbackTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            self?.saveBarButton?.image = UIImage(systemName: "arrow.down.to.line")
        }
    }

    private func presentSaveErrorAlert(title: String, message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Share Instead"), style: .default) { [weak self] _ in
            self?.shareLoadedImage()
        })
        alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .cancel))
        present(alert, animated: true)
    }

    func present(from presenter: UIViewController) {
        let navigation = UINavigationController(rootViewController: self)
        navigation.modalPresentationStyle = .pageSheet
        navigation.sheetPresentationController?.detents = [.large()]
        presenter.present(navigation, animated: true)
    }
}
