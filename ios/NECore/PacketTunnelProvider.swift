import Darwin
import Foundation
import NetworkExtension
import WidgetKit
import os

/// The tunnel is the Core's process: the extension starts the Core in it,
/// listens for the app's JSON-RPC frames on a socket inside the app group, and
/// hands the Core the `utun` descriptor the system gave the tunnel when the
/// app asks it to carry traffic.
final class PacketTunnelProvider: NEPacketTunnelProvider {
  private let sharedStateStore = PacketTunnelSharedStateStore()
  private let networkConfiguration = PacketTunnelNetworkConfiguration()
  private var listening = false
  private var settingsInstalled = false
  private let logger = Logger(
    subsystem: PacketTunnelEnvironment.extensionBundleIdentifier,
    category: "PacketTunnelProvider"
  )

  override func startTunnel(
    options: [String: NSObject]?,
    completionHandler: @escaping (Error?) -> Void
  ) {
    logger.info("startTunnel begin")
    sharedStateStore.clearRunTime()
    PacketTunnelSharedStateStore.inMemorySharedState = nil

    if let jsonString = options?["sharedState"] as? String,
       let data = jsonString.data(using: .utf8),
       let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
      PacketTunnelSharedStateStore.inMemorySharedState = dict
      sharedStateStore.writeSharedState(data)
    } else if let protoConfig = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration,
              let jsonString = protoConfig["sharedState"] as? String,
              let data = jsonString.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
      PacketTunnelSharedStateStore.inMemorySharedState = dict
      sharedStateStore.writeSharedState(data)
    }

    guard sharedStateStore.appGroupDirectory() != nil,
          sharedStateStore.loadVPNOptions() != nil else {
      logger.error("startTunnel failed: no app group or no vpn options")
      completionHandler(PacketTunnelProviderError.missingConfiguration)
      return
    }

    guard concord_ios_start() == 0 else {
      logger.error("startTunnel failed: the core did not start")
      completionHandler(PacketTunnelProviderError.coreRejected)
      return
    }

    guard let path = socketPath() else {
      completionHandler(PacketTunnelProviderError.missingConfiguration)
      return
    }
    if !listening {
      guard concord_ios_listen(path) == 0 else {
        logger.error("startTunnel failed: the core did not listen")
        completionHandler(PacketTunnelProviderError.coreRejected)
        return
      }
      listening = true
    }
    // No network settings yet: the tunnel intercepts nothing until the app
    // starts a run, so an idle Core costs nothing but a badge.
    settingsInstalled = false
    logger.info("startTunnel ready")
    completionHandler(nil)
  }

  override func stopTunnel(
    with reason: NEProviderStopReason,
    completionHandler: @escaping () -> Void
  ) {
    logger.info("stopTunnel reason=\(reason.rawValue, privacy: .public)")
    _ = concord_ios_shutdown()
    listening = false
    settingsInstalled = false
    sharedStateStore.clearRunTime()
    reloadControls()
    completionHandler()
  }

  /// The app's requests to carry traffic, as `{"method":"tun.start"}` and
  /// `{"method":"tun.stop"}`.
  override func handleAppMessage(
    _ messageData: Data,
    completionHandler: ((Data?) -> Void)?
  ) {
    guard let completionHandler else {
      return
    }
    let request = (try? JSONSerialization.jsonObject(with: messageData))
      as? [String: Any]
    switch request?["method"] as? String {
    case "tun.start":
      startTun { ok in completionHandler(Self.reply(ok)) }
    case "tun.stop":
      stopTun { ok in completionHandler(Self.reply(ok)) }
    default:
      completionHandler(nil)
    }
  }

  private func startTun(_ completion: @escaping (Bool) -> Void) {
    guard let options = sharedStateStore.loadVPNOptions() else {
      completion(false)
      return
    }
    let attach: () -> Void = { [weak self] in
      guard let self else {
        completion(false)
        return
      }
      guard let descriptor = self.networkConfiguration.tunnelFileDescriptor()
      else {
        self.logger.error("startTun failed: no utun descriptor")
        completion(false)
        return
      }
      // The Core owns the copy it is handed and closes it; the tunnel keeps
      // the descriptor the system gave it.
      let owned = dup(descriptor)
      guard owned >= 0 else {
        completion(false)
        return
      }
      let started = concord_ios_tun_start(
        owned,
        UInt32(options.tunMTU),
        self.networkConfiguration.tunAddress(for: options),
        self.networkConfiguration.tunDNS(for: options),
        options.congestionController
      )
      self.logger.info("startTun result=\(started, privacy: .public)")
      completion(started == 0)
    }
    if settingsInstalled {
      attach()
      return
    }
    setTunnelNetworkSettings(networkConfiguration.makeSettings(for: options)) {
      [weak self] error in
      guard let self else {
        completion(false)
        return
      }
      if let error {
        self.logger.error("tun.start settings: \(error.localizedDescription)")
        completion(false)
        return
      }
      self.settingsInstalled = true
      attach()
    }
  }

  private func stopTun(_ completion: @escaping (Bool) -> Void) {
    let stopped = concord_ios_tun_stop() == 0
    reloadControls()
    guard settingsInstalled else {
      completion(stopped)
      return
    }
    settingsInstalled = false
    // Clearing them hands traffic back to the system: a stopped run must not
    // keep sending it to a tun nothing reads.
    setTunnelNetworkSettings(nil) { error in
      if let error {
        self.logger.error("tun.stop settings: \(error.localizedDescription)")
      }
      completion(stopped)
    }
  }

  private func socketPath() -> String? {
    guard let directory = sharedStateStore.appGroupDirectory() else {
      return nil
    }
    return directory.appendingPathComponent(PacketTunnelProvider.socketName).path
  }

  private func reloadControls() {
    if #available(iOS 18.0, *) {
      ControlCenter.shared.reloadControls(
        ofKind: PacketTunnelEnvironment.controlKind
      )
    }
  }

  private static func reply(_ ok: Bool) -> Data {
    (try? JSONSerialization.data(withJSONObject: ["ok": ok])) ?? Data()
  }

  /// The name the app connects to, inside the app group.
  static let socketName = "core.sock"
}

private enum PacketTunnelProviderError: LocalizedError, CustomNSError {
  case missingConfiguration
  case coreRejected

  static var errorDomain: String { "FlClash.PacketTunnel" }

  var errorCode: Int {
    switch self {
    case .missingConfiguration: return 1
    case .coreRejected: return 2
    }
  }

  var errorUserInfo: [String: Any] {
    [NSLocalizedDescriptionKey: errorDescription ?? "VPN startup failed."]
  }

  var errorDescription: String? {
    switch self {
    case .missingConfiguration:
      return "No configuration found."
    case .coreRejected:
      return "The Core did not take the tunnel."
    }
  }
}
