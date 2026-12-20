import HeelerOverlayNative

// Keeps the @_cdecl("heeler_overlay_install_runtime") entry point rooted inside
// HeelerOverlayRuntime.framework so dead-code stripping cannot drop it.
public enum HeelerOverlayRuntimeAnchor {
    public static func install() {
        heeler_overlay_install_runtime()
    }
}
