import 'dart:io';

/// Builds the iOS app without signing it and packages it as an `.ipa` an
/// installer can sign for the device.
///
/// The app and its extensions are signed ad hoc with their own entitlements,
/// because an unsigned bundle cannot be packaged with the app group the Core's
/// socket lives in.
///
///     dart run tool/package_ios.dart --bundle-id love.muyu.flclash
///
/// Runs on macOS only: it needs Xcode's `codesign` and `ditto`.
Future<void> main(List<String> args) async {
  final bundleId = _option(args, '--bundle-id') ?? 'love.muyu.flclash';
  final root = Directory.current.path;
  final skipBuild = args.contains('--skip-build');

  _writeGeneratedBundleConfig(root, bundleId);
  if (!skipBuild) {
    // Flutter prepares the project (xcconfig, plugins, ephemeral files) but
    // `xcodebuild` builds it: its answer names the failing target, where
    // Flutter's own signing check would stop an unsigned build.
    final config = await Process.start('flutter', [
      'build',
      'ios',
      '--release',
      '--no-codesign',
      '--config-only',
    ], workingDirectory: root);
    await stdout.addStream(config.stdout);
    await stderr.addStream(config.stderr);
    if (await config.exitCode != 0) {
      stderr.writeln('flutter build ios --config-only failed');
      exit(1);
    }
    final build = await Process.start('xcodebuild', [
      '-workspace',
      '$root/ios/Runner.xcworkspace',
      '-scheme',
      'Runner',
      '-configuration',
      'Release',
      '-sdk',
      'iphoneos',
      '-destination',
      'generic/platform=iOS',
      '-derivedDataPath',
      '$root/build/ios',
      'CODE_SIGNING_ALLOWED=NO',
      'CODE_SIGNING_REQUIRED=NO',
      'CODE_SIGN_IDENTITY=',
      'build',
    ]);
    await stdout.addStream(build.stdout);
    await stderr.addStream(build.stderr);
    if (await build.exitCode != 0) {
      stderr.writeln('xcodebuild failed');
      exit(1);
    }
  }

  final app = Directory(
    '$root${Platform.pathSeparator}build'
    '${Platform.pathSeparator}ios'
    '${Platform.pathSeparator}Build'
    '${Platform.pathSeparator}Products'
    '${Platform.pathSeparator}Release-iphoneos'
    '${Platform.pathSeparator}Runner.app',
  );
  if (!await app.exists()) {
    stderr.writeln('Runner.app is missing at ${app.path}');
    exit(1);
  }

  for (final binary in [
    '${app.path}/Runner',
    '${app.path}/PlugIns/NECore.appex/NECore',
    '${app.path}/Frameworks/App.framework/App',
  ]) {
    if (File(binary).existsSync()) {
      await Process.run('strip', ['-S', binary]);
    }
  }

  // Everything first without entitlements, then each bundle with its own, so
  // the app group the tunnel shares survives the outer signature.
  if (await _adHocSign(app.path, null, deep: true) != 0) {
    exit(1);
  }
  for (final target in _targets(root, app.path)) {
    final entitlements = File(target.entitlements);
    if (!await entitlements.exists()) {
      stderr.writeln('Entitlements are missing: ${entitlements.path}');
      exit(1);
    }
    if (!await Directory(target.bundle).exists()) {
      stderr.writeln('Bundle is missing: ${target.bundle}');
      exit(1);
    }
    final resolved = File(
      '${Directory.systemTemp.path}/'
      '${target.name.replaceAll('/', '_')}.entitlements',
    );
    await resolved.writeAsString(
      (await entitlements.readAsString()).replaceAll(
        r'$(APP_BUNDLE_ID)',
        bundleId,
      ),
    );
    final signed = await _adHocSign(target.bundle, resolved.path);
    if (signed != 0) {
      stderr.writeln('codesign failed for ${target.bundle}');
      exit(signed);
    }
  }

  final payload = Directory('${Directory.systemTemp.createTempSync().path}/Payload');
  await payload.create(recursive: true);
  final copy = await Process.run('ditto', [
    app.path,
    '${payload.path}/Runner.app',
  ]);
  if (copy.exitCode != 0) {
    stderr.write(copy.stderr);
    exit(copy.exitCode);
  }

  final version = _version(root);
  final output = Directory('$root${Platform.pathSeparator}dist');
  await output.create(recursive: true);
  final ipa = File(
    '${output.path}${Platform.pathSeparator}'
    'FlClash-$version-ios-arm64-unsigned.ipa',
  );
  if (await ipa.exists()) {
    await ipa.delete();
  }
  final packed = await Process.run('ditto', [
    '-c',
    '-k',
    '--zlibCompressionLevel',
    '9',
    '--sequesterRsrc',
    '--keepParent',
    payload.path,
    ipa.path,
  ]);
  if (packed.exitCode != 0) {
    stderr.write(packed.stderr);
    exit(packed.exitCode);
  }
  await Directory(payload.parent.path).delete(recursive: true);
  stdout.writeln('Unsigned IPA: ${ipa.path}');
}

String? _option(List<String> args, String name) {
  final index = args.indexOf(name);
  if (index < 0 || index + 1 >= args.length) {
    return null;
  }
  return args[index + 1];
}

void _writeGeneratedBundleConfig(String root, String bundleId) {
  final file = File('$root/ios/Flutter/GeneratedBundleConfig.xcconfig');
  file.writeAsStringSync('// Generated by tool/package_ios.dart.\n'
      'APP_BUNDLE_ID = $bundleId\n');
}

String _version(String root) {
  final pubspec = File('$root/pubspec.yaml').readAsStringSync();
  final match = RegExp(
    r'^version:\s*([^\s+]+)',
    multiLine: true,
  ).firstMatch(pubspec);
  return match?.group(1) ?? 'unknown';
}

typedef _Target = ({String name, String bundle, String entitlements});

Iterable<_Target> _targets(String root, String app) sync* {
  yield (
    name: 'NECore',
    bundle: '$app/PlugIns/NECore.appex',
    entitlements: '$root/ios/NECore/NECore.entitlements',
  );
  final widget = Directory('$app/PlugIns/Widget.appex');
  if (widget.existsSync()) {
    yield (
      name: 'Widget',
      bundle: widget.path,
      entitlements: '$root/ios/Widget/Widget.entitlements',
    );
  }
  yield (
    name: 'Runner',
    bundle: app,
    entitlements: '$root/ios/Runner/Runner.entitlements',
  );
}

Future<int> _adHocSign(String target, String? entitlements, {bool deep = false}) async {
  final result = await Process.run('codesign', [
    '--force',
    if (deep) '--deep',
    '--sign',
    '-',
    '--timestamp=none',
    if (entitlements != null) ...[
      '--generate-entitlement-der',
      '--entitlements',
      entitlements,
    ],
    target,
  ]);
  if (result.exitCode != 0) {
    stderr.write(result.stdout);
    stderr.write(result.stderr);
  }
  return result.exitCode;
}
