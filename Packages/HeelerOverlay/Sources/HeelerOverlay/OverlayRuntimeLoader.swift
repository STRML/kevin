import Darwin
import Foundation
import Synchronization

/// Implemented by the dynamically loaded `HeelerOverlayRuntime.framework`
/// (`HeelerOverlayNative`) so the Go (`CTailscale`), Rust (`CEasyTier`), and
/// C++ (`CZeroTier`) runtimes never initialize at app launch unless the user
/// actually configures or dials an overlay network.
public protocol OverlayNodeFactory: Sendable {
    func tailscale(_ configuration: TailscaleConfiguration) -> any OverlayNode
    func zerotier(
        _ configuration: ZeroTierConfiguration,
        identityGenerated: @escaping @Sendable (Data) -> Void
    ) -> any OverlayNode
    func easytier(_ configuration: EasyTierConfiguration) -> any OverlayNode
    func tailcat(_ configuration: TailcatConfiguration) -> any OverlayNode
    func generateZeroTierIdentity() throws -> Data
    func tailcatAddressInfo(_ address: String) -> TailcatAddressInfo?
}

/// Lazily loads `HeelerOverlayRuntime.framework` on first overlay use via
/// `dlopen`, keeping `Kevin`'s launch path free of Go threads, the 32 MB Go
/// FIPS DRBG BSS buffer, and ZeroTier C++ static constructors.
public enum OverlayRuntimeLoader {
    public static let frameworkName = "HeelerOverlayRuntime"
    public static let installSymbolName = "heeler_overlay_install_runtime"

    private struct State: Sendable {
        var factory: (any OverlayNodeFactory)?
        var loadError: String?
        var attemptedFrameworkLoad = false
    }

    private static let state = Mutex(State())
    private static let loadLock = NSLock()

    /// Returns whether a runtime factory has already been registered or loaded.
    public static var isLoaded: Bool {
        state.withLock { $0.factory != nil }
    }

    /// Last `dlopen` / `dlsym` failure message, if dynamic loading failed.
    public static var lastLoadError: String? {
        state.withLock { $0.loadError }
    }

    /// Registers a concrete factory. Called once by `heeler_overlay_install_runtime`
    /// inside `HeelerOverlayRuntime.framework` (or by tests).
    public static func register(_ factory: any OverlayNodeFactory) {
        state.withLock {
            $0.factory = factory
            $0.loadError = nil
        }
    }

    /// Returns the registered factory, lazily `dlopen`ing the embedded
    /// `HeelerOverlayRuntime.framework` at most once. Serialized so concurrent
    /// first callers wait for the single `dlopen` to finish instead of racing.
    public static func factory() -> Result<any OverlayNodeFactory, OverlayError> {
        if let factory = state.withLock({ $0.factory }) {
            return .success(factory)
        }
        loadLock.lock()
        defer { loadLock.unlock() }

        if let factory = state.withLock({ $0.factory }) {
            return .success(factory)
        }
        if let priorError = state.withLock({ $0.loadError }) {
            return .failure(.startFailed(priorError))
        }
        let alreadyAttempted = state.withLock { current -> Bool in
            if current.attemptedFrameworkLoad { return true }
            current.attemptedFrameworkLoad = true
            return false
        }
        if alreadyAttempted {
            return .failure(.startFailed("Overlay runtime framework failed to load previously."))
        }

        if let message = loadEmbeddedFramework() {
            state.withLock { $0.loadError = message }
            return .failure(.startFailed(message))
        }
        if let loaded = state.withLock({ $0.factory }) {
            return .success(loaded)
        }
        let message = "Overlay runtime framework loaded without registering a factory."
        state.withLock { $0.loadError = message }
        return .failure(.startFailed(message))
    }

    /// Resolves and opens `Frameworks/HeelerOverlayRuntime.framework/HeelerOverlayRuntime`.
    /// Returns an error message on failure, or `nil` on success.
    private static func loadEmbeddedFramework() -> String? {
        guard let frameworksURL = Bundle.main.privateFrameworksURL else {
            return "App bundle does not expose a private Frameworks directory."
        }
        let binaryURL = frameworksURL
            .appendingPathComponent("\(frameworkName).framework", isDirectory: true)
            .appendingPathComponent(frameworkName, isDirectory: false)
        guard FileManager.default.fileExists(atPath: binaryURL.path) else {
            return "Overlay runtime framework is not present at \(binaryURL.lastPathComponent)."
        }
        guard let handle = dlopen(binaryURL.path, RTLD_NOW | RTLD_LOCAL) else {
            let reason = dlerror().map { String(cString: $0) } ?? "unknown dlopen error"
            return "Failed to load \(frameworkName): \(reason)"
        }
        guard let symbol = dlsym(handle, installSymbolName) else {
            let reason = dlerror().map { String(cString: $0) } ?? "missing symbol \(installSymbolName)"
            return "Failed to initialize \(frameworkName): \(reason)"
        }
        typealias InstallFn = @convention(c) () -> Void
        let install = unsafeBitCast(symbol, to: InstallFn.self)
        install()
        return nil
    }

    /// Resets loader state for isolated unit tests. Never call in production.
    static func resetForTesting(factory: (any OverlayNodeFactory)? = nil, attemptedLoad: Bool = false) {
        state.withLock {
            $0.factory = factory
            $0.loadError = nil
            $0.attemptedFrameworkLoad = attemptedLoad
        }
    }
}

/// Fail-closed placeholder returned when `HeelerOverlayRuntime.framework`
/// could not be loaded dynamically.
actor UnavailableOverlayNode: OverlayNode {
    nonisolated let kind: OverlayKind
    private let message: String

    init(kind: OverlayKind, message: String) {
        self.kind = kind
        self.message = message
    }

    func start(timeout: Duration) async throws {
        throw OverlayError.startFailed(message)
    }

    func stop() async {}

    func status() async -> OverlayNodeStatus {
        .failed(message)
    }

    func details() async -> OverlayNodeDetails {
        OverlayNodeDetails()
    }

    func logout(timeout: Duration) async throws {
        throw OverlayError.startFailed(message)
    }

    func diagnostics() async -> OverlayDiagnostics {
        OverlayDiagnostics()
    }

    func dial(host: String, port: UInt16, timeout: Duration) async throws -> OverlayDialedStream {
        throw OverlayError.startFailed(message)
    }
}
