import Foundation
import NetworkExtension

public enum NEHelper {
  private static var appBundleId: String {
    let bundleId = Bundle.main.bundleIdentifier!
    for suffix in [".NECore", ".Widget"] where bundleId.hasSuffix(suffix) {
      return String(bundleId.dropLast(suffix.count))
    }
    return bundleId
  }

  public static var appGroupDirectory: URL? { AppGroupLocation.directory }
  public static var controlKind: String { "\(appBundleId).Widget" }
  public static var providerBundleIdentifier: String {
    "\(appBundleId).NECore"
  }
  // Files rather than group defaults: cfprefsd may not hand a write from one
  // process to another, and an extension started alone has nothing else.
  public static var sharedStateURL: URL? { appGroupFile("shared_state.json") }
  public static var runTimeURL: URL? { appGroupFile("run_time") }

  private static func appGroupFile(_ name: String) -> URL? {
    let base = appGroupDirectory
    if let base {
      try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
      return base.appendingPathComponent(name)
    }
    return nil
  }

  /// Set by the app, so an intent it runs reaches the tunnel's one owner there
  /// instead of racing it through the preferences.
  @MainActor
  public static var actionHandler: ((VPNAction) async -> Bool)?

  @MainActor
  public static func loadManager() async throws -> NETunnelProviderManager? {
    let managers = try await NETunnelProviderManager.loadAllFromPreferences()
    if let managed = managers.first(where: isManagedManager) {
      return managed
    }
    // The first run has no preferences to load: they are written when the
    // tunnel starts.
    let proto = NETunnelProviderProtocol()
    proto.providerBundleIdentifier = providerBundleIdentifier
    proto.serverAddress = "FlClash"
    proto.disconnectOnSleep = false
    let manager = NETunnelProviderManager()
    manager.protocolConfiguration = proto
    manager.localizedDescription = "FlClash"
    manager.isEnabled = true
    return manager
  }

  public static func isRunning(_ status: NEVPNStatus) -> Bool {
    [.connecting, .connected, .reasserting].contains(status)
  }

  @MainActor
  @discardableResult
  public static func start() async throws -> Bool {
    if let actionHandler {
      return await actionHandler(.start)
    }
    return try await startWithPreferenceRetry(initialManager: nil)
  }

  @MainActor
  private static func startWithPreferenceRetry(
    initialManager: NETunnelProviderManager?
  ) async throws -> Bool {
    var manager = initialManager
    var allowPreferenceRetry = true
    while true {
      if manager == nil {
        manager = try await loadManager()
      }
      guard let currentManager = manager else {
        return false
      }
      do {
        return try await start(manager: currentManager)
      } catch {
        guard allowPreferenceRetry,
          isRetryablePreferenceError(error)
        else {
          throw error
        }
        allowPreferenceRetry = false
        manager = nil
      }
    }
  }

  @MainActor
  @discardableResult
  public static func stop() async throws -> Bool {
    if let actionHandler {
      return await actionHandler(.stop)
    }
    guard let manager = try await loadManager() else {
      return false
    }
    stop(manager: manager)
    return true
  }

  @MainActor
  public static func toggle() async throws {
    if let actionHandler {
      _ = await actionHandler(.toggle)
      return
    }
    guard let manager = try await loadManager() else {
      return
    }
    if isRunning(manager.connection.status) {
      stop(manager: manager)
    } else {
      _ = try await startWithPreferenceRetry(initialManager: manager)
    }
  }

  @MainActor
  public static func setRunning(_ running: Bool) async throws {
    if running {
      _ = try await start()
    } else {
      _ = try await stop()
    }
  }

  @MainActor
  private static func start(
    manager: NETunnelProviderManager
  ) async throws -> Bool {
    var status = manager.connection.status
    if status == .disconnecting {
      status = try await waitForStableStatus(manager: manager)
    }
    if isRunning(status) {
      return true
    }

    manager.isEnabled = true
    (manager.protocolConfiguration as? NETunnelProviderProtocol)?.disconnectOnSleep = false
    try await manager.saveToPreferences()
    try await manager.loadFromPreferences()

    status = manager.connection.status
    if status == .disconnecting {
      status = try await waitForStableStatus(manager: manager)
    }
    if isRunning(status) {
      return true
    }
    var startOptions: [String: NSObject] = [:]
    if let url = sharedStateURL,
       let str = try? String(contentsOf: url, encoding: .utf8) {
      startOptions["sharedState"] = str as NSString
    }
    if let proto = manager.protocolConfiguration as? NETunnelProviderProtocol {
      var config = proto.providerConfiguration ?? [:]
      if let url = sharedStateURL,
         let str = try? String(contentsOf: url, encoding: .utf8) {
        config["sharedState"] = str
      }
      proto.providerConfiguration = config
    }
    try manager.connection.startVPNTunnel(options: startOptions.isEmpty ? nil : startOptions)
    return true
  }

  @MainActor
  private static func stop(manager: NETunnelProviderManager) {
    guard isRunning(manager.connection.status) else {
      return
    }
    manager.connection.stopVPNTunnel()
  }

  @MainActor
  private static func waitForStableStatus(
    manager: NETunnelProviderManager
  ) async throws -> NEVPNStatus {
    let deadline = Date().addingTimeInterval(5)
    var status = manager.connection.status
    while status == .disconnecting && Date() < deadline {
      try await Task.sleep(nanoseconds: 100_000_000)
      status = manager.connection.status
    }
    guard status != .disconnecting else {
      throw NEHelperError.transitionTimedOut
    }
    return status
  }

  private static func isManagedManager(
    _ manager: NETunnelProviderManager
  ) -> Bool {
    guard
      let proto = manager.protocolConfiguration
        as? NETunnelProviderProtocol
    else {
      return false
    }
    return proto.providerBundleIdentifier == providerBundleIdentifier
  }

  private static func isRetryablePreferenceError(_ error: Error) -> Bool {
    let error = error as NSError
    guard error.domain == NEVPNErrorDomain,
      let code = NEVPNError.Code(rawValue: error.code)
    else {
      return false
    }
    switch code {
    case .configurationInvalid, .configurationStale:
      return true
    default:
      return false
    }
  }
}

public enum VPNAction: String, Sendable {
  case start
  case stop
  case toggle
}

private enum NEHelperError: LocalizedError {
  case transitionTimedOut

  var errorDescription: String? {
    "Network Extension transition timed out"
  }
}
