//
//  Copyright © 2026 Embrace Mobile, Inc. All rights reserved.
//

import Foundation
import Metal
import QuartzCore

/// Why the renderer could not be set up.
enum SpriteRendererError: Error, CustomStringConvertible {
    case noDevice
    case noLibrary(String)
    case noFunctions
    case pipeline(String)
    case noQueue

    var description: String {
        switch self {
        case .noDevice: return "no Metal device"
        case let .noLibrary(reason): return "could not load the sprite shaders (Sprites.metal): \(reason)"
        case .noFunctions: return "the sprite shaders have no sprite_vertex or sprite_fragment"
        case let .pipeline(reason): return "could not build the sprite pipeline: \(reason)"
        case .noQueue: return "could not make a command queue"
        }
    }
}

/// `SpriteUniforms` in Sprites.metal, field for field.
struct SpriteUniforms {
    var time: Float
    var aspect: Float
    var count: UInt32
    var size: Float
}

/// Draws N instanced sprites into a `CAMetalLayer`'s next drawable and presents it: one draw call, no vertex buffers (the
/// vertex shader places each sprite from its instance id and the time). The shaders (Sprites.metal) are compiled from
/// source once, when the loop is set up, before anything is measured.
@MainActor
final class SpriteRenderer {
    let layer: CAMetalLayer
    let sprites: Int
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let pass = MTLRenderPassDescriptor()

    init(layer: CAMetalLayer, sprites: Int) throws {
        guard let device = layer.device ?? MTLCreateSystemDefaultDevice() else { throw SpriteRendererError.noDevice }
        layer.device = device
        let library: MTLLibrary
        do {
            guard let url = Bundle.module.url(forResource: "Sprites", withExtension: "metal") else {
                throw SpriteRendererError.noLibrary("Sprites.metal is not in the package's resources")
            }
            library = try device.makeLibrary(source: try String(contentsOf: url, encoding: .utf8), options: nil)
        } catch let error as SpriteRendererError {
            throw error
        } catch {
            throw SpriteRendererError.noLibrary("\(error)")
        }
        guard let vertex = library.makeFunction(name: "sprite_vertex"), let fragment = library.makeFunction(name: "sprite_fragment") else {
            throw SpriteRendererError.noFunctions
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = layer.pixelFormat
        do {
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            throw SpriteRendererError.pipeline("\(error)")
        }
        guard let queue = device.makeCommandQueue() else { throw SpriteRendererError.noQueue }
        self.queue = queue
        self.layer = layer
        self.sprites = max(1, sprites)
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.05, green: 0.05, blue: 0.1, alpha: 1)
    }

    /// Draws a frame `seconds` into the animation. Returns the ticks spent waiting in `nextDrawable()`, and false when
    /// no drawable came back (nothing drawn).
    func draw(seconds: Double) -> (waitTicks: UInt64, drew: Bool) {
        autoreleasepool {
            let before = mach_absolute_time()
            let drawable = layer.nextDrawable()
            let waitTicks = mach_absolute_time() &- before
            guard let drawable, let buffer = queue.makeCommandBuffer() else { return (waitTicks, false) }
            pass.colorAttachments[0].texture = drawable.texture
            defer { pass.colorAttachments[0].texture = nil }
            guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return (waitTicks, false) }
            let size = layer.drawableSize
            var uniforms = SpriteUniforms(
                time: Float(seconds), aspect: size.height > 0 ? Float(size.width / size.height) : 1, count: UInt32(sprites), size: 0.02)
            encoder.setRenderPipelineState(pipeline)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<SpriteUniforms>.stride, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: sprites)
            encoder.endEncoding()
            buffer.present(drawable)
            buffer.commit()
            return (waitTicks, true)
        }
    }
}
