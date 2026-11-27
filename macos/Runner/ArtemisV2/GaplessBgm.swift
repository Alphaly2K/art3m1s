import AVFoundation

final class GaplessBgm {
  private let engine: AVAudioEngine
  let player = AVAudioPlayerNode()

  init(engine: AVAudioEngine, intro: AVAudioPCMBuffer, loop: AVAudioPCMBuffer) {
    self.engine = engine
    engine.attach(player)
    engine.connect(player, to: engine.mainMixerNode, format: loop.format)
    player.scheduleBuffer(intro, at: nil, options: [])
    player.scheduleBuffer(loop, at: nil, options: .loops)
  }

  func play() throws {
    if !engine.isRunning { try engine.start() }
    player.play()
  }

  func close() {
    player.stop()
    engine.detach(player)
  }

  static func read(_ path: String) throws -> AVAudioPCMBuffer {
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
    guard file.length > 0, let capacity = AVAudioFrameCount(exactly: file.length),
          let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity)
    else { throw CocoaError(.fileReadCorruptFile) }
    try file.read(into: buffer)
    guard buffer.frameLength > 0 else { throw CocoaError(.fileReadCorruptFile) }
    return buffer
  }

  static func convert(_ source: AVAudioPCMBuffer, to format: AVAudioFormat) throws -> AVAudioPCMBuffer {
    if source.format == format { return source }
    let frames = ceil(Double(source.frameLength) * format.sampleRate / source.format.sampleRate)
    guard let capacity = AVAudioFrameCount(exactly: frames),
          let converter = AVAudioConverter(from: source.format, to: format),
          let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity)
    else { throw CocoaError(.fileReadCorruptFile) }
    var error: NSError?
    var supplied = false
    converter.primeMethod = .none
    let status = converter.convert(to: buffer, error: &error) { _, inputStatus in
      if supplied {
        inputStatus.pointee = .endOfStream
        return nil
      }
      supplied = true
      inputStatus.pointee = .haveData
      return source
    }
    if let error { throw error }
    guard status != .error, buffer.frameLength > 0 else { throw CocoaError(.fileReadCorruptFile) }
    return buffer
  }
}

#if canImport(FlutterMacOS)
import FlutterMacOS

final class GaplessBgmHost {
  private let engine = AVAudioEngine()
  private let preparation = DispatchQueue(label: "art3m1s.bgm.prepare", qos: .userInitiated)
  private var tracks: [Int: GaplessBgm] = [:]
  private var nextID = 0

  init(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "art3m1s/gapless_bgm", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterError(code: "audio_host_closed", message: nil, details: nil))
        return
      }
      self.handle(call, result: result)
    }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    if call.method == "open", let introPath = args["intro"] as? String,
       let loopPath = args["loop"] as? String {
      preparation.async {
        do {
          let loop = try GaplessBgm.read(loopPath)
          let intro = try GaplessBgm.convert(GaplessBgm.read(introPath), to: loop.format)
          DispatchQueue.main.async {
            self.nextID += 1
            self.tracks[self.nextID] = GaplessBgm(engine: self.engine, intro: intro, loop: loop)
            result(self.nextID)
          }
        } catch {
          DispatchQueue.main.async {
            result(FlutterError(code: "bgm_prepare_failed", message: error.localizedDescription, details: nil))
          }
        }
      }
      return
    }
    guard let id = args["id"] as? Int, let track = tracks[id] else {
      result(FlutterError(code: "invalid_bgm_request", message: nil, details: nil))
      return
    }
    switch call.method {
    case "play":
      do { try track.play() } catch {
        result(FlutterError(code: "bgm_play_failed", message: error.localizedDescription, details: nil))
        return
      }
    case "pause": track.player.pause()
    case "volume": track.player.volume = (args["value"] as? NSNumber)?.floatValue ?? 1
    case "pan": track.player.pan = (args["value"] as? NSNumber)?.floatValue ?? 0
    case "dispose":
      track.close()
      tracks.removeValue(forKey: id)
      if tracks.isEmpty { engine.stop() }
    default:
      result(FlutterMethodNotImplemented)
      return
    }
    result(nil)
  }
}
#endif
