import AVFoundation

@main
struct GaplessBgmTests {
  static func main() throws {
    let rate = 48000.0
    let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
    let engine = AVAudioEngine()
    try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)

    func buffer(_ frames: AVAudioFrameCount, _ sample: (Int) -> Float) -> AVAudioPCMBuffer {
      let result = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
      result.frameLength = frames
      for channel in 0..<Int(format.channelCount) {
        for i in 0..<Int(frames) { result.floatChannelData![channel][i] = sample(i) }
      }
      return result
    }

    let track = GaplessBgm(
      engine: engine,
      intro: buffer(413) { _ in 0.25 },
      loop: buffer(311) { Float(1 + $0) / 512 }
    )
    let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
    func render(_ count: AVAudioFrameCount) throws -> [Float] {
      for _ in 0..<8 {
        if try engine.renderOffline(count, to: output) == .success {
          precondition(output.frameLength == count)
          return Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(count)))
        }
      }
      fatalError("Offline rendering did not advance")
    }

    try track.play()
    var samples = try render(407)
    track.player.pause()
    let paused = try render(111)
    precondition(paused.allSatisfy { abs($0) < 0.001 })
    try track.play()
    samples += try render(512)
    samples += try render(512)
    for (i, sample) in samples.enumerated() {
      let expected: Float = i < 413 ? 0.25 : Float(1 + (i - 413) % 311) / 512
      precondition(abs(expected - sample) < 0.001, "BGM mismatch at sample \(i)")
    }
    track.close()
    let stopped = try render(128)
    precondition(stopped.allSatisfy { abs($0) < 0.001 })
    print("Gapless BGM intro, repeated loop, pause, resume and stop passed")
  }
}
