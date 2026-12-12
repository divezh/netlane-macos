/// The engine: TrustTunnel Client 1.3.0 built from source with our patches (engine/upstream): routing by
/// application (on macOS — by process name, helpers and bundles included) and the kill-switch retention
/// shared with the Windows client. Built by engine/build-engine.sh.
///
/// A file of its own on purpose: CI keys the engine cache on it (with the build script and the patches),
/// so the engine is rebuilt when its version changes and not on every edit of the client code.
public enum EngineSpec {
    public static let version = "1.3.0-netlane.1"
    public static let executableName = "trusttunnel_client"
}
