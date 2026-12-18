import Flutter
import Foundation
import NetworkExtension
import Shared
import os

/// The iOS side of what Android's `ServicePlugin` answers: the app group both
/// processes share, the shared state the extension builds its routes from, and
/// the tunnel that carries the Core.
///
/// Start and stop are passed to the tunnel provider manager, and the tunnel's
/// own state answers every call: the Core lives in the extension, so there is
/// nothing here to keep in step with it.
@MainActor
final class ServicePlugin {
  static func register(with messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(
      name: "com.follow.clash/ios",
      binaryMessenger: messenger
    )
    let plugin = ServicePlugin()
    channel.setMethodCallHandler { call, result in
      MainActor.assumeIsolated {
        plugin.handle(call, result: result)
      }
    }
  }

  private let sharedStateStore = SharedStateStore()

  /// A shortcut runs without the app, so it drives the tunnel directly: the
  /// extension reads the shared state the app left behind.
  static func request(_ action: VPNAction) {
    Task { @MainActor in
      switch action {
      case .start:
        _ = try? await NEHelper.start()
      case .stop:
        _ = try? await NEHelper.stop()
      case .toggle:
        try? await NEHelper.toggle()
      }
    }
  }
  private let logger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "",
    category: "ServicePlugin"
  )

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "appGroupPath":
      result(NEHelper.appGroupDirectory?.path)
    case "coreSocketPath":
      result(AppGroupLocation.socketFile?.path)
    case "syncState":
      guard let data = (call.arguments as? String)?.data(using: .utf8),
            sharedStateStore.saveSharedState(data) else {
        result(FlutterError(
          code: "SHARED_STATE_ERROR",
          message: "无法保存 VPN 配置，请检查应用与 VPN 扩展的 App Group 签名权限。",
          details: nil
        ))
        return
      }
      result(nil)
    case "startTunnel":
      Task {
        do {
          _ = try await NEHelper.start()
          result(await settle())
        } catch {
          logger.error("startTunnel: \(error.localizedDescription, privacy: .public)")
          result(FlutterError(
            code: "TUNNEL_START_ERROR",
            message: error.localizedDescription,
            details: nil
          ))
        }
      }
    case "stopTunnel":
      Task {
        _ = try? await NEHelper.stop()
        result(nil)
      }
    case "tunnelStatus":
      Task {
        result(await status())
      }
    case "startTun":
      request("tun.start", result: result)
    case "stopTun":
      request("tun.stop", result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// A question for the running extension; a tunnel that is not running has
  /// nothing to ask, and answers false.
  private func request(_ method: String, result: @escaping FlutterResult) {
    Task {
      guard let manager = try? await NEHelper.loadManager(),
            let session = manager?.connection as? NETunnelProviderSession,
            session.status == .connected,
            let payload = try? JSONSerialization.data(
              withJSONObject: ["method": method]
            ) else {
        result(false)
        return
      }
      session.sendProviderMessage(payload) { reply in
        let ok = reply
          .flatMap { try? JSONSerialization.jsonObject(with: $0) }
          .flatMap { ($0 as? [String: Any])?["ok"] as? Bool } ?? false
        DispatchQueue.main.async {
          result(ok)
        }
      }
    }
  }

  private func status() async -> String {
    guard let manager = try? await NEHelper.loadManager() else {
      return "invalid"
    }
    guard let connection = manager?.connection else {
      return "invalid"
    }
    switch connection.status {
    case .connected: return "connected"
    case .connecting: return "connecting"
    case .reasserting: return "reasserting"
    case .disconnecting: return "disconnecting"
    case .disconnected: return "disconnected"
    case .invalid: return "invalid"
    @unknown default: return "invalid"
    }
  }

  /// Starting the tunnel returns before it is up, and the app needs the state
  /// it settled on: a tunnel that never connects must fail where it is asked
  /// for, not later when no frame arrives.
  ///
  /// The first start waits on the system's permission prompt, which is why the
  /// wait is this long and why a "disconnected" in between is not an answer.
  private func settle() async -> String {
    let deadline = Date().addingTimeInterval(60)
    var state = await status()
    while state != "connected" && Date() < deadline {
      try? await Task.sleep(nanoseconds: 250_000_000)
      state = await status()
    }
    return state
  }
}
