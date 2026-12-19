import 'dart:async';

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
///
/// Every call is bounded: a host that stops answering must fail where it is
/// asked, or the screens that wait on the Core never leave their loading state.
final class IosPlatform {
  static IosPlatform? _instance;

  factory IosPlatform() {
    _instance ??= IosPlatform._internal();
    return _instance!;
  }

  IosPlatform._internal();

  static const _channel = MethodChannel('$_packageName/ios');

  static const _short = Duration(seconds: 10);
  static const _start = Duration(seconds: 35);

  /// The container the app and the extension share, null when the container
  /// carries no App Group entitlement.
  Future<String?> appGroupPath() =>
      _channel.invokeMethod<String>('appGroupPath').timeout(_short);

  /// The socket the extension listens on. It sits in the group's container
  /// root, where a re-signed profile keeps the path inside what a Unix socket
  /// address takes.
  Future<String?> coreSocketPath() =>
      _channel.invokeMethod<String>('coreSocketPath').timeout(_short);

  /// The run's options, which the extension reads as it builds the tunnel's
  /// network settings.
  Future<void> syncState(String state) =>
      _channel.invokeMethod<void>('syncState', state).timeout(_short);

  /// Brings the tunnel up, and answers the state it settled on.
  Future<String> startTunnel() async =>
      await _channel.invokeMethod<String>('startTunnel').timeout(_start) ?? '';

  Future<void> stopTunnel() =>
      _channel.invokeMethod<void>('stopTunnel').timeout(_short);

  /// The tunnel provider's state: connected, connecting, disconnecting,
  /// disconnected, or invalid when there is no provider at all.
  Future<String> tunnelStatus() async =>
      await _channel.invokeMethod<String>('tunnelStatus').timeout(_short) ?? '';

  /// The host's own trace of the tunnel it tried to start, one step per line:
  /// what the app reports when the Core never answers.
  Future<String> diagnostics() async =>
      await _channel.invokeMethod<String>('diagnostics').timeout(_short) ?? '';

  /// Hands the tunnel's `utun` descriptor to the Core; true once the Core
  /// reads it.
  Future<bool> startTun() async =>
      await _channel
          .invokeMethod<bool>('startTun')
          .timeout(const Duration(seconds: 15)) ??
      false;

  Future<void> stopTun() =>
      _channel.invokeMethod<void>('stopTun').timeout(_short);
}

final iosPlatform = IosPlatform();
