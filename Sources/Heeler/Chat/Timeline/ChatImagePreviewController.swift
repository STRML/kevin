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
    private var lastViewportSize = CGSize.zero
    private var needsImageFit = true
    private(set) var loadedData: Data?
    private(set) var isLoaded = false
    /// Whether the image is currently zoomed past the 1.02x threshold.
    var isZoomed: Bool { scroll.zoomScale > 1.02 }
    /// When true (hosted inside a swipeable gallery), an aborted swipe keeps
    /// the in-flight load alive instead of cancelling and re-fetching over SSH.
    var keepsLoadAliveOnDisappear = false
    /// Notified when `isLoaded` changes so a hosting gallery updates its toolbar.
    var onLoadStateChange: ((Bool) -> Void)?
    /// Notified when zoom state crosses the 1.02x threshold so a hosting gallery
    /// can lock horizontal paging and sheet dismissal while panning a zoomed image.
    var onZoomStateChange: ((Bool) -> Void)?
    /// Notified when the Save button checkmark should show or reset inside a gallery.
    var onSaveFeedbackChange: ((Bool) -> Void)?

    /// Exposed for regression tests verifying zoom persistence across layout updates.
    var zoomScaleForTesting: CGFloat { scroll.zoomScale }
    func setZoomScaleForTesting(_ scale: CGFloat) {
        scroll.setZoomScale(scale, animated: false)
        scrollViewDidZoom(scroll)
    }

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
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 8
        scroll.bouncesZoom = true
        scroll.decelerationRate = .fast
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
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
        if !isLoaded, loadTask == nil { startLoading() }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if !isLoaded, loadTask == nil { startLoading() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if !keepsLoadAliveOnDisappear {
            cancelPendingWork()
        }
    }

    func cancelPendingWork() {
        loadTask?.cancel()
        loadTask = nil
        saveTask?.cancel()
        saveTask = nil
        feedbackTask?.cancel()
        feedbackTask = nil
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let viewport = view.bounds
        if abs(scroll.frame.minX - viewport.minX) > 0.5
            || abs(scroll.frame.minY - viewport.minY) > 0.5
            || abs(scroll.frame.width - viewport.width) > 0.5
            || abs(scroll.frame.height - viewport.height) > 0.5
        {
            scroll.frame = viewport
        }
        spinner.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        let textSize = message.sizeThatFits(CGSize(width: max(0, view.bounds.width - 40), height: .greatestFiniteMagnitude))
        message.frame = CGRect(x: 20, y: max(20, view.bounds.midY - textSize.height / 2 - 22),
                               width: max(0, view.bounds.width - 40), height: textSize.height)
        retry.frame = CGRect(x: 20, y: message.frame.maxY + 8, width: max(0, view.bounds.width - 40), height: 44)

        guard viewport.width > 0, viewport.height > 0 else { return }
        let isGesturing = scroll.isZooming || scroll.isTracking || scroll.isDragging || scroll.isDecelerating
        let viewportChanged = abs(viewport.width - lastViewportSize.width) > 2
            || abs(viewport.height - lastViewportSize.height) > 2

        if needsImageFit {
            lastViewportSize = viewport.size
            needsImageFit = false
            fitImageToViewport(resettingZoom: true)
        } else if viewportChanged, !isGesturing {
            let previousScale = scroll.zoomScale
            lastViewportSize = viewport.size
            fitImageToViewport(resettingZoom: previousScale <= 1.02)
            if previousScale > 1.02 {
                scroll.zoomScale = min(scroll.maximumZoomScale, previousScale)
                updateContentInsetForCentering()
            }
        } else if !isGesturing {
            // Safe-area or parent SwiftUI updates must never disturb an active zoom or pan.
            updateContentInsetForCentering()
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        updateContentInsetForCentering()
        updateSheetDismissLock()
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        updateContentInsetForCentering()
        updateSheetDismissLock()
    }

    private func fitImageToViewport(resettingZoom: Bool) {
        let safeSize = view.safeAreaLayoutGuide.layoutFrame.size
        let fitBounds = (safeSize.width > 1 && safeSize.height > 1) ? safeSize : scroll.bounds.size
        guard fitBounds.width > 0, fitBounds.height > 0 else { return }

        let fittedSize: CGSize
        if let image = imageView.image, image.size.width > 0, image.size.height > 0 {
            let scale = min(fitBounds.width / image.size.width, fitBounds.height / image.size.height)
            fittedSize = CGSize(
                width: max(1, (image.size.width * scale).rounded(.down)),
                height: max(1, (image.size.height * scale).rounded(.down)))
        } else {
            fittedSize = fitBounds
        }

        if resettingZoom || scroll.zoomScale != 1 {
            scroll.zoomScale = 1
        }
        imageView.transform = .identity
        imageView.frame = CGRect(origin: .zero, size: fittedSize)
        scroll.contentSize = fittedSize
        updateContentInsetForCentering()
        if resettingZoom {
            scroll.contentOffset = CGPoint(x: -scroll.contentInset.left, y: -scroll.contentInset.top)
        }
        updateSheetDismissLock()
    }

    private func updateContentInsetForCentering() {
        let boundsSize = scroll.bounds.size
        guard boundsSize.width > 0, boundsSize.height > 0 else { return }
        let contentSize = imageView.frame.size
        let horizontal = max(0, (boundsSize.width - contentSize.width) * 0.5)
        let vertical = max(0, (boundsSize.height - contentSize.height) * 0.5)
        let next = UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
        if abs(scroll.contentInset.top - next.top) > 0.5
            || abs(scroll.contentInset.left - next.left) > 0.5
            || abs(scroll.contentInset.bottom - next.bottom) > 0.5
            || abs(scroll.contentInset.right - next.right) > 0.5
        {
            scroll.contentInset = next
        }
    }

    private func updateSheetDismissLock() {
        let zoomed = scroll.zoomScale > 1.02
        isModalInPresentation = zoomed
        navigationController?.isModalInPresentation = zoomed
        onZoomStateChange?(zoomed)
    }

    @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
        guard isLoaded || imageView.image != nil else { return }
        if scroll.zoomScale > 1.02 {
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

    /// Begins fetching and decoding this image before its view is shown (used
    /// by `ChatImageGalleryController` so swiping to the next image is instant
    /// over high-latency cellular links). No-op if already loaded or in flight.
    func prefetch() {
        guard !isLoaded, loadTask == nil else { return }
        startLoading()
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
                needsImageFit = true
                updateActionButtons(enabled: true)
                spinner.stopAnimating()
                loadTask = nil
                if isViewLoaded { view.setNeedsLayout() }
            } catch {
                guard !Task.isCancelled, let self else { return }
                spinner.stopAnimating()
                loadedData = nil
                updateActionButtons(enabled: false)
                imageView.image = nil
                message.text = error.localizedDescription
                retry.isHidden = false
                loadTask = nil
                if isViewLoaded { view.setNeedsLayout() }
            }
        }
    }

    private func updateActionButtons(enabled: Bool) {
        shareBarButton?.isEnabled = enabled
        saveBarButton?.isEnabled = enabled
        onLoadStateChange?(enabled)
    }

    func performShare(from anchor: UIBarButtonItem? = nil) {
        shareLoadedImage(anchor: anchor)
    }

    func performSave() {
        saveLoadedImage()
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

    private func shareLoadedImage(anchor: UIBarButtonItem? = nil) {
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
        sheet.popoverPresentationController?.barButtonItem = anchor ?? shareBarButton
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
        onSaveFeedbackChange?(true)
        feedbackTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            self?.saveBarButton?.image = UIImage(systemName: "arrow.down.to.line")
            self?.onSaveFeedbackChange?(false)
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
        navigation.sheetPresentationController?.prefersScrollingExpandsWhenScrolledToEdge = false
        presenter.present(navigation, animated: true)
    }
}

/// Horizontal swipeable gallery hosting `ChatImagePreviewController` pages so
/// tapping one image in a message with several lets the user swipe through all
/// of them without closing and reopening the sheet.
@MainActor
final class ChatImageGalleryController: UIViewController, UIPageViewControllerDataSource,
    UIPageViewControllerDelegate, UICollectionViewDataSource, UICollectionViewDelegate
{
    struct Item: Equatable, Sendable {
        let path: String
        let title: String?
    }

    static let thumbnailThreshold = 12
    private static let pageControlInset: CGFloat = 44
    private static let thumbnailStripHeight: CGFloat = 56
    private static let thumbnailStripInset: CGFloat = 68

    let items: [Item]
    private(set) var currentIndex: Int
    private let loadImage: ChatImagePreviewController.Loader
    private let decodeImage: ChatImagePreviewController.Decoder
    private let placeholderProvider: (String) -> UIImage?
    private let onDone: (() -> Void)?
    private let pager: UIPageViewController
    private(set) var pages: [Int: ChatImagePreviewController] = [:]
    private let titleLabel = UILabel()
    private let counterLabel = UILabel()
    private let pageControl = UIPageControl()
    private lazy var thumbnailStrip: UICollectionView = {
        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.itemSize = CGSize(width: 44, height: 44)
        layout.minimumInteritemSpacing = 6
        layout.minimumLineSpacing = 6
        layout.sectionInset = UIEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        let view = UICollectionView(frame: .zero, collectionViewLayout: layout)
        view.backgroundColor = .secondarySystemBackground.withAlphaComponent(0.85)
        view.layer.cornerRadius = 12
        view.layer.cornerCurve = .continuous
        view.showsHorizontalScrollIndicator = false
        view.dataSource = self
        view.delegate = self
        view.register(ThumbnailCell.self, forCellWithReuseIdentifier: ThumbnailCell.reuseID)
        view.accessibilityIdentifier = "chat.image-gallery.thumbnails"
        return view
    }()
    private var shareBarButton: UIBarButtonItem?
    private var saveBarButton: UIBarButtonItem?

    private var usesThumbnailStrip: Bool { items.count > Self.thumbnailThreshold }

    override var canBecomeFirstResponder: Bool { true }

    override var keyCommands: [UIKeyCommand]? {
        let prev = UIKeyCommand(
            title: String(localized: "Previous Image"),
            action: #selector(handlePreviousKey),
            input: UIKeyCommand.inputLeftArrow,
            modifierFlags: [])
        let next = UIKeyCommand(
            title: String(localized: "Next Image"),
            action: #selector(handleNextKey),
            input: UIKeyCommand.inputRightArrow,
            modifierFlags: [])
        let close = UIKeyCommand(
            title: String(localized: "Close"),
            action: #selector(handleCloseKey),
            input: UIKeyCommand.inputEscape,
            modifierFlags: [])
        prev.wantsPriorityOverSystemBehavior = true
        next.wantsPriorityOverSystemBehavior = true
        close.wantsPriorityOverSystemBehavior = true
        return [prev, next, close]
    }

    /// Filters a message's media references down to deduplicated still images,
    /// preserving order, and resolves the initial index for `tappedPath`.
    static func galleryItems(
        from references: [ChatImageLink.Reference],
        tappedPath: String
    ) -> (items: [Item], initialIndex: Int)? {
        var seen: Set<String> = []
        var items: [Item] = []
        for ref in references where ref.mediaKind == .image && seen.insert(ref.path).inserted {
            items.append(Item(path: ref.path, title: ref.title))
        }
        guard items.count > 1, let index = items.firstIndex(where: { $0.path == tappedPath }) else {
            return nil
        }
        return (items, index)
    }

    init(
        items: [Item],
        initialIndex: Int,
        placeholderProvider: @escaping (String) -> UIImage? = { _ in nil },
        onDone: (() -> Void)? = nil,
        decodeImage: @escaping ChatImagePreviewController.Decoder = ChatImagePreviewController.stillImage,
        loadImage: @escaping ChatImagePreviewController.Loader
    ) {
        self.items = items
        self.currentIndex = max(0, min(items.count - 1, initialIndex))
        self.placeholderProvider = placeholderProvider
        self.onDone = onDone
        self.decodeImage = decodeImage
        self.loadImage = loadImage
        self.pager = UIPageViewController(
            transitionStyle: .scroll,
            navigationOrientation: .horizontal,
            options: [.interPageSpacing: CGFloat(16)])
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        view.accessibilityIdentifier = "chat.image-gallery"

        pager.dataSource = self
        pager.delegate = self
        addChild(pager)
        pager.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pager.view)
        NSLayoutConstraint.activate([
            pager.view.topAnchor.constraint(equalTo: view.topAnchor),
            pager.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            pager.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pager.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        pager.didMove(toParent: self)

        pageControl.numberOfPages = items.count
        pageControl.currentPage = currentIndex
        pageControl.hidesForSinglePage = true
        pageControl.isHidden = usesThumbnailStrip
        pageControl.backgroundStyle = .prominent
        pageControl.accessibilityIdentifier = "chat.image-gallery.page-control"
        pageControl.addTarget(self, action: #selector(pageControlChanged), for: .valueChanged)
        pageControl.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pageControl)
        NSLayoutConstraint.activate([
            pageControl.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            pageControl.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -10),
        ])

        if usesThumbnailStrip {
            thumbnailStrip.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(thumbnailStrip)
            NSLayoutConstraint.activate([
                thumbnailStrip.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 12),
                thumbnailStrip.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -12),
                thumbnailStrip.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                thumbnailStrip.heightAnchor.constraint(equalToConstant: Self.thumbnailStripHeight),
                thumbnailStrip.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -24),
                thumbnailStrip.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8),
            ])
        }

        titleLabel.font = .preferredFont(forTextStyle: .subheadline).withTraits(.traitBold)
        titleLabel.textAlignment = .center
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.textColor = .label
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        counterLabel.font = .preferredFont(forTextStyle: .caption2).monospacedDigit()
        counterLabel.textAlignment = .center
        counterLabel.textColor = .secondaryLabel
        counterLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        counterLabel.accessibilityIdentifier = "chat.image-gallery.counter"
        let titleStack = UIStackView(arrangedSubviews: [titleLabel, counterLabel])
        titleStack.axis = .vertical
        titleStack.alignment = .center
        titleStack.spacing = 1
        titleStack.translatesAutoresizingMaskIntoConstraints = false
        let titleContainer = UIView()
        titleContainer.addSubview(titleStack)
        NSLayoutConstraint.activate([
            titleStack.topAnchor.constraint(equalTo: titleContainer.topAnchor),
            titleStack.bottomAnchor.constraint(equalTo: titleContainer.bottomAnchor),
            titleStack.leadingAnchor.constraint(equalTo: titleContainer.leadingAnchor),
            titleStack.trailingAnchor.constraint(equalTo: titleContainer.trailingAnchor),
        ])
        navigationItem.titleView = titleContainer

        let shareItem = UIBarButtonItem(
            image: UIImage(systemName: "square.and.arrow.up"),
            primaryAction: UIAction { [weak self] _ in
                guard let self else { return }
                self.page(at: self.currentIndex)?.performShare(from: self.shareBarButton)
            })
        shareItem.accessibilityLabel = String(localized: "Share Image")
        shareItem.accessibilityIdentifier = "chat.image-preview.share"
        shareItem.isEnabled = false
        shareBarButton = shareItem

        let saveItem = UIBarButtonItem(
            image: UIImage(systemName: "arrow.down.to.line"),
            primaryAction: UIAction { [weak self] _ in
                guard let self else { return }
                self.page(at: self.currentIndex)?.performSave()
            })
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

        if let initial = page(at: currentIndex) {
            pager.setViewControllers([initial], direction: .forward, animated: false)
        }
        updateChrome()
        prefetchNeighbors()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || navigationController?.isBeingDismissed == true {
            for page in pages.values {
                page.cancelPendingWork()
            }
        }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        evictDistantPages(keepingRadius: 0)
    }

    func page(at index: Int) -> ChatImagePreviewController? {
        guard items.indices.contains(index) else { return nil }
        if let existing = pages[index] { return existing }
        let item = items[index]
        let controller = ChatImagePreviewController(
            path: item.path,
            displayTitle: item.title,
            placeholder: placeholderProvider(item.path),
            onDone: onDone,
            decodeImage: decodeImage,
            animatesImages: true,
            loadImage: loadImage)
        controller.keepsLoadAliveOnDisappear = true
        controller.additionalSafeAreaInsets.bottom = usesThumbnailStrip
            ? Self.thumbnailStripInset
            : Self.pageControlInset
        controller.onLoadStateChange = { [weak self] _ in
            guard let self, self.currentIndex == index else { return }
            self.updateChrome()
        }
        controller.onZoomStateChange = { [weak self] zoomed in
            guard let self, self.currentIndex == index else { return }
            self.setPagingLocked(zoomed)
        }
        controller.onSaveFeedbackChange = { [weak self] showingCheckmark in
            guard let self, self.currentIndex == index else { return }
            self.saveBarButton?.image = UIImage(
                systemName: showingCheckmark ? "checkmark" : "arrow.down.to.line")
        }
        pages[index] = controller
        return controller
    }

    func evictDistantPages(keepingRadius radius: Int = 1) {
        let staleKeys = pages.keys.filter { abs($0 - currentIndex) > radius }
        for key in staleKeys {
            pages[key]?.cancelPendingWork()
            pages.removeValue(forKey: key)
        }
    }

    private func setPagingLocked(_ locked: Bool) {
        isModalInPresentation = locked
        navigationController?.isModalInPresentation = locked
        for subview in pager.view.subviews {
            if let scroll = subview as? UIScrollView {
                scroll.isScrollEnabled = !locked
            }
        }
    }

    private func updateChrome() {
        guard items.indices.contains(currentIndex) else { return }
        let item = items[currentIndex]
        titleLabel.text = item.title ?? (item.path as NSString).lastPathComponent
        counterLabel.text = Self.counterText(index: currentIndex, count: items.count)
        title = titleLabel.text
        let activePage = pages[currentIndex]
        let loaded = activePage?.isLoaded ?? false
        shareBarButton?.isEnabled = loaded
        saveBarButton?.isEnabled = loaded
        saveBarButton?.image = UIImage(systemName: "arrow.down.to.line")
        pageControl.currentPage = currentIndex
        if usesThumbnailStrip {
            thumbnailStrip.reloadData()
            thumbnailStrip.scrollToItem(
                at: IndexPath(item: currentIndex, section: 0),
                at: .centeredHorizontally,
                animated: true)
        }
        setPagingLocked(activePage?.isZoomed ?? false)
    }

    static func counterText(index: Int, count: Int) -> String {
        String(localized: "\(index + 1) of \(count)")
    }

    private func prefetchNeighbors() {
        for target in [currentIndex + 1, currentIndex - 1] {
            page(at: target)?.prefetch()
        }
    }

    func navigate(to target: Int, animated: Bool = true) {
        guard items.indices.contains(target), target != currentIndex,
            let controller = page(at: target)
        else { return }
        let direction: UIPageViewController.NavigationDirection = target > currentIndex ? .forward : .reverse
        currentIndex = target
        pager.setViewControllers([controller], direction: direction, animated: animated)
        evictDistantPages()
        updateChrome()
        prefetchNeighbors()
    }

    @objc private func pageControlChanged() {
        navigate(to: pageControl.currentPage, animated: true)
    }

    @objc private func handlePreviousKey() {
        navigate(to: currentIndex - 1, animated: true)
    }

    @objc private func handleNextKey() {
        navigate(to: currentIndex + 1, animated: true)
    }

    @objc private func handleCloseKey() {
        if let onDone {
            onDone()
        } else {
            dismiss(animated: true)
        }
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        items.count
    }

    func collectionView(
        _ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath
    ) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: ThumbnailCell.reuseID, for: indexPath)
        if let thumb = cell as? ThumbnailCell, items.indices.contains(indexPath.item) {
            let item = items[indexPath.item]
            thumb.configure(
                image: placeholderProvider(item.path),
                isSelected: indexPath.item == currentIndex)
        }
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        navigate(to: indexPath.item, animated: true)
    }

    func pageViewController(
        _ pageViewController: UIPageViewController,
        viewControllerBefore viewController: UIViewController
    ) -> UIViewController? {
        guard let index = pages.first(where: { $0.value === viewController })?.key else { return nil }
        return page(at: index - 1)
    }

    func pageViewController(
        _ pageViewController: UIPageViewController,
        viewControllerAfter viewController: UIViewController
    ) -> UIViewController? {
        guard let index = pages.first(where: { $0.value === viewController })?.key else { return nil }
        return page(at: index + 1)
    }

    func pageViewController(
        _ pageViewController: UIPageViewController,
        didFinishAnimating finished: Bool,
        previousViewControllers: [UIViewController],
        transitionCompleted completed: Bool
    ) {
        guard completed,
            let current = pageViewController.viewControllers?.first,
            let index = pages.first(where: { $0.value === current })?.key
        else { return }
        currentIndex = index
        evictDistantPages()
        updateChrome()
        prefetchNeighbors()
    }

    func present(from presenter: UIViewController) {
        let navigation = UINavigationController(rootViewController: self)
        navigation.modalPresentationStyle = .pageSheet
        navigation.sheetPresentationController?.detents = [.large()]
        navigation.sheetPresentationController?.prefersScrollingExpandsWhenScrolledToEdge = false
        presenter.present(navigation, animated: true)
    }

    private final class ThumbnailCell: UICollectionViewCell {
        static let reuseID = "ChatImageGalleryThumbnailCell"
        private let imageView = UIImageView()

        override init(frame: CGRect) {
            super.init(frame: frame)
            contentView.layer.cornerRadius = 6
            contentView.layer.cornerCurve = .continuous
            contentView.clipsToBounds = true
            contentView.backgroundColor = .tertiarySystemFill
            imageView.contentMode = .scaleAspectFill
            imageView.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(imageView)
            NSLayoutConstraint.activate([
                imageView.topAnchor.constraint(equalTo: contentView.topAnchor),
                imageView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
                imageView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
                imageView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            ])
        }

        required init?(coder: NSCoder) { nil }

        func configure(image: UIImage?, isSelected: Bool) {
            imageView.image = image
            contentView.layer.borderWidth = isSelected ? 2 : 0
            contentView.layer.borderColor = isSelected ? UIColor.tintColor.cgColor : nil
        }
    }
}

private extension UIFont {
    func withTraits(_ traits: UIFontDescriptor.SymbolicTraits) -> UIFont {
        guard let descriptor = fontDescriptor.withSymbolicTraits(traits) else { return self }
        return UIFont(descriptor: descriptor, size: 0)
    }

    func monospacedDigit() -> UIFont {
        let descriptor = fontDescriptor.addingAttributes([
            .featureSettings: [
                [
                    UIFontDescriptor.FeatureKey.type: kNumberSpacingType,
                    UIFontDescriptor.FeatureKey.selector: kMonospacedNumbersSelector,
                ]
            ]
        ])
        return UIFont(descriptor: descriptor, size: 0)
    }
}
