import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/plugins/ios.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:path/path.dart';

import 'api/core_api.dart';
import 'api/core_client.dart';
import 'api/errors.dart';
import 'api/frame_channel.dart';
import 'api/rpc_core_api.dart';
import 'backend.dart';
import 'desktop/model.dart';
import 'error_message.dart';

/// The frames of the Core's JSON-RPC session, one per line, over the Unix
/// socket the Network Extension listens on inside the app group.
///
/// A fresh socket is a fresh session: the generation changes with it, and the
/// client says hello again over what it finds.
final class IosFrameChannel implements SessionFrameChannel {
  IosFrameChannel({required Future<String> Function() socketPath})
    : _socketPath = socketPath;

  static const _delimiter = 0x0a;

  final Future<String> Function() _socketPath;
  final StreamController<Uint8List> _frames =
      StreamController<Uint8List>.broadcast();
  final StreamController<ChannelEvent> _events =
      StreamController<ChannelEvent>.broadcast();
  final List<int> _partial = <int>[];
  Socket? _socket;
  StreamSubscription<Uint8List>? _subscription;
  Completer<int>? _connected;
  int _generation = 0;
  int? _open;
  bool _closed = false;

  @override
  Stream<Uint8List> get frames => _frames.stream;

  @override
  Stream<ChannelEvent> get events => _events.stream;

  @override
  int? get generation => _open;

  @override
  Future<int> waitUntilConnected(Duration timeout) {
    if (_open case final generation?) {
      return Future.value(generation);
    }
    if (_closed) {
      return Future.error(StateError('Core channel is closed'));
    }
    final pending = _connected ??= Completer<int>();
    return pending.future.timeout(timeout);
  }

  @override
  void connect() {
    if (_closed) {
      return;
    }
    unawaited(_open_());
  }

  Future<void> _open_() async {
    final String path;
    try {
      path = await _socketPath();
    } catch (error) {
      _fail(error);
      return;
    }
    final Socket socket;
    try {
      socket = await Socket.connect(
        InternetAddress(path, type: InternetAddressType.unix),
        0,
      );
    } catch (error) {
      _fail(error);
      return;
    }
    if (_closed) {
      socket.destroy();
      return;
    }
    _socket = socket;
    _partial.clear();
    _subscription = socket.listen(
      _onData,
      onError: (Object error) => _disconnect(error),
      onDone: () => _disconnect(null),
      cancelOnError: true,
    );
    final generation = ++_generation;
    _open = generation;
    _events.add(ChannelConnected(generation));
    _connected?.complete(generation);
    _connected = null;
  }

  void _fail(Object error) {
    if (_closed) {
      return;
    }
    _connected?.completeError(error);
    _connected = null;
    commonPrint.log(
      'Core socket: ${compactError(error)}',
      logLevel: LogLevel.warning,
    );
  }

  void _onData(Uint8List data) {
    var start = 0;
    for (var index = 0; index < data.length; index++) {
      if (data[index] != _delimiter) {
        continue;
      }
      final line = Uint8List.fromList([..._partial, ...data.sublist(start, index)]);
      _partial.clear();
      start = index + 1;
      if (line.isNotEmpty) {
        _frames.add(line);
      }
    }
    if (start < data.length) {
      _partial.addAll(data.sublist(start));
    }
  }

  @override
  void send(List<int> frame) {
    final socket = _socket;
    if (socket == null) {
      throw StateError('Core channel is not connected');
    }
    socket.add([...frame, _delimiter]);
  }

  @override
  void disconnect([Object? error]) => _disconnect(error);

  void _disconnect(Object? error) {
    final generation = _open;
    if (generation == null) {
      return;
    }
    _open = null;
    _socket?.destroy();
    _socket = null;
    unawaited(_subscription?.cancel());
    _subscription = null;
    _events.add(ChannelDisconnected(generation, error: error));
  }

  @override
  Future<void> close() async {
    if (_closed) {
      return;
    }
    _closed = true;
    _disconnect(null);
    _connected?.completeError(StateError('Core channel is closed'));
    _connected = null;
    await _subscription?.cancel();
    await _frames.close();
    await _events.close();
  }
}

/// The Core of an iOS build lives in the Network Extension the tunnel runs,
/// so [start] brings the tunnel up before it reads a frame.
///
/// The tunnel outlives a run: [setListening] stops the listeners and the tun,
/// which leaves the Core reachable for the config work the app does while
/// stopped.
class IOSCore extends CoreBackend {
  static IOSCore? _instance;

  final IosFrameChannel _channel;
  @override
  final CoreApi api;

  final StreamController<String> _crashController =
      StreamController<String>.broadcast();
  late final StreamSubscription<ChannelEvent> _sessionEvents;
  Future<CoreLifecycleResult>? _closeOperation;
  Future<void> _lastOperation = Future<void>.value();
  int _lifecycleRevision = 0;
  bool _connected = false;
  bool _tunStarted = false;

  bool get _closed => _closeOperation != null;

  IOSCore._(this._channel, this.api) {
    _sessionEvents = _channel.events.listen((event) {
      if (event is ChannelDisconnected && _connected && !_closed) {
        _connected = false;
        _tunStarted = false;
        _crashController.add(
          coreSessionLostMessage(event.error, currentAppLocalizations),
        );
      }
    });
  }

  factory IOSCore() => _instance ??= _create();

  static IOSCore _create() {
    final channel = IosFrameChannel(
      socketPath: () async {
        final path = await iosPlatform.coreSocketPath();
        if (path != null && path.isNotEmpty) {
          return path;
        }
        return join(await appPath.homeDirPath, _socketName);
      },
    );
    final client = CoreClient(channel, debug: kDebugMode);
    return IOSCore._(channel, RpcCoreApi(client));
  }

  /// The socket the extension binds inside the app group, where the host has
  /// no shorter path to offer.
  static const _socketName = 'core.sock';

  @override
  Stream<String> get crashes => _crashController.stream;

  @override
  int get lifecycleRevision => _lifecycleRevision;

  @override
  Future<CoreLifecycleResult> start() => _enqueue(_start);

  @override
  Future<CoreLifecycleResult> restart() => _enqueue((revision) async {
    await _stop();
    return _start(revision);
  });

  @override
  Future<CoreLifecycleResult> close() => _closeOperation ??= _close();

  Future<CoreLifecycleResult> _close() async {
    try {
      if (_tunStarted) {
        _tunStarted = false;
        await _interrupt(iosPlatform.stopTun);
      }
      await _interrupt(iosPlatform.stopTunnel);
      _connected = false;
      return CoreLifecycleResult(
        revision: _lifecycleRevision,
        outcome: CoreLifecycleOutcome.applied,
      );
    } finally {
      await _sessionEvents.cancel();
      await _channel.close();
      await _crashController.close();
    }
  }

  Future<CoreLifecycleResult> _enqueue(
    Future<CoreLifecycleResult> Function(int revision) transition,
  ) {
    final revision = ++_lifecycleRevision;
    final result = _lastOperation.then((_) => transition(revision));
    _lastOperation = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  CoreLifecycleResult _superseded(int revision) => CoreLifecycleResult(
    revision: revision,
    outcome: CoreLifecycleOutcome.superseded,
  );

  Future<CoreLifecycleResult> _start(int revision) async {
    if (_connected) {
      return CoreLifecycleResult(
        revision: revision,
        outcome: CoreLifecycleOutcome.coalesced,
      );
    }
    if (_closed) {
      return _superseded(revision);
    }
    await _ensureTunnel();
    _channel.connect();
    try {
      await _channel.waitUntilConnected(const Duration(seconds: 20));
    } catch (error) {
      // The host recorded what it did; without it the only evidence left is
      // that no frame arrived.
      throw CoreMethodException(
        code: 'tunnel_unavailable',
        message:
            '${currentAppLocalizations.coreUnavailableTip} '
            '(${await _tunnelStatus()})${await _hostTrace()}',
      );
    }
    _connected = true;
    return CoreLifecycleResult(
      revision: revision,
      outcome: CoreLifecycleOutcome.applied,
    );
  }

  Future<CoreLifecycleResult> _stop() async {
    await setListening(false);
    _connected = false;
    _channel.disconnect();
    return CoreLifecycleResult(
      revision: _lifecycleRevision,
      outcome: CoreLifecycleOutcome.applied,
    );
  }

  /// The tunnel is the Core's process: it comes up first, and the options the
  /// app keeps for it are what the extension builds its routes from.
  Future<void> _ensureTunnel() async {
    if (await _tunnelStatus() == 'connected') {
      return;
    }
    try {
      await globalState.container.read(vpnOptionsProvider.future);
    } catch (error) {
      commonPrint.log(
        'vpn options unavailable: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
    }
    await iosPlatform.syncState(
      json.encode(globalState.container.read(sharedStateProvider)),
    );
    final status = await iosPlatform.startTunnel();
    if (status != 'connected') {
      throw CoreMethodException(
        code: 'tunnel_unavailable',
        message:
            '${currentAppLocalizations.coreUnavailableTip} '
            '($status)${await _hostTrace()}',
      );
    }
  }

  /// What the host recorded while it was asked for the tunnel, plus the socket
  /// the app is about to reach: a tunnel that never answers leaves little else.
  Future<String> _hostTrace() async {
    final parts = <String>[];
    try {
      final socket = await iosPlatform.coreSocketPath();
      parts.add('socket=${socket ?? 'none'}');
    } catch (_) {}
    try {
      final trace = await iosPlatform.diagnostics();
      if (trace.isNotEmpty) {
        parts.add(trace);
      }
    } catch (_) {}
    return parts.isEmpty ? '' : ' | ${parts.join(' | ')}';
  }

  Future<String> _tunnelStatus() async {
    try {
      return await iosPlatform.tunnelStatus();
    } catch (error) {
      commonPrint.log(
        'tunnel status: ${compactError(error)}',
        logLevel: LogLevel.debug,
      );
      return '';
    }
  }

  /// Starts or stops what carries traffic: the tun the tunnel owns, and the
  /// listeners that take it.
  Future<void> setListening(bool on) async {
    if (on) {
      await _ensureTunnel();
      if (!_connected) {
        // A restart stops the engine before it starts it again: the session is
        // what the engine's answer travels over.
        _channel.connect();
        await _channel.waitUntilConnected(const Duration(seconds: 20));
        _connected = true;
      }
      if (!_tunStarted) {
        _tunStarted = await iosPlatform.startTun();
        if (!_tunStarted) {
          throw CoreMethodException(
            code: 'tunnel_unavailable',
            message:
                '${currentAppLocalizations.coreUnavailableTip} '
                '(tun refused)${await _hostTrace()}',
          );
        }
      }
      await api.startEngine();
      // The tunnel carries traffic from here: what the host did to get there
      // belongs in the log, where a run that carries nothing can be read.
      commonPrint.log(
        'ios run: tun=$_tunStarted tunnel=${await _tunnelStatus()}'
        '${await _hostTrace()}',
      );
      return;
    }
    try {
      await api.stopEngine();
    } catch (error) {
      commonPrint.log(
        'engine.stop: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
    }
    if (_tunStarted) {
      _tunStarted = false;
      await _interrupt(iosPlatform.stopTun);
    }
  }

  Future<void> _interrupt(Future<void> Function() call) async {
    try {
      await call();
    } catch (error) {
      commonPrint.log(
        'tunnel call: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
    }
  }
}

IOSCore? get coreIOS => system.isIOS ? IOSCore() : null;
