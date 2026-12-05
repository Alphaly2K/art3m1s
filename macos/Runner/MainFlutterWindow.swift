import Cocoa
import CoreVideo
import FlutterMacOS
import IOSurface
import macos_window_utils

class MainFlutterWindow: NSWindow {
  private var sharedTextureHost: Art3m1sSharedTextureHost?
  private var gaplessBgm: GaplessBgmHost?
  private var artemisV2: ArtemisFlutterHost?
  private var fullScreenLocked = false
  private var fullScreenTransition: UUID?

  override func toggleFullScreen(_ sender: Any?) {
    if !fullScreenLocked { super.toggleFullScreen(sender) }
  }

  override func cancelOperation(_ sender: Any?) {
    if fullScreenLocked || styleMask.contains(.fullScreen) { return }
    super.cancelOperation(sender)
  }

  override func zoom(_ sender: Any?) {
    if !fullScreenLocked { super.zoom(sender) }
  }

  override func miniaturize(_ sender: Any?) {
    if !fullScreenLocked { super.miniaturize(sender) }
  }

  private func registerDesktopWindow(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "art3m1s/desktop_window", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self, let value = call.arguments as? Bool else {
        result(FlutterError(code: "invalid_window_request", message: nil, details: nil))
        return
      }
      switch call.method {
      case "setFullScreenLocked":
        self.fullScreenLocked = value
        result(nil)
      case "setFullScreen":
        self.setShellFullScreen(value, result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func setShellFullScreen(_ value: Bool, result: @escaping FlutterResult) {
    guard fullScreenTransition == nil else {
      result(FlutterError(code: "fullscreen_transition_pending", message: nil, details: nil))
      return
    }
    guard styleMask.contains(.fullScreen) != value else {
      result(nil)
      return
    }

    // Wait for AppKit to restore the frame before permitting another transition.
    let transition = UUID()
    fullScreenTransition = transition
    let center = NotificationCenter.default
    let name = value ? NSWindow.didEnterFullScreenNotification : NSWindow.didExitFullScreenNotification
    let observer = center.addObserver(forName: name, object: self, queue: .main) { [weak self] _ in
      guard let self, self.fullScreenTransition == transition else { return }
      self.fullScreenTransition = nil
      result(nil)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
      center.removeObserver(observer)
      guard let self, self.fullScreenTransition == transition else { return }
      self.fullScreenTransition = nil
      result(FlutterError(code: "fullscreen_transition_timeout", message: nil, details: nil))
    }
    super.toggleFullScreen(nil)
  }

  private func registerUpscaling(messenger: FlutterBinaryMessenger, registry: FlutterTextureRegistry) {
    let channel = FlutterMethodChannel(name: "art3m1s/upscaling", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self, weak registry] call, result in
      guard call.method == "configure" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let self, let args = call.arguments as? [String: Any],
            let textureId = args["textureId"] as? Int64, let anime4k = args["anime4k"] as? Bool,
            let width = args["width"] as? Int, let height = args["height"] as? Int else {
        result(FlutterError(code: "invalid_upscaling_request", message: nil, details: nil))
        return
      }
      let texture = self.sharedTextureHost?.texture(id: textureId) ??
        self.artemisV2?.texture(id: textureId) as? Art3m1sSharedTexture
      guard let texture else {
        result(false)
        return
      }
      do {
        try texture.configureUpscaling(anime4k: anime4k, width: width, height: height)
        registry?.textureFrameAvailable(textureId)
        result(true)
      } catch {
        result(FlutterError(code: "upscaling_failed", message: error.localizedDescription, details: nil))
      }
    }
  }

  override func awakeFromNib() {
    let windowFrame = self.frame
    let macOSWindowUtilsViewController = MacOSWindowUtilsViewController()
    self.contentViewController = macOSWindowUtilsViewController
    self.setFrame(windowFrame, display: true)

    // 在窗口首次显示前同步配置外观，避免启动瞬间闪过一个
    // 未隐藏标题栏的默认窗口（Dart 侧配置是异步的，赶不上首帧）。
    self.titlebarAppearsTransparent = true
    self.titleVisibility = .hidden
    self.styleMask.insert(.fullSizeContentView)

    // macos_ui 的现代窗口外观：原生毛玻璃背景 + 侧栏 vibrancy。
    MainFlutterWindowManipulator.start(mainFlutterWindow: self)

    RegisterGeneratedPlugins(registry: macOSWindowUtilsViewController.flutterViewController)
    let textureRegistrar = macOSWindowUtilsViewController.flutterViewController.registrar(
      forPlugin: "Art3m1sSharedTexture"
    )
    gaplessBgm = GaplessBgmHost(messenger: textureRegistrar.messenger)
    registerDesktopWindow(messenger: textureRegistrar.messenger)
    KrkrProjectFiles.register(messenger: textureRegistrar.messenger)
    registerUpscaling(messenger: textureRegistrar.messenger, registry: textureRegistrar.textures)
    sharedTextureHost = Art3m1sSharedTextureHost(registrar: textureRegistrar)
    if let directory = Bundle.main.executableURL?.deletingLastPathComponent() {
      let core = directory.appendingPathComponent("libart3m1s_artemis_core.dylib").path
      let metal = directory.appendingPathComponent("libart3m1s_artemis_metal_host.dylib").path
      let media = directory.appendingPathComponent("libart3m1s_artemis_media_host.dylib").path
      let frameworks = Bundle.main.privateFrameworksURL
      let dxvk = frameworks?.appendingPathComponent("libart3m1s_artemis_dxvk_host.dylib").path
      if FileManager.default.fileExists(atPath: core) {
        let host = ArtemisFlutterHost(registry: textureRegistrar.textures, corePath: core, metalPath: metal,
          mediaPath: FileManager.default.fileExists(atPath: media) ? media : nil,
          angleDirectory: directory.path,
          dxvkDirectory: dxvk.flatMap { FileManager.default.fileExists(atPath: $0) ? frameworks?.path : nil },
          makeTexture: { try Art3m1sSharedTexture(width: $0, height: $1) })
        host.register(messenger: textureRegistrar.messenger)
        artemisV2 = host
      }
    }
    super.awakeFromNib()
  }

}

private final class Art3m1sSharedTextureHost: NSObject {
  private let registry: FlutterTextureRegistry
  private var channel: FlutterMethodChannel?
  private var texture: Art3m1sSharedTexture?
  private var textureId: Int64?

  init(registrar: FlutterPluginRegistrar) {
    registry = registrar.textures
    super.init()
    let channel = FlutterMethodChannel(
      name: "moe.alphaly.art3m1s/shared_texture",
      binaryMessenger: registrar.messenger
    )
    self.channel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterError(code: "HOST_RELEASED", message: "Texture host was released", details: nil))
        return
      }
      switch call.method {
      case "create":
        guard
          let args = call.arguments as? [String: Any],
          let width = args["width"] as? Int,
          let height = args["height"] as? Int,
          width > 0,
          height > 0
        else {
          result(FlutterError(code: "INVALID_SIZE", message: "Invalid shared texture size", details: nil))
          return
        }
        do {
          result(try self.create(width: width, height: height))
        } catch {
          result(FlutterError(code: "CREATE_FAILED", message: error.localizedDescription, details: nil))
        }
      case "frameAvailable":
        if let textureId = self.textureId {
          self.registry.textureFrameAvailable(textureId)
        }
        result(nil)
      case "release":
        self.releaseTexture()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  deinit {
    releaseTexture()
  }

  private func create(width: Int, height: Int) throws -> [String: Int64] {
    releaseTexture()
    let texture = try Art3m1sSharedTexture(width: width, height: height)
    let textureId = registry.register(texture)
    // Flutter 3.44 assigns external texture IDs from zero. The public header's
    // historical "0 means failure" comment no longer matches the engine.
    self.texture = texture
    self.textureId = textureId
    return ["textureId": textureId, "kind": 2, "handle": texture.ioSurfaceAddress]
  }

  func texture(id: Int64) -> Art3m1sSharedTexture? {
    textureId == id ? texture : nil
  }

  private func releaseTexture() {
    if let textureId {
      registry.unregisterTexture(textureId)
    }
    textureId = nil
    texture = nil
  }
}

final class Art3m1sSharedTexture: NSObject, ArtemisFlutterTexture {
  let buffer: CVPixelBuffer
  let ioSurfaceAddress: Int64
  private let upscaleLock = NSLock()
  private var upscaler: GameTextureUpscaler?

  init(width: Int, height: Int) throws {
    let attributes: [CFString: Any] = [
      kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
      kCVPixelBufferMetalCompatibilityKey: true,
      kCVPixelBufferOpenGLCompatibilityKey: true,
    ]
    var buffer: CVPixelBuffer?
    let status = CVPixelBufferCreate(
      kCFAllocatorDefault,
      width,
      height,
      kCVPixelFormatType_32BGRA,
      attributes as CFDictionary,
      &buffer
    )
    guard status == kCVReturnSuccess, let buffer else {
      throw NSError(domain: "Art3m1s", code: Int(status), userInfo: [
        NSLocalizedDescriptionKey: "CVPixelBufferCreate failed: \(status)"
      ])
    }
    guard let surface = CVPixelBufferGetIOSurface(buffer) else {
      throw NSError(domain: "Art3m1s", code: 22, userInfo: [
        NSLocalizedDescriptionKey: "CVPixelBuffer has no IOSurface"
      ])
    }
    self.buffer = buffer
    let surfacePointer = unsafeBitCast(surface, to: UnsafeMutableRawPointer.self)
    ioSurfaceAddress = Int64(Int(bitPattern: surfacePointer))
    super.init()
  }

  func configureUpscaling(anime4k: Bool, width: Int, height: Int) throws {
    do {
      let replacement = try GameTextureUpscaler(buffer: buffer, anime4k: anime4k, target: (width, height))
      upscaleLock.withLock { upscaler = replacement }
      if let replacement {
        let size = replacement.outputSize
        NSLog("[Upscaling] Anime4K=\(anime4k) MetalFX=\(replacement.usesMetalFX) output=\(size.width)x\(size.height)")
      }
    } catch {
      upscaleLock.withLock { upscaler = nil }
      throw error
    }
  }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    upscaleLock.withLock {
      if let upscaler {
        do {
          return .passRetained(try upscaler.upscale())
        } catch GameTextureUpscaler.Failure.poolBusy {
          return .passRetained(buffer)
        } catch {
          NSLog("[Upscaling] Output unavailable: \(error)")
          self.upscaler = nil
        }
      }
      return .passRetained(buffer)
    }
  }
}
