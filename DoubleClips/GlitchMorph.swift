import Metal

// MARK: - Glitch morph: the in-between frames of ffmpeg's minterpolate glitches
//
// The set-up of Antonio Roberts' "Motion Interpolation for Glitch Aesthetics" on the GPU (GlitchMorph.metal), the same as the desktop's
// GlitchMorphGl. Where the optical flow hides what it can't follow behind a cross-fade, this drags whole blocks to whatever looks
// alike, also over a scene cut, so one picture melts into the next. Belongs to a MotionFlowEngine, which owns the frames.

final class GlitchMorphEngine {

    /// The blocks are this big and looked for this far on a picture whose long side is `side`: the same blocks in the preview and in
    /// every export size.
    static let side = 1920, block = 16, reach = 400

    /// How many blocks across and down.
    static func blocks(width: Int, height: Int) -> (x: Int, y: Int) {
        let across = side / block
        let shorter = max(4, Int((Double(across) * Double(min(width, height)) / Double(max(width, height))).rounded()))
        return width >= height ? (across, shorter) : (shorter, across)
    }

    /// The coarsest mip level of a picture that still has the search's size (0 = the picture itself).
    static func level(width: Int, height: Int) -> Int {
        var lod = 0
        while (max(width, height) >> (lod + 1)) >= side { lod += 1 }
        return lod
    }

    // Must match the struct in GlitchMorph.metal.
    private struct Params { var blocksX: Int32, blocksY: Int32, row: Int32, method: Int32, reach: Int32; var alpha: Float; var wave: Int32 = 0, first: Int32 = 0, mirror: Int32 = 0, adaptive: Int32 = 0 }

    /// What one clip layer keeps: made when it first needs a glitch morph.
    final class State {
        fileprivate let blocksX: Int, blocksY: Int
        fileprivate let luma: [MTLTexture], small: [MTLTexture]     // of frames A and B
        fileprivate let motion: MTLTexture, sum: MTLTexture
        /// What a search that follows the neighbours has found so far, and the averages it rules places out with (of `boxPair`); made
        /// when it is first used.
        fileprivate var found: MTLBuffer?
        fileprivate var boxes: [MTLTexture] = []
        fileprivate var boxPair = Int.min
        /// glitchFit's, made when it is first used; is it of the motion there is now?
        fileprivate var fit: MTLTexture?
        fileprivate var isFitted = false
        /// The pair, and the search (with `mirror`), the motion is of.
        fileprivate var pair = Int.min
        fileprivate var method = -1

        fileprivate init(blocksX: Int, blocksY: Int, luma: [MTLTexture], small: [MTLTexture], motion: MTLTexture, sum: MTLTexture) {
            self.blocksX = blocksX; self.blocksY = blocksY
            self.luma = luma; self.small = small; self.motion = motion; self.sum = sum
        }
    }

    /// The ordinal of ClipOpticalFlow.Search.epzs: from here on a block starts from what its neighbours found.
    private static let follows = 7

    /// Added to the ordinal of the search: ffmpeg's me_mode=bilat (the blocks are those of the picture between the two and stay where
    /// they are, one search for a place in A and the one as far on the other side in B that look alike), and mc_mode=aobmc (which takes
    /// weight from the edges of the patches that don't suit the blocks they lie on, and only changes the former).
    static let mirror = 16, adaptive = 32

    private let device: MTLDevice
    private let lumaPipeline, shrinkPipeline, averagesPipeline, searchPipeline, wavePipeline, fitPipeline, resolvePipeline: MTLComputePipelineState
    private let blockPipeline: MTLRenderPipelineState

    init?(device: MTLDevice) {
        guard let library = device.makeDefaultLibrary() else { return nil }
        func compute(_ name: String) -> MTLComputePipelineState? {
            library.makeFunction(name: name).flatMap { try? device.makeComputePipelineState(function: $0) }
        }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "glitchBlockVertex")
        d.fragmentFunction = library.makeFunction(name: "glitchBlockFragment")
        guard let target = d.colorAttachments[0] else { return nil }
        target.pixelFormat = .rgba16Float
        target.isBlendingEnabled = true          // the patches are added up, colour and weight
        target.sourceRGBBlendFactor = .one
        target.destinationRGBBlendFactor = .one
        target.sourceAlphaBlendFactor = .one
        target.destinationAlphaBlendFactor = .one
        guard let luma = compute("glitchLuma"), let shrink = compute("glitchShrink"), let search = compute("glitchSearch"),
              let wave = compute("glitchWave"), let averages = compute("glitchAverages"), let fit = compute("glitchFit"),
              let resolve = compute("glitchResolve"), let blocks = try? device.makeRenderPipelineState(descriptor: d) else { return nil }
        self.device = device
        lumaPipeline = luma
        shrinkPipeline = shrink
        averagesPipeline = averages
        searchPipeline = search
        wavePipeline = wave
        fitPipeline = fit
        resolvePipeline = resolve
        blockPipeline = blocks
    }

    private func texture(_ format: MTLPixelFormat, _ w: Int, _ h: Int, _ usage: MTLTextureUsage) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
        d.usage = usage
        d.storageMode = .private
        return device.makeTexture(descriptor: d)
    }

    func makeState(width: Int, height: Int) -> State? {
        let n = Self.blocks(width: width, height: height)
        let w = n.x * Self.block, h = n.y * Self.block
        let luma = (0..<2).compactMap { _ in texture(.rgba8Unorm, w, h, [.shaderRead, .shaderWrite]) }
        let small = (0..<2).compactMap { _ in texture(.r8Unorm, w / 8, h / 8, [.shaderRead, .shaderWrite]) }
        guard luma.count == 2, small.count == 2,
              let motion = texture(.rgba16Float, n.x, n.y * 2, [.shaderRead, .shaderWrite]),
              let sum = texture(.rgba16Float, width, height, [.shaderRead, .renderTarget]) else { return nil }
        return State(blocksX: n.x, blocksY: n.y, luma: luma, small: small, motion: motion, sum: sum)
    }

    /// Adds the passes for the picture `alpha` of the way from `a` to `b` to `commands` (no encoder may be open). `sourceA / B`: the same
    /// frames at the size nearest above the search's. `look`: the ordinal of ClipOpticalFlow.Search, plus `mirror` and `adaptive`. False when it can't be made.
    /// A search that takes long is handed over in parts: `commands` is then a new buffer, and `failed` tells about the others.
    func encode(_ commands: inout MTLCommandBuffer, _ s: State, pair: Int, look: Int, a: MTLTexture, b: MTLTexture,
                sourceA: MTLTexture, sourceB: MTLTexture, alpha: Float, target: MTLTexture) -> Bool {
        let isMirror = look & Self.mirror != 0, isAdaptive = isMirror && look & Self.adaptive != 0
        let search = look & ~(Self.mirror | Self.adaptive), method = look & ~Self.adaptive
        var params = Params(blocksX: Int32(s.blocksX), blocksY: Int32(s.blocksY), row: 0, method: Int32(search),
                            reach: Int32(Self.reach), alpha: alpha, mirror: isMirror ? 1 : 0, adaptive: isAdaptive ? 1 : 0)
        let length = MemoryLayout<Params>.stride
        parts.removeAll()

        if s.pair != pair || s.method != method {
            guard let encoder = commands.makeComputeCommandEncoder() else { return false }
            if s.pair != pair {
                for (i, source) in [sourceA, sourceB].enumerated() {
                    run(encoder, lumaPipeline, [source, s.luma[i]], width: s.luma[i].width, height: s.luma[i].height)
                    run(encoder, shrinkPipeline, [s.luma[i], s.small[i]], width: s.small[i].width, height: s.small[i].height)
                }
            }
            for forward in 0..<(isMirror ? 1 : 2) where search < Self.follows {      // 0: B's blocks in A, 1: A's blocks in B
                let cur = isMirror ? 0 : 1 - forward
                params.row = Int32(forward * s.blocksY)
                encoder.setBytes(&params, length: length, index: 0)
                run(encoder, searchPipeline, [s.luma[cur], s.luma[1 - cur], s.small[cur], s.small[1 - cur], s.motion],
                    width: s.blocksX, height: s.blocksY)
            }
            encoder.endEncoding()
            if search >= Self.follows && !searchInWaves(&commands, s, params, pair: pair) { return false }
            s.pair = pair
            s.method = method
            s.isFitted = false
        }
        if isAdaptive && !s.isFitted {
            if s.fit == nil { s.fit = texture(.rgba16Float, s.blocksX * 3, s.blocksY * 3, [.shaderRead, .shaderWrite]) }
            guard let fit = s.fit, let encoder = commands.makeComputeCommandEncoder() else { return false }
            encoder.setBytes(&params, length: length, index: 0)
            run(encoder, fitPipeline, [s.luma[0], s.luma[1], s.motion, fit], width: fit.width, height: fit.height)
            encoder.endEncoding()
            s.isFitted = true
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = s.sum
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .store
        guard let blocks = commands.makeRenderCommandEncoder(descriptor: pass) else { return false }
        blocks.setRenderPipelineState(blockPipeline)
        blocks.setVertexTexture(s.motion, index: 0)
        blocks.setVertexBytes(&params, length: length, index: 0)
        blocks.setFragmentTexture(a, index: 0)
        blocks.setFragmentTexture(b, index: 1)
        blocks.setFragmentTexture(isAdaptive ? s.fit : s.motion, index: 2)
        blocks.setFragmentBytes(&params, length: length, index: 0)
        blocks.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: s.blocksX * s.blocksY * (isMirror ? 1 : 2))
        blocks.endEncoding()

        guard let encoder = commands.makeComputeCommandEncoder() else { return false }
        encoder.setBytes(&params, length: length, index: 0)
        run(encoder, resolvePipeline, [s.sum, a, b, target], width: target.width, height: target.height)
        encoder.endEncoding()
        return true
    }

    /// The command buffers the last `encode` has already handed over.
    private var parts: [MTLCommandBuffer] = []

    /// After the last buffer has completed: did the GPU give up on one before it?
    var failed: Bool { parts.contains { $0.status == .error } }

    /// The searches in which a block starts from what its neighbours found: one diagonal of blocks after the other, both directions at once.
    private func searchInWaves(_ commands: inout MTLCommandBuffer, _ s: State, _ start: Params, pair: Int) -> Bool {
        if s.found == nil {
            s.found = device.makeBuffer(length: s.blocksX * s.blocksY * 2 * MemoryLayout<SIMD2<Int32>>.stride, options: .storageModePrivate)
        }
        if s.boxes.count != 2 {
            s.boxes = s.luma.compactMap { texture(.rgba8Unorm, $0.width, $0.height, [.shaderRead, .shaderWrite]) }
        }
        guard let found = s.found, s.boxes.count == 2 else { return false }
        if s.boxPair != pair {
            guard let encoder = commands.makeComputeCommandEncoder() else { return false }
            for i in 0..<2 { run(encoder, averagesPipeline, [s.luma[i], s.boxes[i]], width: s.luma[i].width, height: s.luma[i].height) }
            encoder.endEncoding()
            s.boxPair = pair
        }
        func begin(_ commands: MTLCommandBuffer) -> MTLComputeCommandEncoder? {
            guard let encoder = commands.makeComputeCommandEncoder(dispatchType: .concurrent) else { return nil }
            encoder.setComputePipelineState(wavePipeline)
            encoder.setBuffer(found, offset: 0, index: 1)
            encoder.setTexture(s.motion, index: 2)
            return encoder
        }
        guard var encoder = begin(commands) else { return false }
        var params = start
        // iOS gives up on a buffer that keeps the GPU for seconds, and can draw nothing else in the meantime.
        let long = Int(start.method) > Self.follows
        for wave in 0..<(s.blocksX + 2 * (s.blocksY - 1)) {
            if long && wave > 0 && wave % 8 == 0 {
                encoder.endEncoding()
                guard let next = commands.commandQueue.makeCommandBuffer() else { return false }
                commands.commit()
                parts.append(commands)
                commands = next
                guard let more = begin(commands) else { return false }
                encoder = more
            }
            let first = max(0, (wave - s.blocksX + 2) / 2), last = min(s.blocksY - 1, wave / 2)
            params.wave = Int32(wave)
            params.first = Int32(first)
            for forward in 0..<(start.mirror == 1 ? 1 : 2) {               // 0: B's blocks in A, 1: A's blocks in B
                let cur = start.mirror == 1 ? 0 : 1 - forward
                params.row = Int32(forward * s.blocksY)
                encoder.setBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
                encoder.setTexture(s.luma[cur], index: 0)
                encoder.setTexture(s.luma[1 - cur], index: 1)
                encoder.setTexture(s.boxes[cur], index: 3)
                encoder.setTexture(s.boxes[1 - cur], index: 4)
                encoder.dispatchThreads(MTLSize(width: last - first + 1, height: 1, depth: 1),
                                        threadsPerThreadgroup: MTLSize(width: wavePipeline.threadExecutionWidth, height: 1, depth: 1))
            }
            encoder.memoryBarrier(resources: [found])
        }
        encoder.endEncoding()
        return true
    }

    private func run(_ encoder: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, _ textures: [MTLTexture],
                     width: Int, height: Int) {
        encoder.setComputePipelineState(pipeline)
        for (i, texture) in textures.enumerated() { encoder.setTexture(texture, index: i) }
        let w = pipeline.threadExecutionWidth
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: w, height: min(8, max(1, pipeline.maxTotalThreadsPerThreadgroup / w)), depth: 1))
    }
}
