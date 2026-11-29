import 'dart:io';

Future<void> main(List<String> arguments) async {
  final project = File.fromUri(Platform.script).parent.parent.absolute;
  if (arguments case ['--check-artemis-v2-bindings']) {
    _checkArtemisV2Bindings(project, _findCore(project));
    stdout.writeln('Artemis v2 bindings match CORE_SRC.');
    return;
  }
  final options = BuildOptions.parse(arguments);
  final core = _findCore(project);
  final pfs = Directory(
    Platform.environment['PFS_SRC'] ?? '${core.path}/crates/pfs-upk-rust',
  );
  final flutter = _flutterExecutable();
  final metadata = await _buildMetadata(project);
  final secrets = _loadSecrets(project);
  final targets = options.target == 'all'
      ? _hostTargets()
      : <String>[options.target];

  if (options.krkr && !options.signOnly) {
    _requireKrkrSources();
  }

  for (final target in targets) {
    _ensureHostSupports(target);
    stdout.writeln('\n=== Building $target (${options.profile}) ===');
    switch (target) {
      case 'ios':
        await _buildNativeIos(project, core, pfs, options);
      case 'ios-obsolete':
        await _buildIosObsolete(
          project,
          core,
          pfs,
          flutter,
          metadata,
          secrets,
          options,
        );
      case 'macos':
        await _buildMacos(
          project,
          core,
          pfs,
          flutter,
          metadata,
          secrets,
          options,
        );
      case 'android':
        await _buildAndroid(
          project,
          core,
          pfs,
          flutter,
          metadata,
          secrets,
          options,
        );
      case 'windows':
        await _buildWindows(
          project,
          core,
          pfs,
          flutter,
          metadata,
          secrets,
          options,
        );
      case 'linux':
        await _buildLinux(
          project,
          core,
          pfs,
          flutter,
          metadata,
          secrets,
          options,
        );
      default:
        throw UsageException('Unknown target: $target');
    }
  }
}

List<String> coreFeaturesForTarget(
  String target, {
  required bool krkr,
  required bool siglus,
  bool sena = false,
  bool ffmpeg = false,
}) {
  final darwin =
      target == 'macos' || target == 'ios' || target == 'ios-obsolete';
  return [
    'gl-backend',
    darwin ? 'metal-backend' : 'vulkan-backend',
    'rfvp-engine',
    if (darwin || ffmpeg) 'ffmpeg',
    if (krkr) 'krkr-engine',
    if (siglus) 'siglus-engine',
    if (sena) 'sena-engine',
  ];
}

final class BuildOptions {
  BuildOptions({
    required this.target,
    required this.profile,
    required this.deviceOnly,
    required this.signOnly,
    required this.krkr,
    required this.siglus,
    this.sena = false,
    required this.katze,
    required this.artemisV2,
  });

  final String target;
  final String profile;
  final bool deviceOnly;
  final bool signOnly;
  final bool krkr;
  final bool siglus;
  final bool sena;
  final bool katze;
  final bool artemisV2;

  static BuildOptions parse(List<String> arguments) {
    var target = 'all';
    var profile = 'release';
    var deviceOnly = false;
    var signOnly = false;
    var krkr = false;
    var siglus = false;
    var sena = false;
    var katze = false;
    var artemisV2 = false;
    for (final argument in arguments) {
      switch (argument) {
        case '--debug':
          profile = 'debug';
        case '--profile':
          profile = 'profile';
        case '--release':
          profile = 'release';
        case '--device-only':
          deviceOnly = true;
        case '--sign-only':
          signOnly = true;
        case '--krkr':
          krkr = true;
        case '--sena':
          sena = true;
          break;
        case '--siglus':
          siglus = true;
        case '--katze':
          katze = true;
        case '--artemis-v2':
          artemisV2 = true;
        case 'all':
        case 'ios':
        case 'ios-obsolete':
        case 'macos':
        case 'android':
        case 'windows':
        case 'linux':
          target = argument;
        case '-h':
        case '--help':
          stdout.writeln(
            'Usage: dart run tool/build.dart '
            '[all|ios|ios-obsolete|macos|android|windows|linux] '
            '[--release|--profile|--debug] [--device-only] [--sign-only] [--krkr] [--siglus] [--sena] [--katze] [--artemis-v2]\n'
            '       dart run tool/build.dart --check-artemis-v2-bindings',
          );
          exit(0);
        default:
          throw UsageException('Unknown argument: $argument');
      }
    }
    if (katze && target != 'macos') {
      throw UsageException('--katze requires the macos target');
    }
    if (artemisV2 && target != 'macos') {
      throw UsageException('--artemis-v2 requires the macos target');
    }
    return BuildOptions(
      target: target,
      profile: profile,
      deviceOnly: deviceOnly,
      signOnly: signOnly,
      krkr: krkr,
      siglus: siglus,
      sena: sena,
      katze: katze,
      artemisV2: artemisV2,
    );
  }
}

final class BuildMetadata {
  const BuildMetadata(this.commit, this.version);
  final String commit;
  final String version;

  List<String> get dartDefines => <String>[
    '--dart-define=GIT_COMMIT=$commit',
    '--dart-define=APP_VERSION=$version',
  ];
}

/// Credentials and upload configuration that must never enter git.
///
/// Resolution order: process environment first, then the untracked
/// `tool/secrets.local.env` file (see `tool/secrets.example.env`).
final class BuildSecrets {
  const BuildSecrets({this.sentryDsn = '', this.sentryAuthToken = ''});

  final String sentryDsn;
  final String sentryAuthToken;

  List<String> get dartDefines => <String>[
    if (sentryDsn.isNotEmpty) '--dart-define=SENTRY_DSN=$sentryDsn',
  ];

  /// Extra environment for the Flutter build process; `sentry_dart_plugin`
  /// picks up `SENTRY_AUTH_TOKEN` for debug-symbol upload.
  Map<String, String> get environment => <String, String>{
    if (sentryAuthToken.isNotEmpty) 'SENTRY_AUTH_TOKEN': sentryAuthToken,
  };
}

BuildSecrets _loadSecrets(Directory project) {
  var values = <String, String>{};
  final file = File('${project.path}/tool/secrets.local.env');
  if (file.existsSync()) {
    for (final rawLine in file.readAsLinesSync()) {
      final line = rawLine.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      final separator = line.indexOf('=');
      if (separator <= 0) continue;
      final key = line.substring(0, separator).trim();
      var value = line.substring(separator + 1).trim();
      if (value.length >= 2 &&
          ((value.startsWith('"') && value.endsWith('"')) ||
              (value.startsWith("'") && value.endsWith("'")))) {
        value = value.substring(1, value.length - 1);
      }
      values[key] = value;
    }
  }
  // Environment variables win over the file.
  values = <String, String>{...values, ...Platform.environment};
  return BuildSecrets(
    sentryDsn: values['SENTRY_DSN'] ?? '',
    sentryAuthToken: values['SENTRY_AUTH_TOKEN'] ?? '',
  );
}

final class UsageException implements Exception {
  UsageException(this.message);
  final String message;
  @override
  String toString() => message;
}

void _requireKrkrSources() {
  for (final name in const <String>[
    'KRKRSDL3_SOURCE_DIR',
    'KRKRSDL3_BUILD_DIR',
    'VCPKG_ROOT',
  ]) {
    final path = Platform.environment[name];
    if (path == null || path.isEmpty || !Directory(path).existsSync()) {
      throw StateError('--krkr 需要有效的 $name');
    }
  }
}

Directory _findCore(Directory project) {
  final configured = Platform.environment['CORE_SRC'];
  final candidates = <Directory>[
    if (configured != null) Directory(configured),
    Directory('${project.parent.path}/art3m1s-core'),
    Directory('${Platform.environment['HOME']}/RustroverProjects/art3m1s-core'),
  ];
  return candidates.firstWhere(
    (candidate) => File('${candidate.path}/Cargo.toml').existsSync(),
    orElse: () => throw StateError(
      'art3m1s-core not found; set CORE_SRC to its checkout',
    ),
  );
}

String _flutterExecutable() {
  final root = Platform.environment['FLUTTER_ROOT'];
  if (root == null || root.isEmpty) return 'flutter';
  return Platform.isWindows ? '$root\\bin\\flutter.bat' : '$root/bin/flutter';
}

Future<BuildMetadata> _buildMetadata(Directory project) async {
  final commitResult = await Process.run('git', const <String>[
    'rev-parse',
    '--short',
    'HEAD',
  ], workingDirectory: project.path);
  final commit = commitResult.exitCode == 0
      ? '${commitResult.stdout}'.trim()
      : 'unknown';
  final pubspec = File('${project.path}/pubspec.yaml').readAsLinesSync();
  final versionLine = pubspec.firstWhere((line) => line.startsWith('version:'));
  final version = versionLine
      .substring('version:'.length)
      .trim()
      .split('+')
      .first;
  return BuildMetadata(commit, version);
}

List<String> _hostTargets() {
  if (Platform.isMacOS) {
    return const <String>['ios', 'macos', 'android'];
  }
  if (Platform.isWindows) return const <String>['windows', 'android'];
  if (Platform.isLinux) return const <String>['linux', 'android'];
  throw UnsupportedError('Unsupported build host: ${Platform.operatingSystem}');
}

void _ensureHostSupports(String target) {
  final supported = switch (target) {
    'ios' || 'ios-obsolete' || 'macos' => Platform.isMacOS,
    'windows' => Platform.isWindows,
    'linux' => Platform.isLinux,
    'android' => true,
    _ => false,
  };
  if (!supported) {
    throw UnsupportedError(
      '$target cannot be built on ${Platform.operatingSystem}',
    );
  }
}

Future<void> _buildNativeIos(
  Directory project,
  Directory core,
  Directory pfs,
  BuildOptions options,
) async {
  if (options.signOnly) {
    await _signNativeIosAppForTrollStore(project, profile: options.profile);
    return;
  }

  await _buildIosFfmpeg(project, options);

  final rustArgs = <String>[
    options.profile == 'debug' ? '--debug' : '--release',
  ];
  if (options.deviceOnly) {
    rustArgs.add('--device-only');
  }
  if (options.krkr) rustArgs.add('--krkr');
  if (options.siglus) rustArgs.add('--siglus');
  if (options.sena) rustArgs.add('--sena');
  await _run(
    '${project.path}/scripts/ios_build_rust.sh',
    rustArgs,
    workingDirectory: project,
    environment: <String, String>{'CORE_SRC': core.path, 'PFS_SRC': pfs.path},
  );

  final configuration = options.profile == 'debug' ? 'Debug' : 'Release';
  final derivedData = Directory('${project.path}/build/ios-native/DerivedData');
  final commonArgs = <String>[
    '-project',
    '${project.path}/native/ios/Art3m1sNative/Art3m1sNative.xcodeproj',
    '-scheme',
    'Art3m1sNative',
    '-configuration',
    configuration,
    '-derivedDataPath',
    derivedData.path,
    'CODE_SIGNING_ALLOWED=NO',
  ];

  await _run('xcodebuild', <String>[
    ...commonArgs,
    '-destination',
    'generic/platform=iOS',
    'build',
  ], workingDirectory: project);

  if (!options.deviceOnly) {
    await _run('xcodebuild', <String>[
      ...commonArgs,
      '-destination',
      'generic/platform=iOS Simulator',
      'ARCHS=arm64',
      'build',
    ], workingDirectory: project);
  }

  if (options.krkr) {
    _bundleKrkrIosResources(
      project,
      _nativeIosAppCandidates(project, options.profile),
      core: core,
      profile: options.profile,
    );
  }

  await _signNativeIosAppForTrollStore(project, profile: options.profile);
}

Future<void> _buildIosFfmpeg(Directory project, BuildOptions options) async {
  final devicePrefix = Directory(
    '${project.path}/.build/ffmpeg-ios/device/prefix',
  );
  if (_ffmpegIosReady(
    project,
    devicePrefix,
    includeSimulator: !options.deviceOnly,
  )) {
    stdout.writeln('FFmpeg build is up to date, reusing it.');
    return;
  }
  await _run('${project.path}/scripts/build_ffmpeg_ios.sh', <String>[
    if (options.deviceOnly) '--device-only',
  ], workingDirectory: project);
}

bool _ffmpegIosReady(
  Directory project,
  Directory devicePrefix, {
  required bool includeSimulator,
}) {
  const libraries = <String>[
    'avcodec',
    'avformat',
    'avutil',
    'swresample',
    'swscale',
  ];
  final prefixes = <Directory>[
    devicePrefix,
    if (includeSimulator)
      Directory('${project.path}/.build/ffmpeg-ios/simulator/prefix'),
  ];
  for (final prefix in prefixes) {
    for (final name in libraries) {
      if (!File('${prefix.path}/lib/lib$name.dylib').existsSync()) {
        return false;
      }
    }
  }
  final frameworks = Directory('${project.path}/ios/Frameworks');
  for (final name in libraries) {
    if (!Directory('${frameworks.path}/lib$name.xcframework').existsSync()) {
      return false;
    }
  }
  return true;
}

Future<void> _buildIosObsolete(
  Directory project,
  Directory core,
  Directory pfs,
  String flutter,
  BuildMetadata metadata,
  BuildSecrets secrets,
  BuildOptions options,
) async {
  if (options.signOnly) {
    await _signIosObsoleteAppForTrollStore(project, profile: options.profile);
    return;
  }
  final args = <String>[options.profile == 'release' ? '--release' : '--debug'];
  if (options.deviceOnly) args.add('--device-only');
  if (options.krkr) args.add('--krkr');
  if (options.siglus) args.add('--siglus');
  if (options.sena) args.add('--sena');
  await _run(
    '${project.path}/scripts/ios_build_rust.sh',
    args,
    workingDirectory: project,
    environment: <String, String>{'CORE_SRC': core.path, 'PFS_SRC': pfs.path},
  );
  await _run(
    flutter,
    <String>[
      'build',
      'ios',
      '--${options.profile}',
      '--no-codesign',
      ...metadata.dartDefines,
      ...secrets.dartDefines,
    ],
    workingDirectory: project,
    environment: secrets.environment,
  );
  if (options.krkr) {
    _bundleKrkrIosResources(
      project,
      _iosObsoleteAppCandidates(project, options.profile),
      core: core,
      profile: options.profile,
    );
  }
  await _signIosObsoleteAppForTrollStore(project, profile: options.profile);
}

void _bundleKrkrIosResources(
  Directory project,
  List<Directory> apps, {
  required Directory core,
  required String profile,
}) {
  final source = File(
    '${project.path}/ios/Frameworks/.ios-framework-build/krkr_host/Res/DroidSansFallback.ttf',
  );
  if (!source.existsSync() || apps.isEmpty) {
    throw StateError('KRKR iOS 上游资源或应用包缺失');
  }
  for (final app in apps) {
    final resources = Directory('${app.path}/Res')..createSync(recursive: true);
    source.copySync('${resources.path}/DroidSansFallback.ttf');
    final target = app.path.contains('iphonesimulator')
        ? 'aarch64-apple-ios-sim'
        : 'aarch64-apple-ios';
    final suffix = profile == 'release' ? 'release' : 'debug';
    _bundleKrkrLicenses(
      core,
      _findKrkrHost(
        core,
        'target/$target/$suffix/build',
        'libart3m1s_krkr_host.dylib',
      ),
      Directory('${app.path}/Licenses/KRKR'),
    );
  }
}

Future<void> _buildMacos(
  Directory project,
  Directory core,
  Directory pfs,
  String flutter,
  BuildMetadata metadata,
  BuildSecrets secrets,
  BuildOptions options,
) async {
  final krkrSource = Platform.environment['KRKRSDL3_SOURCE_DIR'];
  final prebuiltKatze = Platform.environment['KATZE_RUNTIME_DIR'] ?? '';
  final hasCompiler =
      Platform.environment['ARTEMIS_V2_HLSL_COMPILER_DIR']?.isNotEmpty ?? false;
  final hasDxvk =
      Platform.environment['ARTEMIS_V2_DXVK_RUNTIME_DIR']?.isNotEmpty ?? false;
  final bundleArtemisV2 = options.artemisV2 || hasDxvk;
  if (hasCompiler && !hasDxvk) {
    throw UsageException(
      'ARTEMIS_V2_HLSL_COMPILER_DIR requires ARTEMIS_V2_DXVK_RUNTIME_DIR',
    );
  }
  if (bundleArtemisV2) _checkArtemisV2Bindings(project, core);
  final ffmpegPrefix = Directory('${project.path}/.build/ffmpeg-macos/prefix');
  if (!_ffmpegMacosReady(ffmpegPrefix)) {
    await _run(
      '${project.path}/scripts/build_ffmpeg_macos.sh',
      const <String>[],
      workingDirectory: project,
    );
  }
  await _run(
    'cargo',
    <String>[
      'build',
      if (options.profile == 'release') '--release',
      '--features',
      <String>[
        ...coreFeaturesForTarget(
          'macos',
          krkr: options.krkr,
          siglus: options.siglus,
          sena: options.sena,
        ),
        if (options.katze || prebuiltKatze.isNotEmpty) 'katze-model-host',
      ].join(','),
      '--manifest-path',
      '${core.path}/Cargo.toml',
    ],
    workingDirectory: core,
    environment: <String, String>{
      'FFMPEG_DIR': ffmpegPrefix.path,
      if (options.krkr) 'ART3M1S_KRKR_REQUIRE_UPSTREAM': '1',
    },
  );
  await _run('cargo', <String>[
    'build',
    if (options.profile == 'release') '--release',
    '--manifest-path',
    '${pfs.path}/Cargo.toml',
  ], workingDirectory: pfs);

  final suffix = options.profile == 'release' ? 'release' : 'debug';
  File(
    '${core.path}/target/$suffix/libart3m1s_core.dylib',
  ).copySync('${project.path}/libart3m1s_core.dylib');
  File(
    '${pfs.path}/target/$suffix/libpfs_upk.dylib',
  ).copySync('${project.path}/libpfs_upk.dylib');
  for (final name in const <String>[
    'libavcodec.62.dylib',
    'libavformat.62.dylib',
    'libavutil.60.dylib',
    'libswresample.6.dylib',
    'libswscale.9.dylib',
  ]) {
    final source = File('${ffmpegPrefix.path}/lib/$name');
    if (!source.existsSync()) {
      throw StateError('missing FFmpeg library: ${source.path}');
    }
    source.copySync('${project.path}/$name');
  }
  await _run('${project.path}/scripts/build_angle.sh', const <String>[
    'macos',
  ], workingDirectory: project);
  final artemisRuntime = bundleArtemisV2
      ? await _buildArtemisV2Macos(project, core, ffmpegPrefix, suffix)
      : '';
  final katzeRuntime = options.katze
      ? await _buildKatzeMacos(
          project,
          core,
          ffmpegPrefix,
          suffix,
          artemisRuntime,
        )
      : prebuiltKatze;
  await _run(
    flutter,
    <String>[
      'build',
      'macos',
      '--${options.profile}',
      if (options.artemisV2) '--dart-define=ARTEMIS_V2=true',
      ...metadata.dartDefines,
      ...secrets.dartDefines,
    ],
    workingDirectory: project,
    environment: {
      ...secrets.environment,
      'ARTEMIS_V2_RUNTIME_DIR': artemisRuntime,
      'KATZE_RUNTIME_DIR': katzeRuntime,
    },
  );
  if (options.krkr) {
    await _bundleKrkrMacos(project, core, options.profile, krkrSource!);
  }
  if (bundleArtemisV2) {
    await _run('bash', [
      'tool/verify_artemis_v2_macos.sh',
      _macosApp(project, options.profile).path,
    ], workingDirectory: project);
  }
}

Directory _macosApp(Directory project, String profile) {
  final configuration = profile[0].toUpperCase() + profile.substring(1);
  return Directory(
    '${project.path}/build/macos/Build/Products/$configuration/art3m1s.app',
  );
}

void _checkArtemisV2Bindings(Directory project, Directory core) {
  const nativeCopies = {
    'art3m1s_core_v2.draft.h': 'doc/abi',
    'art3m1s_metal_host_v1.h': 'doc/abi',
    'art3m1s_media_host_v1.h': 'doc/abi',
    'ArtemisHostBridge.h': 'tools/host-bindings/swift',
    'ArtemisMacSession.swift': 'tools/host-bindings/swift',
    'ArtemisLegacyMedia.swift': 'tools/host-bindings/swift',
    'ArtemisFlutterHost.swift': 'tools/host-bindings/swift',
  };
  const dartCopies = {
    'artemis_flutter_session.dart': 'tools/host-bindings/flutter',
    'artemis_file_service.dart': 'tools/host-bindings/dart/lib',
    'artemis_media.dart': 'tools/host-bindings/dart/lib',
  };
  final copies = {
    for (final entry in nativeCopies.entries)
      'macos/Runner/ArtemisV2/${entry.key}': '${entry.value}/${entry.key}',
    for (final entry in dartCopies.entries)
      'lib/engine/backends/artemis/v2_sdk/${entry.key}':
          '${entry.value}/${entry.key}',
  };
  for (final MapEntry(key: destination, value: source) in copies.entries) {
    final canonical = File('${core.path}/$source');
    final bundled = File('${project.path}/$destination');
    if (!canonical.existsSync() ||
        !bundled.existsSync() ||
        canonical.readAsStringSync() != bundled.readAsStringSync()) {
      throw UsageException(
        'Artemis v2 binding mismatch: $destination must match $source from CORE_SRC',
      );
    }
  }
}

Future<String> _buildArtemisV2Macos(
  Directory project,
  Directory core,
  Directory ffmpegPrefix,
  String profile,
) async {
  final stage = Directory('${project.path}/.build/artemis-v2').absolute;
  stage.createSync(recursive: true);
  final target = '${stage.path}/target';
  for (final package in [
    'artemis-core',
    'artemis-metal-host',
    'artemis-media-host',
  ]) {
    await _run(
      'cargo',
      [
        'build',
        '--locked',
        if (profile == 'release') '--release',
        '--manifest-path',
        '${core.path}/crates/$package/Cargo.toml',
        '--target-dir',
        target,
      ],
      workingDirectory: core,
      environment: {
        if (package == 'artemis-media-host') 'FFMPEG_DIR': ffmpegPrefix.path,
      },
    );
  }
  final standalone = File('$target/$profile/libart3m1s_core.dylib');
  final bundled = standalone.copySync(
    '${stage.path}/libart3m1s_artemis_core.dylib',
  );
  File(
    '$target/$profile/libart3m1s_artemis_metal_host.dylib',
  ).copySync('${stage.path}/libart3m1s_artemis_metal_host.dylib');
  final media = File(
    '$target/$profile/libart3m1s_artemis_media_host.dylib',
  ).copySync('${stage.path}/libart3m1s_artemis_media_host.dylib');
  for (final artifact in [bundled, media]) {
    await _run('install_name_tool', [
      '-id',
      '@rpath/${artifact.uri.pathSegments.last}',
      artifact.path,
    ], workingDirectory: project);
  }
  return stage.path;
}

Future<String> _buildKatzeMacos(
  Directory project,
  Directory core,
  Directory ffmpegPrefix,
  String profile,
  String artemisRuntime,
) async {
  final source = Directory(
    Platform.environment['KATZE_SRC'] ?? '${project.parent.path}/KatzeSystem2',
  ).absolute;
  final manifest = File('${source.path}/crates/katze-system2-host/Cargo.toml');
  final license = File('${source.path}/LICENSE');
  if (!manifest.existsSync() || !license.existsSync()) {
    throw UsageException('Set KATZE_SRC to a KatzeSystem2 Host checkout');
  }
  final stage = Directory('${project.path}/.build/katze').absolute
    ..createSync(recursive: true);
  final target = '${source.path}/target';
  await _run('cargo', [
    'build',
    '--locked',
    if (profile == 'release') '--release',
    '--package',
    'katze-system2-host',
    '--features',
    'device-audio',
    '--target-dir',
    target,
  ], workingDirectory: source);
  File(
    '$target/$profile/libkatze_system2_host.dylib',
  ).copySync('${stage.path}/libkatze_system2_host.dylib');
  final notices = StringBuffer(license.readAsStringSync());
  for (final name in const [
    'sdl2-0.38.0/LICENSE',
    'sdl2-sys-0.38.0/LICENSE-MIT',
    'sdl2-sys-0.38.0/SDL/LICENSE.txt',
    'sdl2-sys-0.38.0/SDL/src/hidapi/LICENSE-bsd.txt',
    'sdl2-sys-0.38.0/SDL/src/video/yuv2rgb/LICENSE',
  ]) {
    notices
      ..writeln()
      ..writeln(name)
      ..writeln(File('${source.path}/licenses/$name').readAsStringSync());
  }
  File('${stage.path}/LICENSE-KatzeSystem2.txt').writeAsStringSync('$notices');

  const media = 'libart3m1s_artemis_media_host.dylib';
  if (artemisRuntime.isNotEmpty) {
    File('$artemisRuntime/$media').copySync('${stage.path}/$media');
  } else {
    final mediaTarget = '${project.path}/.build/artemis-v2/target';
    await _run(
      'cargo',
      [
        'build',
        '--locked',
        if (profile == 'release') '--release',
        '--manifest-path',
        '${core.path}/crates/artemis-media-host/Cargo.toml',
        '--target-dir',
        mediaTarget,
      ],
      workingDirectory: core,
      environment: {'FFMPEG_DIR': ffmpegPrefix.path},
    );
    File('$mediaTarget/$profile/$media').copySync('${stage.path}/$media');
  }
  return stage.path;
}

bool _ffmpegMacosReady(Directory prefix) => const <String>[
  'libavcodec.62.dylib',
  'libavformat.62.dylib',
  'libavutil.60.dylib',
  'libswresample.6.dylib',
  'libswscale.9.dylib',
].every((name) => File('${prefix.path}/lib/$name').existsSync());

Future<void> _bundleKrkrMacos(
  Directory project,
  Directory core,
  String profile,
  String upstreamSource,
) async {
  final suffix = profile == 'release' ? 'release' : 'debug';
  final builds = Directory('${core.path}/target/$suffix/build');
  final hosts =
      builds
          .listSync()
          .whereType<Directory>()
          .where(
            (dir) => dir.path
                .split(Platform.pathSeparator)
                .last
                .startsWith('art3m1s-krkr-'),
          )
          .map(
            (dir) => File(
              '${dir.path}/out/native-upstream/libart3m1s_krkr_host.dylib',
            ),
          )
          .where((file) => file.existsSync())
          .toList()
        ..sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
  if (hosts.isEmpty) {
    throw StateError('未找到真实 KRKR native-upstream 构建产物');
  }
  final nativeHost = hosts.first;
  final nativeResources = Directory('${nativeHost.parent.path}/Res');
  if (!nativeResources.existsSync()) {
    throw StateError('KRKR native-upstream 缺少 Res 资源目录');
  }

  final app = _macosApp(project, profile);
  if (!app.existsSync()) throw StateError('未找到 macOS 应用包: ${app.path}');
  final executableDir = Directory('${app.path}/Contents/MacOS');
  final bundledCore = File('${executableDir.path}/libart3m1s_core.dylib');
  final resourceDir = Directory('${app.path}/Contents/Resources/krkr')
    ..createSync(recursive: true);
  final bundledHost = nativeHost.copySync(
    '${executableDir.path}/libart3m1s_krkr_host.dylib',
  );
  await _run('/usr/bin/ditto', <String>[
    nativeResources.path,
    '${resourceDir.path}/Res',
  ], workingDirectory: project);
  File(
    '$upstreamSource/LICENSE',
  ).copySync('${resourceDir.path}/LICENSE-KRKRSDL3.txt');
  _krkrThirdPartyNotices(
    core,
  ).copySync('${resourceDir.path}/THIRD_PARTY_NOTICES.md');
  _bundleKrkrLicenses(
    core,
    nativeHost,
    Directory('${resourceDir.path}/Licenses'),
  );
  await _run('/usr/bin/install_name_tool', <String>[
    '-add_rpath',
    '@loader_path/../Frameworks',
    bundledCore.path,
  ], workingDirectory: project);
  await _run('/usr/bin/codesign', <String>[
    '--force',
    '--sign',
    '-',
    '--timestamp=none',
    bundledCore.path,
  ], workingDirectory: project);
  await _run('/usr/bin/codesign', <String>[
    '--force',
    '--sign',
    '-',
    '--timestamp=none',
    bundledHost.path,
  ], workingDirectory: project);
  await _run('/usr/bin/codesign', <String>[
    '--force',
    '--sign',
    '-',
    '--preserve-metadata=entitlements',
    '--timestamp=none',
    app.path,
  ], workingDirectory: project);
  final archive = '${app.parent.path}/art3m1s-krkr-macos-$profile.zip';
  await _run('/usr/bin/ditto', <String>[
    '-c',
    '-k',
    '--sequesterRsrc',
    '--keepParent',
    app.path,
    archive,
  ], workingDirectory: project);
  stdout.writeln('KRKR macOS package: $archive');
}

Future<void> _buildAndroid(
  Directory project,
  Directory core,
  Directory pfs,
  String flutter,
  BuildMetadata metadata,
  BuildSecrets secrets,
  BuildOptions options,
) async {
  final output = Directory('${project.path}/android/app/src/main/jniLibs');
  output.createSync(recursive: true);
  for (final crate in <Directory>[core, pfs]) {
    final isCore = crate.path == core.path;
    await _run(
      'cargo',
      <String>[
        'ndk',
        '-t',
        'arm64-v8a',
        '-o',
        output.path,
        'build',
        if (options.profile == 'release') '--release',
        // Android defaults omit KRKR; --krkr opts into the real upstream host.
        if (isCore) ...<String>[
          '--no-default-features',
          '--features',
          coreFeaturesForTarget(
            'android',
            krkr: options.krkr,
            siglus: options.siglus,
            sena: options.sena,
            ffmpeg: Platform.environment['FFMPEG_DIR']?.isNotEmpty ?? false,
          ).join(','),
        ],
        '--manifest-path',
        '${crate.path}/Cargo.toml',
      ],
      workingDirectory: crate,
      environment: <String, String>{
        if (isCore && options.krkr) 'ART3M1S_KRKR_REQUIRE_UPSTREAM': '1',
      },
    );
  }
  File? stagedFont;
  String? krkrJavaDir;
  Directory? stagedLicenses;
  try {
    _bundleConfiguredFfmpeg(Directory('${output.path}/arm64-v8a'));
    if (options.krkr) {
      final host = _findKrkrHost(
        core,
        'target/aarch64-linux-android/${options.profile == 'release' ? 'release' : 'debug'}/build',
        'libart3m1s_krkr_host.so',
      );
      host.copySync('${output.path}/arm64-v8a/libart3m1s_krkr_host.so');
      final installed = _krkrVcpkgInstalled(host);
      final sdl = File('$installed/arm64-android/lib/libSDL3.so');
      if (!sdl.existsSync()) {
        throw StateError('KRKR Android 缺少 libSDL3.so: ${sdl.path}');
      }
      sdl.copySync('${output.path}/arm64-v8a/libSDL3.so');
      _copySharedLibraries(
        Directory('$installed/arm64-android/lib'),
        Directory('${output.path}/arm64-v8a'),
      );
      // SDL's JNI ABI is versioned together with libSDL3.so. Never use the
      // KRKRSDL3 checkout's copied Java sources: they can be a different SDL.
      final upstreamJava = _krkrSdl3JavaSource(installed);
      final stagedJava = Directory(
        '${project.path}/.build/krkr-android-java/org/libsdl/app',
      );
      if (stagedJava.existsSync()) stagedJava.deleteSync(recursive: true);
      stagedJava.createSync(recursive: true);
      for (final file in upstreamJava.listSync().whereType<File>()) {
        if (!file.path.endsWith('.java')) continue;
        final destination = File(
          '${stagedJava.path}/${file.uri.pathSegments.last}',
        );
        if (file.uri.pathSegments.last == 'SDLActivity.java') {
          destination.writeAsStringSync(
            file
                .readAsStringSync()
                .replaceAll(
                  'import androidx.appcompat.app.AppCompatActivity;',
                  '',
                )
                .replaceAll('extends AppCompatActivity', 'extends Activity'),
          );
        } else {
          file.copySync(destination.path);
        }
      }
      krkrJavaDir = '${project.path}/.build/krkr-android-java';
      final asset = File(
        '${project.path}/android/app/src/main/assets/DroidSansFallback.ttf',
      );
      if (asset.existsSync()) {
        throw StateError('KRKR asset 已存在，拒绝覆盖: ${asset.path}');
      }
      asset.parent.createSync(recursive: true);
      File(
        '${host.parent.path}/Res/DroidSansFallback.ttf',
      ).copySync(asset.path);
      stagedFont = asset;
      final licenses = Directory(
        '${project.path}/android/app/src/main/assets/krkr_licenses',
      );
      if (licenses.existsSync()) throw StateError('KRKR 许可证资源已存在，拒绝覆盖');
      stagedLicenses = licenses;
      _bundleKrkrLicenses(core, host, licenses);
    }
    final buildEnvironment = <String, String>{...secrets.environment};
    if (krkrJavaDir != null) {
      buildEnvironment['ART3M1S_KRKR_ANDROID_JAVA_DIR'] = krkrJavaDir;
    }
    await _run(
      flutter,
      <String>[
        'build',
        'apk',
        '--${options.profile}',
        '--target-platform=android-arm64',
        ...metadata.dartDefines,
        ...secrets.dartDefines,
      ],
      workingDirectory: project,
      environment: buildEnvironment,
    );
  } finally {
    stagedFont?.deleteSync();
    if (stagedLicenses?.existsSync() == true) {
      stagedLicenses!.deleteSync(recursive: true);
    }
  }
}

Future<void> _buildWindows(
  Directory project,
  Directory core,
  Directory pfs,
  String flutter,
  BuildMetadata metadata,
  BuildSecrets secrets,
  BuildOptions options,
) async {
  await _buildHostRust(
    core,
    pfs,
    options.profile,
    krkr: options.krkr,
    siglus: options.siglus,
    sena: options.sena,
  );
  await _run(
    flutter,
    <String>[
      'build',
      'windows',
      '--${options.profile}',
      ...metadata.dartDefines,
      ...secrets.dartDefines,
    ],
    workingDirectory: project,
    environment: secrets.environment,
  );
  final bundle = _findDirectory(
    Directory('${project.path}/build/windows'),
    options.profile == 'release' ? 'Release' : 'Debug',
  );
  final suffix = options.profile == 'release' ? 'release' : 'debug';
  File(
    '${core.path}/target/$suffix/art3m1s_core.dll',
  ).copySync('${bundle.path}/art3m1s_core.dll');
  File(
    '${pfs.path}/target/$suffix/pfs_upk.dll',
  ).copySync('${bundle.path}/pfs_upk.dll');
  if (options.krkr) {
    _bundleKrkrDesktop(core, bundle, profile: options.profile, windows: true);
  }
  _bundleConfiguredFfmpeg(bundle, windows: true);
}

Future<void> _buildLinux(
  Directory project,
  Directory core,
  Directory pfs,
  String flutter,
  BuildMetadata metadata,
  BuildSecrets secrets,
  BuildOptions options,
) async {
  await _buildHostRust(
    core,
    pfs,
    options.profile,
    krkr: options.krkr,
    siglus: options.siglus,
    sena: options.sena,
  );
  await _run(
    flutter,
    <String>[
      'build',
      'linux',
      '--${options.profile}',
      ...metadata.dartDefines,
      ...secrets.dartDefines,
    ],
    workingDirectory: project,
    environment: secrets.environment,
  );
  final bundle = _findDirectory(
    Directory('${project.path}/build/linux'),
    'bundle',
  );
  final lib = Directory('${bundle.path}/lib')..createSync(recursive: true);
  final suffix = options.profile == 'release' ? 'release' : 'debug';
  File(
    '${core.path}/target/$suffix/libart3m1s_core.so',
  ).copySync('${lib.path}/libart3m1s_core.so');
  File(
    '${pfs.path}/target/$suffix/libpfs_upk.so',
  ).copySync('${lib.path}/libpfs_upk.so');
  if (options.krkr) {
    _bundleKrkrDesktop(
      core,
      lib,
      profile: options.profile,
      windows: false,
      resourceRoot: bundle,
    );
  }
  _bundleConfiguredFfmpeg(lib);
}

Future<void> _buildHostRust(
  Directory core,
  Directory pfs,
  String profile, {
  required bool krkr,
  required bool siglus,
  bool sena = false,
}) async {
  for (final crate in <Directory>[core, pfs]) {
    await _run(
      'cargo',
      <String>[
        'build',
        if (profile == 'release') '--release',
        if (crate.path == core.path) ...[
          '--no-default-features',
          '--features',
          coreFeaturesForTarget(
            Platform.operatingSystem,
            krkr: krkr,
            siglus: siglus,
            sena: sena,
            ffmpeg: Platform.environment['FFMPEG_DIR']?.isNotEmpty ?? false,
          ).join(','),
        ],
        '--manifest-path',
        '${crate.path}/Cargo.toml',
      ],
      workingDirectory: crate,
      environment: <String, String>{
        if (krkr && crate.path == core.path)
          'ART3M1S_KRKR_REQUIRE_UPSTREAM': '1',
      },
    );
  }
}

void _bundleKrkrDesktop(
  Directory core,
  Directory bundle, {
  required String profile,
  required bool windows,
  Directory? resourceRoot,
}) {
  final suffix = profile == 'release' ? 'release' : 'debug';
  final name = windows ? 'art3m1s_krkr_host.dll' : 'libart3m1s_krkr_host.so';
  final host = _findKrkrHost(core, 'target/$suffix/build', name);
  host.copySync('${bundle.path}/$name');
  final resources = Directory('${host.parent.path}/Res');
  if (!File('${resources.path}/DroidSansFallback.ttf').existsSync()) {
    throw StateError('KRKR native-upstream 缺少 Res 资源目录');
  }
  final resourceOutput = Directory('${(resourceRoot ?? bundle).path}/Res')
    ..createSync(recursive: true);
  File(
    '${resources.path}/DroidSansFallback.ttf',
  ).copySync('${resourceOutput.path}/DroidSansFallback.ttf');
  final source = Platform.environment['KRKRSDL3_SOURCE_DIR']!;
  File(
    '$source/LICENSE',
  ).copySync('${(resourceRoot ?? bundle).path}/LICENSE-KRKRSDL3.txt');
  _krkrThirdPartyNotices(
    core,
  ).copySync('${(resourceRoot ?? bundle).path}/THIRD_PARTY_NOTICES.md');
  _bundleKrkrLicenses(
    core,
    host,
    Directory('${(resourceRoot ?? bundle).path}/Licenses/KRKR'),
  );
  if (windows) {
    final binaries = Directory('${_krkrVcpkgInstalled(host)}/x64-windows/bin');
    if (!binaries.existsSync()) throw StateError('KRKR Windows vcpkg bin 缺失');
    for (final file in binaries.listSync().whereType<File>()) {
      final basename = file.uri.pathSegments.last;
      if (basename.toLowerCase().endsWith('.dll')) {
        file.copySync('${bundle.path}/$basename');
      }
    }
  } else {
    _copySharedLibraries(
      Directory('${_krkrVcpkgInstalled(host)}/x64-linux/lib'),
      bundle,
    );
  }
}

void _bundleConfiguredFfmpeg(Directory destination, {bool windows = false}) {
  final prefix = Platform.environment['FFMPEG_DIR'];
  if (prefix == null || prefix.isEmpty) return;
  final bin = Directory('$prefix/bin');
  _copySharedLibraries(
    windows && bin.existsSync() ? bin : Directory('$prefix/lib'),
    destination,
    windows: windows,
  );
}

File _krkrThirdPartyNotices(Directory core) {
  const notice = 'art3m1s-krkr/THIRD_PARTY_NOTICES.md';
  final moved = File('${core.path}/crates/engines/$notice');
  return moved.existsSync() ? moved : File('${core.path}/crates/$notice');
}

void _bundleKrkrLicenses(Directory core, File host, Directory destination) {
  final cache = File('${host.parent.path}/CMakeCache.txt').readAsStringSync();
  final triplet = RegExp(
    r'^VCPKG_TARGET_TRIPLET:[^=]+=(.+)$',
    multiLine: true,
  ).firstMatch(cache)?.group(1)?.trim();
  if (triplet == null) throw StateError('KRKR CMake cache 缺少目标 triplet');
  final share = Directory('${_krkrVcpkgInstalled(host)}/$triplet/share');
  if (!share.existsSync()) throw StateError('KRKR 原生依赖许可证目录缺失');
  destination.createSync(recursive: true);
  File(
    '${Platform.environment['KRKRSDL3_SOURCE_DIR']!}/LICENSE',
  ).copySync('${destination.path}/KRKRSDL3.txt');
  _krkrThirdPartyNotices(
    core,
  ).copySync('${destination.path}/THIRD_PARTY_NOTICES.md');
  for (final package in share.listSync().whereType<Directory>()) {
    final copyright = File('${package.path}/copyright');
    if (copyright.existsSync()) {
      copyright.copySync(
        '${destination.path}/${package.uri.pathSegments.where((s) => s.isNotEmpty).last}.txt',
      );
    }
  }
}

void _copySharedLibraries(
  Directory source,
  Directory destination, {
  bool windows = false,
}) {
  if (!source.existsSync()) throw StateError('缺少原生依赖目录: ${source.path}');
  destination.createSync(recursive: true);
  final pattern = windows
      ? RegExp(r'\.dll$', caseSensitive: false)
      : RegExp(r'\.so(?:\.[0-9.]+)?$');
  for (final entity in source.listSync()) {
    final name = entity.uri.pathSegments.last;
    if (pattern.hasMatch(name) && File(entity.path).existsSync()) {
      File(entity.path).copySync('${destination.path}/$name');
    }
  }
}

File _findKrkrHost(Directory core, String buildPath, String name) {
  final builds = Directory('${core.path}/$buildPath');
  final hosts =
      builds
          .listSync()
          .whereType<Directory>()
          .where(
            (dir) => dir.uri.pathSegments
                .where((segment) => segment.isNotEmpty)
                .last
                .startsWith('art3m1s-krkr-'),
          )
          .map((dir) => File('${dir.path}/out/native-upstream/$name'))
          .where((file) => file.existsSync())
          .toList()
        ..sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
  if (hosts.isEmpty) throw StateError('未找到真实 KRKR native-upstream 构建产物: $name');
  return hosts.first;
}

String _krkrVcpkgInstalled(File host) {
  final cache = File('${host.parent.path}/CMakeCache.txt');
  if (!cache.existsSync()) throw StateError('KRKR CMakeCache.txt 缺失');
  for (final line in cache.readAsLinesSync()) {
    if (line.startsWith('VCPKG_INSTALLED_DIR:PATH=')) {
      return line.substring('VCPKG_INSTALLED_DIR:PATH='.length);
    }
  }
  throw StateError('KRKR vcpkg installed dir 未记录在 CMake cache');
}

Directory _krkrSdl3JavaSource(String installed) {
  final vcpkg = Platform.environment['VCPKG_ROOT']!;
  final packageInfo = Directory('$installed/vcpkg/info');
  if (!packageInfo.existsSync()) {
    throw StateError('SDL3 vcpkg 安装元数据缺失: ${packageInfo.path}');
  }
  final versions = packageInfo
      .listSync()
      .whereType<File>()
      .map((file) => file.uri.pathSegments.last)
      .where(
        (name) =>
            name.startsWith('sdl3_') && name.endsWith('_arm64-android.list'),
      )
      .map(
        (name) => name.substring(
          'sdl3_'.length,
          name.length - '_arm64-android.list'.length,
        ),
      )
      .toList();
  if (versions.length != 1) {
    throw StateError('无法确定已安装 SDL3 arm64-android 的唯一版本');
  }
  final version = versions.single;
  final sources = Directory('$vcpkg/buildtrees/sdl3/src');
  if (!sources.existsSync()) {
    throw StateError('SDL3 vcpkg 源码缺失；请先安装 arm64-android 依赖');
  }
  final activities = sources
      .listSync(recursive: true, followLinks: false)
      .whereType<File>()
      .where(
        (file) =>
            file.path.contains(version) &&
            file.path.endsWith(
              '/android-project/app/src/main/java/org/libsdl/app/SDLActivity.java',
            ),
      )
      .toList();
  if (activities.isEmpty) {
    throw StateError('找不到与 libSDL3.so 同版本 ($version) 的 Android Java 源码');
  }
  return activities.first.parent;
}

Directory _findDirectory(Directory root, String basename) {
  final matches = root
      .listSync(recursive: true, followLinks: false)
      .whereType<Directory>()
      .where(
        (directory) =>
            directory.uri.pathSegments
                .where((segment) => segment.isNotEmpty)
                .last ==
            basename,
      )
      .toList();
  if (matches.isEmpty) {
    throw StateError('$basename output directory not found under ${root.path}');
  }
  matches.sort((a, b) => a.path.length.compareTo(b.path.length));
  return matches.first;
}

List<Directory> _nativeIosAppCandidates(Directory project, String profile) {
  final configuration = profile == 'debug' ? 'Debug' : 'Release';
  final path =
      '${project.path}/build/ios-native/DerivedData/Build/Products/'
      '$configuration-iphoneos/Art3m1sNative.app';
  return Directory(path).existsSync() ? <Directory>[Directory(path)] : const [];
}

Future<void> _signNativeIosAppForTrollStore(
  Directory project, {
  required String profile,
}) async {
  final apps = _nativeIosAppCandidates(project, profile);
  if (apps.isEmpty) {
    throw StateError(
      'No $profile Art3m1sNative.app found under '
      '${project.path}/build/ios-native/DerivedData',
    );
  }
  await _run('/usr/bin/python3', <String>[
    '${project.path}/tool/package_ios_ipa.py',
    apps.first.path,
    '${project.path}/build/ios/Art3m1s-trollstore.ipa',
  ], workingDirectory: project);
}

List<Directory> _iosObsoleteAppCandidates(Directory project, String profile) {
  final ordered = <String>[
    if (profile == 'profile')
      '${project.path}/build/ios/Profile-iphoneos/Runner.app'
    else if (profile == 'debug')
      '${project.path}/build/ios/Debug-iphoneos/Runner.app'
    else
      '${project.path}/build/ios/Release-iphoneos/Runner.app',
    '${project.path}/build/ios/iphoneos/Runner.app',
  ];
  final seen = <String>{};
  return [
    for (final path in ordered)
      if (seen.add(path) && Directory(path).existsSync()) Directory(path),
  ];
}

Future<void> _signIosObsoleteAppForTrollStore(
  Directory project, {
  required String profile,
}) async {
  final apps = _iosObsoleteAppCandidates(project, profile);
  if (apps.isEmpty) {
    throw StateError(
      'No $profile Runner.app found under ${project.path}/build/ios',
    );
  }
  await _run('/usr/bin/python3', <String>[
    '${project.path}/tool/package_ios_ipa.py',
    apps.first.path,
    '${project.path}/build/ios-obsolete/Art3m1s-obsolete-trollstore.ipa',
  ], workingDirectory: project);
}

Future<void> _run(
  String executable,
  List<String> arguments, {
  required Directory workingDirectory,
  Map<String, String> environment = const <String, String>{},
}) async {
  stdout.writeln('+ $executable ${arguments.join(' ')}');
  final process = await Process.start(
    executable,
    arguments,
    workingDirectory: workingDirectory.path,
    environment: <String, String>{...Platform.environment, ...environment},
    mode: ProcessStartMode.inheritStdio,
    runInShell: Platform.isWindows,
  );
  final exitCode = await process.exitCode;
  if (exitCode != 0) {
    throw ProcessException(
      executable,
      arguments,
      'exit code $exitCode',
      exitCode,
    );
  }
}
