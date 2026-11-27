import CoreVideo
import Metal
import Foundation

final class Anime4kUpscaler {
  private final class Kernels: Sendable {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipelines: [MTLComputePipelineState]

    init() throws {
      guard let device = MTLCreateSystemDefaultDevice(),
            let queue = device.makeCommandQueue(),
            let url = Bundle.main.url(forResource: "Anime4K", withExtension: "msl") else {
        throw Failure.unavailable
      }
      self.device = device
      self.queue = queue
      let source = try String(contentsOf: url, encoding: .utf8)
      let library = try device.makeLibrary(source: source, options: nil)
      let names = (0..<4).map { "anime4k_conv_\($0)" } + ["anime4k_shuffle"]
      pipelines = try names.map {
        guard let function = library.makeFunction(name: $0) else { throw Failure.unavailable }
        return try device.makeComputePipelineState(function: function)
      }
    }
  }

  enum Failure: Error { case unavailable, allocation }

  private static let kernels = Result { try Kernels() }
  private let kernels: Kernels
  private let cache: CVMetalTextureCache
  private let pool: CVPixelBufferPool
  private let source: MTLTexture
  private let sourceImage: CVMetalTexture
  private let layers: [MTLTexture]

  init(buffer: CVPixelBuffer) throws {
    let kernels = try Self.kernels.get()
    self.kernels = kernels
    let width = CVPixelBufferGetWidth(buffer)
    let height = CVPixelBufferGetHeight(buffer)
    guard (1...8192).contains(width), (1...8192).contains(height) else { throw Failure.allocation }
    var cache: CVMetalTextureCache?
    guard CVMetalTextureCacheCreate(nil, nil, kernels.device, nil, &cache) == kCVReturnSuccess,
          let cache else { throw Failure.allocation }
    self.cache = cache
    (sourceImage, source) = try Self.texture(cache, buffer, usage: .shaderRead)
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
    descriptor.storageMode = .private
    descriptor.usage = [.shaderRead, .shaderWrite]
    layers = try (0..<2).map { _ in
      guard let texture = kernels.device.makeTexture(descriptor: descriptor) else { throw Failure.allocation }
      return texture
    }
    let attributes: [String: Any] = [
      kCVPixelBufferWidthKey as String: width * 2,
      kCVPixelBufferHeightKey as String: height * 2,
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
      kCVPixelBufferMetalCompatibilityKey as String: true,
      kCVPixelBufferIOSurfacePropertiesKey as String: [:],
    ]
    var pool: CVPixelBufferPool?
    guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess,
          let pool else { throw Failure.allocation }
    self.pool = pool
  }

  func upscale() throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    let limits = [kCVPixelBufferPoolAllocationThresholdKey as String: 4]
    guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limits as CFDictionary, &buffer)
            == kCVReturnSuccess, let buffer else { throw Failure.allocation }
    let (image, output) = try Self.texture(cache, buffer, usage: .shaderWrite)
    guard let command = kernels.queue.makeCommandBuffer() else { throw Failure.allocation }
    for (index, pipeline) in kernels.pipelines.enumerated() {
      guard let encode = command.makeComputeCommandEncoder() else { throw Failure.allocation }
      encode.setComputePipelineState(pipeline)
      let target: MTLTexture
      if index < 4 {
        target = layers[index % 2]
        encode.setTexture(index == 0 ? source : layers[(index - 1) % 2], index: 0)
        encode.setTexture(target, index: 1)
      } else {
        target = output
        encode.setTexture(source, index: 0)
        encode.setTexture(layers[1], index: 1)
        encode.setTexture(target, index: 2)
      }
      let width = pipeline.threadExecutionWidth
      encode.dispatchThreads(
        MTLSize(width: target.width, height: target.height, depth: 1),
        threadsPerThreadgroup: MTLSize(width: width, height: min(8, pipeline.maxTotalThreadsPerThreadgroup / width), depth: 1))
      encode.endEncoding()
    }
    withExtendedLifetime(image) {
      command.commit()
      command.waitUntilCompleted()
    }
    guard command.status == .completed else { throw command.error ?? Failure.unavailable }
    return buffer
  }

  private static func texture(_ cache: CVMetalTextureCache, _ buffer: CVPixelBuffer,
                              usage: MTLTextureUsage) throws -> (CVMetalTexture, MTLTexture) {
    var image: CVMetalTexture?
    let options = [kCVMetalTextureUsage as String: usage.rawValue] as CFDictionary
    guard CVMetalTextureCacheCreateTextureFromImage(
      nil, cache, buffer, options, .bgra8Unorm,
      CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), 0, &image) == kCVReturnSuccess,
      let image, let texture = CVMetalTextureGetTexture(image) else { throw Failure.allocation }
    return (image, texture)
  }
}
