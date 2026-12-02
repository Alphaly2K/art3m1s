import 'dart:io';

class EthornellInstallation {
  const EthornellInstallation._();

  static bool detects(Iterable<FileSystemEntity> entries) {
    for (final file in entries.whereType<File>()) {
      if (file.uri.pathSegments.last.toLowerCase() != 'system.arc') continue;
      try {
        final input = file.openSync();
        try {
          final header = String.fromCharCodes(input.readSync(12));
          if (header.startsWith('PackFile') ||
              header.startsWith('BURIKO ARC20')) {
            return true;
          }
        } finally {
          input.closeSync();
        }
      } on FileSystemException {
        continue;
      }
    }
    return false;
  }
}
