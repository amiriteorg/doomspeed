import DoomCore
import Metal
import QuartzCore
import simd
import SwiftUI
import UIKit

/// Must match the structs in Particles.metal.
struct ParticleTarget {
    var place: SIMD4<Float>
    var color: SIMD4<Float>
}

private struct Particle {
    var place: SIMD4<Float>
    var velocity: SIMD4<Float>
    var color: SIMD4<Float>
}

private struct Frame {
    var rotation = matrix_identity_float4x4
    var viewport = SIMD2<Float>()
    var center = SIMD2<Float>()
    var step: Float = 0
    var pixels: Float = 2
    var backLimit: Float = -1e6
    var snap: Float = 0
}

/// Shared by every field of particles in the app.
nonisolated final class ParticleRenderer: Sendable {
    static let shared = ParticleRenderer()

    let device: any MTLDevice
    fileprivate let queue: any MTLCommandQueue
    fileprivate let advance: any MTLComputePipelineState
    fileprivate let draw: any MTLRenderPipelineState

    private init() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(), let library = device.makeDefaultLibrary(),
              let kernel = library.makeFunction(name: "advance") else { fatalError("This device has no Metal.") }
        self.device = device
        self.queue = queue
        let description = MTLRenderPipelineDescriptor()
        description.vertexFunction = library.makeFunction(name: "dotVertex")
        description.fragmentFunction = library.makeFunction(name: "dotFragment")
        let color = description.colorAttachments[0]!
        color.pixelFormat = .bgra8Unorm
        color.isBlendingEnabled = true
        color.sourceRGBBlendFactor = .one
        color.sourceAlphaBlendFactor = .one
        color.destinationRGBBlendFactor = .oneMinusSourceAlpha
        color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        do {
            advance = try device.makeComputePipelineState(function: kernel)
            draw = try device.makeRenderPipelineState(descriptor: description)
        } catch {
            fatalError("The particle shaders don’t compile: \(error)")
        }
    }
}

/// An answer that is a picture, made of dots. A new one is there at once. When the question changes, the dots that stay
/// move to their new places, so that the eye can follow what changed.
struct ParticleField: UIViewRepresentable {
    var scene: Instant.Scene
    var isDark: Bool
    var reducesMotion = false

    func makeUIView(context: Context) -> ParticleView { ParticleView(capacity: 12_000) }
    func updateUIView(_ view: ParticleView, context: Context) { view.show(scene, isDark: isDark, reducesMotion: reducesMotion) }
}

final class ParticleView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metal: CAMetalLayer { layer as! CAMetalLayer }

    private let capacity: Int
    private let particles: any MTLBuffer
    private var targets: any MTLBuffer
    private var link: CADisplayLink?

    private var scene: Instant.Scene?
    private var isDark = false, reducesMotion = false
    private var frameState = Frame()
    private var rotation = simd_quatf(angle: 0, axis: [0, 1, 0])
    private var rotationGoal = simd_quatf(angle: 0, axis: [0, 1, 0])
    private var lastTime: CFTimeInterval = 0
    /// Nothing is drawn after this moment until something changes, so a quiet screen costs no battery.
    private var restsAt: CFTimeInterval = 0
    private var tick: DispatchWorkItem?
    private var laidOut = CGSize.zero

    init(capacity: Int) {
        self.capacity = capacity
        let device = ParticleRenderer.shared.device
        particles = device.makeBuffer(length: MemoryLayout<Particle>.stride * capacity, options: .storageModeShared)!
        targets = device.makeBuffer(length: MemoryLayout<ParticleTarget>.stride * capacity, options: .storageModeShared)!
        super.init(frame: .zero)
        metal.device = device
        metal.pixelFormat = .bgra8Unorm
        metal.isOpaque = false
        metal.framebufferOnly = true
        metal.maximumDrawableCount = 2
        metal.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Changes

    func show(_ new: Instant.Scene, isDark: Bool, reducesMotion: Bool) {
        guard new != scene || isDark != self.isDark || reducesMotion != self.reducesMotion else { return }
        let old = scene
        (scene, self.isDark, self.reducesMotion) = (new, isDark, reducesMotion)
        gather(from: old)
        wake()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateSize()
    }

    private func updateSize() {
        let scale = window?.screen.scale ?? traitCollection.displayScale
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        // Not compared with the layer's own size: on iOS that one follows the view before this runs.
        guard size.width >= 1, size.height >= 1, size != laidOut else { return }
        laidOut = size
        metal.contentsScale = scale
        metal.drawableSize = size
        frameState.pixels = Float(scale)
        // Drawings are laid out for the card's size.
        gather(from: nil)
        wake()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        link?.invalidate()
        link = nil
        guard window != nil else { tick?.cancel(); return }
        let link = CADisplayLink(target: self, selector: #selector(frame(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
        updateSize()
        wake()
    }

    /// Draws until everything has come to rest again.
    private func wake() {
        restsAt = CACurrentMediaTime() + 0.6
        guard let link, link.isPaused || lastTime == 0 else { return }
        lastTime = 0
        link.isPaused = false
    }

    /// Works out where the particles belong for the current scene.
    private func gather(from old: Instant.Scene?) {
        guard let scene, bounds.width > 20, bounds.height > 20 else { return }
        tick?.cancel()
        let drawing = ParticleDrawing.make(scene, in: bounds.size, isDark: isDark, at: Date(), capacity: capacity)
        fill(drawing.targets)
        frameState.backLimit = drawing.backLimit
        frameState.center = [Float(drawing.center.x), Float(drawing.center.y)]
        rotationGoal = drawing.rotation
        if reducesMotion || old.map({ !Self.isSameKind($0, scene) }) ?? true {
            frameState.snap = 1
            rotation = rotationGoal
        }
        if case .clock(_, _, nil) = scene { scheduleTick() }
    }

    private static func isSameKind(_ old: Instant.Scene, _ new: Instant.Scene) -> Bool {
        switch (old, new) {
        case (.globe, .globe), (.clock, .clock), (.split, .split), (.surface, .surface), (.days, .days): true
        default: false
        }
    }

    private func fill(_ list: [ParticleTarget]) {
        // A new buffer, because the GPU may still be reading the old one.
        targets = ParticleRenderer.shared.device.makeBuffer(length: MemoryLayout<ParticleTarget>.stride * capacity, options: .storageModeShared)!
        let out = targets.contents().bindMemory(to: ParticleTarget.self, capacity: capacity)
        let count = min(list.count, capacity)
        for index in 0..<capacity {
            if index < count {
                out[index] = list[index]
            } else if count > 0 {
                // Particles without a place hide behind one that has, ready for the next drawing.
                var spare = list[(index &* 7919) % count]
                spare.color.w = 0
                out[index] = spare
            } else {
                out[index] = ParticleTarget(place: [0, 0, 0, 0], color: .zero)
            }
        }
    }

    private func scheduleTick() {
        let work = DispatchWorkItem { [weak self] in
            guard let self, let scene else { return }
            fill(ParticleDrawing.make(scene, in: bounds.size, isDark: isDark, at: Date(), capacity: capacity).targets)
            wake()
            scheduleTick()
        }
        tick = work
        let toNextSecond = 1 - Date().timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1)
        DispatchQueue.main.asyncAfter(deadline: .now() + toNextSecond + 0.005, execute: work)
    }

    // MARK: Drawing

    @objc private func frame(_ link: CADisplayLink) {
        guard scene != nil, metal.drawableSize.width >= 1, !bounds.isEmpty else { return }
        let now = link.targetTimestamp
        let elapsed = lastTime == 0 ? 1.0 / 120 : min(now - lastTime, 1.0 / 30)
        lastTime = now
        rotation = simd_slerp(rotation, rotationGoal, Float(1 - exp(-elapsed * 16)))
        frameState.rotation = simd_float4x4(rotation)
        frameState.viewport = [Float(bounds.width), Float(bounds.height)]
        guard let drawable = metal.nextDrawable() else { return }
        // The spring stays stable when a slow frame is cut in pieces.
        let pieces = Int((elapsed * 120).rounded(.up))
        frameState.step = Float(elapsed) / Float(pieces)
        for piece in 1...pieces { render(to: piece == pieces ? drawable : nil) }
        frameState.snap = 0
        if now > restsAt { link.isPaused = true }
    }

    private func render(to drawable: (any CAMetalDrawable)?) {
        let renderer = ParticleRenderer.shared
        guard let commands = renderer.queue.makeCommandBuffer(), let compute = commands.makeComputeCommandEncoder() else { return }
        var frame = frameState
        compute.setComputePipelineState(renderer.advance)
        compute.setBuffer(particles, offset: 0, index: 0)
        compute.setBuffer(targets, offset: 0, index: 1)
        compute.setBytes(&frame, length: MemoryLayout<Frame>.stride, index: 2)
        compute.dispatchThreads(MTLSize(width: capacity, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: renderer.advance.threadExecutionWidth, height: 1, depth: 1))
        compute.endEncoding()
        if let drawable {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = drawable.texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColor() // nothing, so the page shows through
            if let encoder = commands.makeRenderCommandEncoder(descriptor: pass) {
                encoder.setRenderPipelineState(renderer.draw)
                encoder.setVertexBuffer(particles, offset: 0, index: 0)
                encoder.setVertexBytes(&frame, length: MemoryLayout<Frame>.stride, index: 1)
                encoder.drawPrimitives(type: .point, vertexStart: 0, vertexCount: capacity)
                encoder.endEncoding()
            }
            commands.present(drawable)
        }
        commands.commit()
    }
}
