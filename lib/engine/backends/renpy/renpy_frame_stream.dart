import 'dart:math' as math;
import 'dart:typed_data';

typedef RenpyFrame = ({int width, int height, Uint8List pixels});

/// Decodes RGBA frames (RNP1) and pause acknowledgments (RNS1).
final class RenpyFrameStream {
  RenpyFrameStream(this.onFrame, {this.onPaused});

  final void Function(RenpyFrame) onFrame;
  final void Function()? onPaused;
  final Uint8List _header = Uint8List(12);
  Uint8List? _pixels;
  int _offset = 0;
  int _width = 0;
  int _height = 0;

  void add(List<int> chunk) {
    var start = 0;
    while (start < chunk.length) {
      final target = _pixels ?? _header;
      final count = math.min(target.length - _offset, chunk.length - start);
      target.setRange(_offset, _offset + count, chunk, start);
      _offset += count;
      start += count;
      if (_offset != target.length) continue;

      _offset = 0;
      if (_pixels != null) {
        _pixels = null;
        onFrame((width: _width, height: _height, pixels: target));
      } else {
        final fields = ByteData.sublistView(_header);
        final type = fields.getUint32(0);
        if (type == 0x524e5331 && fields.getUint64(4) == 0) {
          onPaused?.call();
          continue;
        }
        if (type != 0x524e5031) {
          throw const FormatException('Invalid Ren’Py frame header');
        }
        _width = fields.getUint32(4, Endian.little);
        _height = fields.getUint32(8, Endian.little);
        if (_width < 1 || _height < 1 || _width > 4096 || _height > 4096) {
          throw const FormatException('Invalid Ren’Py frame dimensions');
        }
        _pixels = Uint8List(_width * _height * 4);
      }
    }
  }
}
