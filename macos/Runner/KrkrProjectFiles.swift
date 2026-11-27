import Darwin
import FlutterMacOS
import Foundation

enum KrkrProjectFiles {
  private typealias Query = @convention(c) (
    UnsafeRawPointer?, UnsafePointer<CChar>?, UnsafeMutablePointer<UInt64>?
  ) -> Int32
  private typealias Read = @convention(c) (
    UnsafeRawPointer?, UnsafePointer<CChar>?, UInt64, UnsafeMutablePointer<UInt8>?,
    Int, UnsafeMutablePointer<Int>?
  ) -> Int32
  private typealias Emit = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> Void
  private typealias List = @convention(c) (
    UnsafeRawPointer?, UnsafePointer<CChar>?, UnsafeMutableRawPointer?, Emit?
  ) -> Int32

  static func register(messenger: FlutterBinaryMessenger) {
    FlutterMethodChannel(name: "art3m1s/krkr_project", binaryMessenger: messenger)
      .setMethodCallHandler { call, result in
        guard call.method == "fileCallbacks" else {
          result(FlutterMethodNotImplemented)
          return
        }
        result([
          unsafeBitCast(query, to: Int.self),
          unsafeBitCast(read, to: Int.self),
          unsafeBitCast(list, to: Int.self),
        ])
      }
  }

  private static func validComponent(_ name: String) -> Bool {
    !name.isEmpty && name != "." && name != ".." && name.rangeOfCharacter(
      from: CharacterSet(charactersIn: "/\\:>")
    ) == nil
  }

  private static func resolve(_ context: UnsafeRawPointer?, _ key: UnsafePointer<CChar>?) -> String? {
    guard let context, let key, let name = String(validatingUTF8: key) else { return nil }
    let root = String(cString: context.assumingMemoryBound(to: CChar.self))
    if name.isEmpty { return root }
    let components = name.components(separatedBy: "/")
    guard components.allSatisfy(validComponent) else { return nil }
    let files = FileManager.default
    var path = root
    for component in components {
      let exact = (path as NSString).appendingPathComponent(component)
      if files.fileExists(atPath: exact) {
        path = exact
      } else if let match = (try? files.contentsOfDirectory(atPath: path))?.sorted().first(where: {
        $0.caseInsensitiveCompare(component) == .orderedSame
      }) {
        path = (path as NSString).appendingPathComponent(match)
      } else {
        return nil
      }
    }
    guard let canonicalPath = realpath(path, nil) else { return nil }
    defer { free(canonicalPath) }
    let resolved = String(cString: canonicalPath)
    let prefix = root.hasSuffix("/") ? root : root + "/"
    return resolved.hasPrefix(prefix) ? resolved : nil
  }

  private static func fileStatus(_ path: String) -> stat? {
    var info = stat()
    guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
    return info
  }

  private static let query: Query = { context, key, size in
    guard let size else { return -1 }
    guard let path = resolve(context, key), let info = fileStatus(path) else { return 2 }
    size.pointee = UInt64(info.st_size)
    return 0
  }

  private static let read: Read = { context, key, offset, output, capacity, count in
    guard let output, let count, capacity >= 0, offset <= UInt64(Int64.max) else { return -1 }
    count.pointee = 0
    guard let path = resolve(context, key) else { return 2 }
    let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
    guard fd >= 0 else { return -3 }
    defer { Darwin.close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return 2 }
    var written: Int
    repeat {
      written = pread(fd, output, capacity, off_t(offset))
    } while written < 0 && errno == EINTR
    guard written >= 0 else { return -3 }
    count.pointee = written
    return 0
  }

  private static let list: List = { context, key, state, emit in
    guard let emit else { return -1 }
    guard let path = resolve(context, key),
          let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return 2 }
    for name in names.sorted() where validComponent(name) {
      if fileStatus((path as NSString).appendingPathComponent(name)) != nil {
        name.withCString { emit(state, $0) }
      }
    }
    return 0
  }
}
