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
    trace("call \(call.method)")
    switch call.method {
    case "appGroupPath":
      result(NEHelper.appGroupDirectory?.path)
    case "coreSocketPath":
      result(AppGroupLocation.socketFile?.path)
    case "diagnostics":
      result(diagnosticsText())
    case "syncState":
      guard let data = (call.arguments as? String)?.data(using: .utf8),
            sharedStateStore.saveSharedState(data) else {
        trace("syncState failed: no shared state could be written")
        result(FlutterError(
          code: "SHARED_STATE_ERROR",
          message: "无法保存 VPN 配置，请检查应用与 VPN 扩展的 App Group 签名权限。",
          details: nil
        ))
        return
      }
      trace("syncState saved")
      result(nil)
    case "startTunnel":
      Task {
        // The manager often answers late, and a tunnel that never comes up must
        // be reported, not waited on: the app's screens are held by this call.
        var failure: String?
        do {
          watchdog(seconds: 8, label: "NEHelper.start")
          let accepted = try await withDeadline(seconds: 15) {
            try await NEHelper.start()
          }
          trace("NEHelper.start accepted=\(accepted)")
        } catch {
          failure = describe(error)
          trace("NEHelper.start failed: \(failure ?? "")")
        }
        let state = failure == nil ? await settle() : await status()
        trace("startTunnel answered \(state)")
        result(state)
      }
    case "stopTunnel":
      Task {
        _ = try? await NEHelper.stop()
        trace("stopTunnel done")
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
            let session = manager.connection as? NETunnelProviderSession,
            session.status == .connected,
            let payload = try? JSONSerialization.data(
              withJSONObject: ["method": method]
            ) else {
        trace("\(method) skipped: the tunnel is not connected")
        result(false)
        return
      }
      // An unanswered message must not leave the app waiting on it.
      let answered = FlushedFlag()
      try? session.sendProviderMessage(payload) { reply in
        let ok = reply
          .flatMap { try? JSONSerialization.jsonObject(with: $0) }
          .flatMap { ($0 as? [String: Any])?["ok"] as? Bool } ?? false
        guard answered.claim() else {
          return
        }
        DispatchQueue.main.async {
          result(ok)
        }
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
        guard answered.claim() else {
          return
        }
        Task { @MainActor in
          self.trace("\(method) timed out")
          result(false)
        }
      }
    }
  }

  private func status() async -> String {
    guard let manager = try? await NEHelper.loadManager() else {
      return "invalid"
    }
    let connection = manager.connection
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
    let deadline = Date().addingTimeInterval(15)
    var state = await status()
    while state != "connected" && Date() < deadline {
      try? await Task.sleep(nanoseconds: 250_000_000)
      let next = await status()
      if next != state {
        trace("tunnel \(state) -> \(next)")
        state = next
      }
    }
    return state
  }

  // MARK: - Trace

  /// The app's side of the tunnel conversation, in a file the app can read: the
  /// extension's own log is out of reach when it never starts.
  private static let bootDate = Date()
  private static let traceLimit = 48 * 1024
  private let traceQueue = DispatchQueue(label: "com.follow.clash.diagnostics")

  private var traceURL: URL? {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
      .first?.appendingPathComponent("ios-diagnostics.log")
  }

  private func trace(_ message: String) {
    let line = String(
      format: "%.2fs %@\n",
      Date().timeIntervalSince(Self.bootDate),
      message
    )
    logger.info("\(message, privacy: .public)")
    guard let url = traceURL, let data = line.data(using: .utf8) else {
      return
    }
    traceQueue.async {
      if let handle = try? FileHandle(forWritingTo: url) {
        defer { try? handle.close() }
        if let size = try? handle.seekToEnd(), size > UInt64(Self.traceLimit) {
          try? handle.truncate(atOffset: 0)
        }
        try? handle.write(contentsOf: data)
      } else {
        try? data.write(to: url)
      }
    }
  }

  private func diagnosticsText() -> String {
    var parts: [String] = []
    if let url = traceURL,
       let text = try? String(contentsOf: url, encoding: .utf8) {
      let tail = text.split(separator: "\n").suffix(6).joined(separator: " | ")
      parts.append("app: \(tail)")
    }
    if let group = NEHelper.appGroupDirectory,
       let text = try? String(
         contentsOf: group.appendingPathComponent("ne-diagnostics.log"),
         encoding: .utf8
       ) {
      let tail = text.split(separator: "\n").suffix(8).joined(separator: " | ")
      parts.append("tunnel: \(tail)")
    }
    return parts.joined(separator: " || ")
  }

  private func describe(_ error: Error) -> String {
    let ns = error as NSError
    return "\(ns.localizedDescription)[\(ns.domain):\(ns.code)]"
  }

  /// Records a step that is still running, so a start that never returns is
  /// visible in the trace rather than a silent wait.
  private func watchdog(seconds: Double, label: String) {
    Task {
      try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
      self.trace("\(label) still pending after \(Int(seconds))s")
    }
  }

  private func withDeadline<T: Sendable>(
    seconds: Double,
    _ operation: @escaping @Sendable () async throws -> T
  ) async throws -> T {
    let flag = FlushedFlag()
    return try await withCheckedThrowingContinuation { continuation in
      let finish: (Result<T, Error>) -> Void = { outcome in
        guard flag.claim() else {
          return
        }
        continuation.resume(with: outcome)
      }
      Task {
        do {
          finish(.success(try await operation()))
        } catch {
          finish(.failure(error))
        }
      }
      Task {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        finish(.failure(DeadlineExceeded()))
      }
    }
  }
}

/// Answers once, whoever asks first.
private final class FlushedFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var used = false

  func claim() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if used {
      return false
    }
    used = true
    return true
  }
}

private struct DeadlineExceeded: LocalizedError {
  var errorDescription: String? { "The tunnel did not answer in time" }
}
