import Foundation

enum PacketTunnelEnvironment {
  static let extensionBundleIdentifier = Bundle.main.bundleIdentifier!
  static let baseBundleIdentifier = String(
    extensionBundleIdentifier.dropLast(".NECore".count)
  )
  static let controlKind = "\(baseBundleIdentifier).Widget"
  static let eventNotificationName =
    "\(extensionBundleIdentifier).event"
}

final class PacketTunnelSharedStateStore {
  static var inMemorySharedState: [String: Any]?

  private let sharedStateFile = "shared_state.json"
  private let runTimeFile = "run_time"

  func loadVPNOptions() -> PacketTunnelVPNOptions? {
    if let rawOptions = sharedState()?["vpnOptions"] as? [String: Any],
       let data = try? JSONSerialization.data(withJSONObject: rawOptions),
       let opts = try? JSONDecoder().decode(PacketTunnelVPNOptions.self, from: data) {
      return opts
    }
    return nil
  }

  func loadSetupParams() -> String? {
    if let setupParams = sharedState()?["setupParams"] as? [String: Any],
       let data = try? JSONSerialization.data(withJSONObject: setupParams),
       let str = String(data: data, encoding: .utf8), !str.isEmpty {
      return str
    }
    return nil
  }

  /// The state the app handed over with the start, kept for the next launch of
  /// a tunnel nobody handed it to.
  func writeSharedState(_ data: Data) {
    guard let url = appGroupDirectory()?.appendingPathComponent(sharedStateFile)
    else {
      return
    }
    try? data.write(to: url, options: .atomic)
  }

  // The key spelling is a contract with the Go wrapper's InitParams.
  func makeInitParams() -> String {
    let payload: [String: Any] = [
      "home-dir": appGroupDirectory()?.path ?? "",
      "version": 0,
    ]
    let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
    return String(data: data, encoding: .utf8) ?? "{}"
  }

  func appGroupDirectory() -> URL? {
    AppGroupLocation.directory
  }

  func saveRunTime() {
    guard let url = appGroupDirectory()?.appendingPathComponent(runTimeFile)
    else {
      return
    }
    try? String(Int(Date().timeIntervalSince1970 * 1000))
      .write(to: url, atomically: true, encoding: .utf8)
  }

  func clearRunTime() {
    guard let url = appGroupDirectory()?.appendingPathComponent(runTimeFile)
    else {
      return
    }
    try? FileManager.default.removeItem(at: url)
  }

  private func sharedState() -> [String: Any]? {
    if let memory = Self.inMemorySharedState {
      return memory
    }
    guard
      let url = appGroupDirectory()?.appendingPathComponent(sharedStateFile),
      let data = try? Data(contentsOf: url)
    else {
      return nil
    }
    return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
  }
}

struct PacketTunnelVPNOptions: Decodable {
  private static let defaultMTU = 9000
  // Below 1280 the system drops the IPv6 address.
  private static let mtuRange = 1280...65535

  let port: Int
  let ipv6: Bool
  let dnsHijacking: Bool
  let systemProxy: Bool
  let bypassDomain: [String]
  let stack: String
  let routeAddress: [String]
  let mtu: Int
  let congestionController: String

  var tunMTU: Int {
    mtu > 0
      ? min(max(mtu, Self.mtuRange.lowerBound), Self.mtuRange.upperBound)
      : Self.defaultMTU
  }

  private enum CodingKeys: String, CodingKey {
    case port
    case ipv6
    case dnsHijacking
    case systemProxy
    case bypassDomain
    case stack
    case routeAddress
    case routes
    case mtu
    case congestionController
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    port = try container.decodeIfPresent(Int.self, forKey: .port) ?? 0
    ipv6 = try container.decodeIfPresent(Bool.self, forKey: .ipv6) ?? false
    dnsHijacking =
      try container.decodeIfPresent(Bool.self, forKey: .dnsHijacking) ?? false
    systemProxy =
      try container.decodeIfPresent(Bool.self, forKey: .systemProxy) ?? false
    bypassDomain =
      try container.decodeIfPresent([String].self, forKey: .bypassDomain) ?? []
    stack = try container.decodeIfPresent(String.self, forKey: .stack) ?? ""
    // The app writes the routes under `routes`; older builds said
    // `routeAddress`.
    routeAddress = try container.decodeIfPresent(
      [String].self,
      forKey: .routes
    ) ?? container.decodeIfPresent([String].self, forKey: .routeAddress) ?? []
    mtu = try container.decodeIfPresent(Int.self, forKey: .mtu) ?? 0
    congestionController =
      try container.decodeIfPresent(
        String.self,
        forKey: .congestionController
      ) ?? ""
  }
}
