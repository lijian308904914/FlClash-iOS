import 'package:flutter/services.dart';

/// The bundle identifier the native hosts answer on, shared with Android's
/// `ServicePlugin`.
const _packageName = 'com.follow.clash';

/// The iOS host: the app group the app and the tunnel share, and the tunnel
/// that carries the Core.
///
/// The Core runs inside the Network Extension process, so what Android asks
/// its service for through `$packageName/service` is asked here through a
/// channel of its own: the app group directory, the tunnel's state, and the
/// `utun` descriptor the tunnel hands to the Core.
final class IosPlatform {
  static IosPlatform? _instance;

  factory IosPlatform() {
    _instance ??= IosPlatform._internal();
    return _instance!;
  }

  IosPlatform._internal();

  static const _channel = MethodChannel('$_packageName/ios');

  /// The container the app and the extension share, null when the container
  /// carries no App Group entitlement.
  Future<String?> appGroupPath() =>
      _channel.invokeMethod<String>('appGroupPath');

  /// The socket the extension listens on. It sits in the group's container
  /// root, where a re-signed profile keeps the path inside what a Unix socket
  /// address takes.
  Future<String?> coreSocketPath() =>
      _channel.invokeMethod<String>('coreSocketPath');

  /// The run's options, which the extension reads as it builds the tunnel's
  /// network settings.
  Future<void> syncState(String state) =>
      _channel.invokeMethod<void>('syncState', state);

  /// Brings the tunnel up, and answers the state it settled on.
  Future<String> startTunnel() async =>
      await _channel.invokeMethod<String>('startTunnel') ?? '';

  Future<void> stopTunnel() => _channel.invokeMethod<void>('stopTunnel');

  /// The tunnel provider's state: connected, connecting, disconnecting,
  /// disconnected, or invalid when there is no provider at all.
  Future<String> tunnelStatus() async =>
      await _channel.invokeMethod<String>('tunnelStatus') ?? '';

  /// Hands the tunnel's `utun` descriptor to the Core; true once the Core
  /// reads it.
  Future<bool> startTun() async =>
      await _channel.invokeMethod<bool>('startTun') ?? false;

  Future<void> stopTun() => _channel.invokeMethod<void>('stopTun');
}

final iosPlatform = IosPlatform();
