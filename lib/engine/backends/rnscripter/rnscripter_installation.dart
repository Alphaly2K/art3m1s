import 'dart:io';

class RnscripterInstallation {
  static const _scriptSuffixes = ['utf', 'utf.txt', 'txt'];
  static final _numbered = RegExp(r'^\d{1,2}\.(?:utf(?:\.txt)?|txt)$');
  static final _signature = RegExp(
    r'^\s*(\*define|\*start|game|nsa|ns2|setwindow|btndef|lsph?|textgosub)(?=[ \t,:;\r]|$)',
    multiLine: true,
    caseSensitive: false,
  );

  static bool detects(List<FileSystemEntity> entries) {
    final names = <String, List<File>>{};
    for (final file in entries.whereType<File>()) {
      final name = file.uri.pathSegments.last;
      final key = name.toLowerCase();
      if (key == 'nscript.dat' || _numbered.hasMatch(key)) {
        (names[key] ??= []).add(file);
      }
    }

    File? find(String name) {
      final files = names[name];
      if (files == null) return null;
      if (files.length == 1) return files.single;
      for (final file in files) {
        if (file.uri.pathSegments.last == name) return file;
      }
      throw const FormatException('Ambiguous script entry');
    }

    try {
      File? numbered;
      String? suffix;
      for (final candidate in _scriptSuffixes) {
        numbered = find('0.$candidate') ?? find('00.$candidate');
        if (numbered != null) {
          suffix = candidate;
          break;
        }
      }
      final entry = numbered ?? find('nscript.dat');
      if (entry == null) return false;
      var remaining = 256 * 1024;
      final matches = <String>{};
      bool scan(File file, {required bool encrypted}) {
        final reader = file.openSync();
        try {
          final bytes = reader.readSync(remaining);
          remaining -= bytes.length;
          final text = String.fromCharCodes(
            encrypted ? bytes.map((byte) => byte ^ 0x84) : bytes,
          );
          final script = text.startsWith('\u00ef\u00bb\u00bf')
              ? text.substring(3)
              : text;
          matches.addAll(
            _signature.allMatches(script).map((m) => m[1]!.toLowerCase()),
          );
          return (matches.contains('*define') &&
                  (matches.contains('game') || matches.contains('*start'))) ||
              (matches.contains('*start') &&
                  matches.any((token) => token != '*start' && token != 'game'));
        } finally {
          reader.closeSync();
        }
      }

      if (scan(entry, encrypted: suffix == null)) return true;
      if (suffix != null) {
        for (var index = 1; index < 100 && remaining > 0; index++) {
          final part =
              find('$index.$suffix') ??
              (index < 10 ? find('0$index.$suffix') : null);
          if (part != null && scan(part, encrypted: false)) return true;
        }
      }
    } on FileSystemException {
      return false;
    } on FormatException {
      return false;
    }
    return false;
  }
}
