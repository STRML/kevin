import Foundation
import HeelerOverlay

/// Concrete `OverlayNodeFactory` living inside the lazily `dlopen`'d
/// `HeelerOverlayRuntime.framework`.
struct LiveOverlayNodeFactory: OverlayNodeFactory {
    func tailscale(_ configuration: TailscaleConfiguration) -> any OverlayNode {
        TailscaleNode(configuration: configuration)
    }

    func zerotier(
        _ configuration: ZeroTierConfiguration,
        identityGenerated: @escaping @Sendable (Data) -> Void
    ) -> any OverlayNode {
        ZeroTierNetworkNode(configuration: configuration, identityGenerated: identityGenerated)
    }

    func easytier(_ configuration: EasyTierConfiguration) -> any OverlayNode {
        EasyTierNode(configuration: configuration)
    }

    func tailcat(_ configuration: TailcatConfiguration) -> any OverlayNode {
        TailcatNode(configuration: configuration)
    }

    func generateZeroTierIdentity() throws -> Data {
        try ZeroTierRuntime.generateIdentity()
    }

    func tailcatAddressInfo(_ address: String) -> TailcatAddressInfo? {
        LiveTailcatNative.addressInfo(address)
    }
}

/// Entry point resolved by `OverlayRuntimeLoader` via `dlsym` after `dlopen`.
@_cdecl("heeler_overlay_install_runtime")
public func heeler_overlay_install_runtime() {
    OverlayRuntimeLoader.register(LiveOverlayNodeFactory())
}
