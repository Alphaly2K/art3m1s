import 'dart:io';

final class RenpyInstallation {
  const RenpyInstallation._(this.root, this.assets, this.application);

  final Directory root;
  final Directory assets;
  final Directory? application;

  /// Recognize a source project or the data directory of a desktop release.
  static RenpyInstallation? find(
    Directory root,
    List<FileSystemEntity> entries,
  ) {
    if (isApplicationBundle(root.path)) {
      if (!_hasAppMetadata(root)) return null;
      final resources = Directory.fromUri(
        root.uri.resolve('Contents/Resources/'),
      );
      final autorun = Directory.fromUri(resources.uri.resolve('autorun/'));
      for (final base in [autorun, resources]) {
        final assets = _gameDirectory(_children(base));
        if (assets != null) return RenpyInstallation._(root, assets, root);
      }
      return null;
    }
    final assets = _gameDirectory(entries);
    if (assets == null) return null;
    return RenpyInstallation._(root, assets, _adjacentApp(root, entries));
  }

  static bool isApplicationBundle(String path) =>
      _name(path).toLowerCase().endsWith('.app');

  // Cross-platform releases can keep the game directory outside the Mac app.
  static Directory? _adjacentApp(
    Directory root,
    List<FileSystemEntity> entries,
  ) {
    final apps = entries.whereType<Directory>().where((directory) {
      if (!isApplicationBundle(directory.path) || !_hasAppMetadata(directory)) {
        return false;
      }
      final name = _name(directory.path);
      return File.fromUri(
        root.uri.resolveUri(
          Uri(pathSegments: ['${name.substring(0, name.length - 4)}.py']),
        ),
      ).existsSync();
    }).toList();
    return apps.length == 1 ? apps.single : null;
  }

  static bool _hasAppMetadata(Directory bundle) => _children(bundle)
      .whereType<Directory>()
      .where((directory) => _name(directory.path) == 'Contents')
      .any(
        (contents) => _children(
          contents,
        ).whereType<File>().any((file) => _name(file.path) == 'Info.plist'),
      );

  static Directory? _gameDirectory(List<FileSystemEntity> entries) {
    for (final directory in entries.whereType<Directory>()) {
      if (_name(directory.path) == 'game' && _hasGameAssets(directory)) {
        return directory;
      }
    }
    return null;
  }

  static bool _hasGameAssets(Directory directory) {
    for (final entity in _children(directory)) {
      if (entity is File) {
        final name = _name(entity.path).toLowerCase();
        if (name.endsWith('.rpy') ||
            name.endsWith('.rpyc') ||
            name.endsWith('.rpa')) {
          return true;
        }
      } else if (entity is Directory && _hasGameAssets(entity)) {
        return true;
      }
    }
    return false;
  }

  static List<FileSystemEntity> _children(Directory directory) {
    try {
      return directory.listSync(followLinks: false);
    } on FileSystemException {
      return const [];
    }
  }

  static String _name(String path) => Uri.file(
    path,
  ).pathSegments.lastWhere((part) => part.isNotEmpty, orElse: () => '');

  static bool get canLaunch =>
      Platform.isMacOS || Platform.isWindows || Platform.isLinux;

  /// A packaged game uses its own copy of Ren'Py and its usual save directory.
  File? get packagedExecutable {
    if (Platform.isMacOS || !canLaunch) return null;
    final extension = Platform.isWindows ? '.exe' : '.sh';
    final runtime = Directory.fromUri(root.uri.resolve('renpy/'));
    if (!runtime.existsSync()) return null;
    final entries = root
        .listSync(followLinks: false)
        .whereType<File>()
        .toList();
    final scripts = {
      for (final file in entries)
        if (_name(file.path).toLowerCase().endsWith('.py'))
          _name(file.path).toLowerCase(),
    };
    final launchers = entries.where((file) {
      final name = _name(file.path).toLowerCase();
      if (!name.endsWith(extension)) return false;
      return scripts.contains(
        '${name.substring(0, name.length - extension.length)}.py',
      );
    }).toList();
    if (launchers.length == 1) return launchers.single;
    final folder = _name(root.path).toLowerCase();
    final exact = launchers.where(
      (file) => _name(file.path).toLowerCase() == '$folder$extension',
    );
    return exact.firstOrNull;
  }
}
