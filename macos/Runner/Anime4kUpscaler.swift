import CoreVideo
import Foundation
import Metal
import MetalFX

final class GameTextureUpscaler {
  private final class MetalContext: Sendable {
    let device: MTLDevice
    let queue: MTLCommandQueue

    init() throws {
      guard let device = MTLCreateSystemDefaultDevice(),
            let queue = device.makeCommandQueue() else { throw Failure.unavailable }
      self.device = device
      self.queue = queue
    }
  }

  private struct SpatialPass {
    let inputUsage: MTLTextureUsage
    let output: MTLTexture
    let encode: (MTLTexture, MTLCommandBuffer) -> Void

    static func make(device: MTLDevice, input: Size, output: Size) throws -> Self? {
      guard #available(macOS 13.0, *),
            output.width > input.width, output.height > input.height,
            MTLFXSpatialScalerDescriptor.supportsDevice(device) else { return nil }
      let descriptor = MTLFXSpatialScalerDescriptor()
      descriptor.inputWidth = input.width
      descriptor.inputHeight = input.height
      descriptor.outputWidth = output.width
      descriptor.outputHeight = output.height
      descriptor.colorTextureFormat = .bgra8Unorm
      descriptor.outputTextureFormat = .bgra8Unorm
      descriptor.colorProcessingMode = .perceptual
      guard let scaler = descriptor.makeSpatialScaler(device: device) else { return nil }
      scaler.inputContentWidth = input.width
      scaler.inputContentHeight = input.height
      let target = try makeTexture(device, size: output, format: .bgra8Unorm, usage: scaler.outputTextureUsage)
      return Self(inputUsage: scaler.colorTextureUsage, output: target) { source, command in
        scaler.colorTexture = source
        scaler.outputTexture = target
        scaler.encode(commandBuffer: command)
      }
    }
  }

  enum Failure: Error { case unavailable, allocation, poolBusy }
  typealias Size = (width: Int, height: Int)

  private static let metal = Result { try MetalContext() }
  private static let animePipelines = Result { () throws -> [MTLComputePipelineState] in
    let device = try metal.get().device
    guard let url = Bundle.main.url(forResource: "Anime4K", withExtension: "msl") else {
      throw Failure.unavailable
    }
    let code = try String(contentsOf: url, encoding: .utf8)
    let library = try device.makeLibrary(source: code, options: nil)
    let names = (0..<4).map { "anime4k_conv_\($0)" } + ["anime4k_shuffle"]
    return try names.map {
      guard let function = library.makeFunction(name: $0) else { throw Failure.unavailable }
      return try device.makeComputePipelineState(function: function)
    }
  }

  private let context: MetalContext
  private let cache: CVMetalTextureCache
  private let pool: CVPixelBufferPool
  private let source: MTLTexture
  private let sourceImage: CVMetalTexture
  private let layers: [MTLTexture]
  private let pipelines: [MTLComputePipelineState]
  private let intermediate: MTLTexture?
  private let spatial: SpatialPass?
  let outputSize: Size
  var usesMetalFX: Bool { spatial != nil }

  init?(buffer: CVPixelBuffer, anime4k: Bool, target: Size) throws {
    let input = (width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
    guard anime4k || (target.width > input.width && target.height > input.height) else { return nil }
    guard (1...16384).contains(target.width), (1...16384).contains(target.height),
          !anime4k || (input.width <= 8192 && input.height <= 8192) else { throw Failure.allocation }

    let context = try Self.metal.get()
    self.context = context
    let animeInput: Size
    if anime4k {
      // Keep a real upscale for MetalFX at 1.5× and 2× output as well.
      let scale = min(2, sqrt(min(Double(target.width) / Double(input.width),
                                  Double(target.height) / Double(input.height))))
      animeInput = (max(input.width, Int(Double(input.width) * scale)),
                    max(input.height, Int(Double(input.height) * scale)))
    } else {
      animeInput = input
    }
    let spatial = try SpatialPass.make(device: context.device, input: animeInput, output: target)
    guard anime4k || spatial != nil else { return nil }
    self.spatial = spatial
    outputSize = spatial != nil ? target : (input.width * 2, input.height * 2)

    var cache: CVMetalTextureCache?
    guard CVMetalTextureCacheCreate(nil, nil, context.device, nil, &cache) == kCVReturnSuccess,
          let cache else { throw Failure.allocation }
    self.cache = cache
    (sourceImage, source) = try Self.texture(cache, buffer, usage: anime4k ? .shaderRead : spatial!.inputUsage)
    pipelines = anime4k ? try Self.animePipelines.get() : []
    layers = try pipelines.isEmpty ? [] : (0..<2).map { _ in
      try Self.makeTexture(context.device, size: input, format: .rgba16Float, usage: [.shaderRead, .shaderWrite])
    }
    if let spatial, anime4k {
      intermediate = try Self.makeTexture(context.device, size: animeInput, format: .bgra8Unorm,
                                          usage: spatial.inputUsage.union(.shaderWrite))
    } else {
      intermediate = nil
    }
    let attributes: [String: Any] = [
      kCVPixelBufferWidthKey as String: outputSize.width,
      kCVPixelBufferHeightKey as String: outputSize.height,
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
    let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limits as CFDictionary, &buffer)
    if status == kCVReturnWouldExceedAllocationThreshold { throw Failure.poolBusy }
    guard status == kCVReturnSuccess, let buffer else { throw Failure.allocation }
    let (image, output) = try Self.texture(cache, buffer, usage: spatial == nil ? .shaderWrite : [])
    guard let command = context.queue.makeCommandBuffer() else { throw Failure.allocation }
    command.label = "Game texture upscaling"
    for (index, pipeline) in pipelines.enumerated() {
      guard let encode = command.makeComputeCommandEncoder() else { throw Failure.allocation }
      encode.label = "Anime4K"
      encode.setComputePipelineState(pipeline)
      let target: MTLTexture
      if index < 4 {
        target = layers[index % 2]
        encode.setTexture(index == 0 ? source : layers[(index - 1) % 2], index: 0)
        encode.setTexture(target, index: 1)
      } else {
        target = intermediate ?? output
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
    if let spatial {
      spatial.encode(intermediate ?? source, command)
      guard let blit = command.makeBlitCommandEncoder() else { throw Failure.allocation }
      blit.copy(from: spatial.output, to: output)
      blit.endEncoding()
    }
    withExtendedLifetime(image) {
      command.commit()
      command.waitUntilCompleted()
    }
    guard command.status == .completed else { throw command.error ?? Failure.unavailable }
    return buffer
  }

  private static func makeTexture(_ device: MTLDevice, size: Size, format: MTLPixelFormat,
                                  usage: MTLTextureUsage) throws -> MTLTexture {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: format, width: size.width, height: size.height, mipmapped: false)
    descriptor.storageMode = .private
    descriptor.usage = usage
    guard let texture = device.makeTexture(descriptor: descriptor) else { throw Failure.allocation }
    return texture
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
