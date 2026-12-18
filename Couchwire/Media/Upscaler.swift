import CoreVideo
import Metal
import MetalFX
import QuartzCore
import simd
import os

/// MetalFX upscaling: turns each decoded 1080p frame into one at the stream window's real pixel size,
/// rebuilding edges rather than just smoothing them, before it goes to the display layer. The display
/// layer, frame pacing and HDR handling stay as they are; only the frame handed over changes.
///
/// Per frame, on the GPU: YCbCr → RGB in the display's own format (10-bit for HDR, 8-bit otherwise),
/// then MetalFX spatial scaling straight into the pixel buffer the display layer shows. (A Mac whose
/// MetalFX won't take those formats gets half floats and a copy at the end instead.) The original
/// colour tags travel with it, so PQ frames are still shown as HDR.
///
/// Most of the time per frame is MetalFX itself on a GPU that clocks down between frames: back to
/// back it takes under 1 ms, one frame every 16.7 ms about 3.
///
/// While it's off nothing is set up: Metal, the shaders and the scaler are built off the main and
/// decode threads the first time a frame arrives with it on, and the scaler and its frames are freed
/// when it's switched off.
final class Upscaler: @unchecked Sendable {
	/// The Metal objects that don't depend on the frame or window size. Built the first time upscaling
	/// is switched on, never while it's off.
	private struct GPU {
		let device: MTLDevice
		let queue: MTLCommandQueue
		let convert: MTLComputePipelineState
		let store: MTLComputePipelineState
		let cache: CVMetalTextureCache
	}
	/// The size-dependent part, rebuilt when the frame or window size changes and freed when upscaling
	/// is switched off.
	private struct Scaler {
		let key: Key
		let scaler: MTLFXSpatialScaler
		let rgb: MTLTexture
		/// Nil when MetalFX writes straight into the frame handed to the display layer; otherwise its
		/// output, copied into that frame by one more pass.
		let scaled: MTLTexture?
		let pool: CVPixelBufferPool
	}
	private struct Key: Equatable {
		var inW = 0, inH = 0, outW = 0, outH = 0
		var copy = false
	}

	private let hdr: Bool
	private let log = Logger(subsystem: "Couchwire", category: "Video")
	/// Metal setup and scaler builds run here, never on the main thread or the decode thread.
	private let setupQueue = DispatchQueue(label: "Couchwire.Upscaler", qos: .userInitiated)

	/// Guards everything below (frames come from VideoToolbox's thread, settings from the main thread,
	/// builds finish on `setupQueue`).
	private let lock = NSLock()
	private var _enabled = false
	/// Why upscaling can't run in this session, once that's known; nil while it can (or hasn't tried).
	private var _unavailable: String?
	/// The stream window's size in pixels.
	private var target = (width: 0, height: 0)
	private var inFlight = 0
	private var gpu: GPU?
	private var current: Scaler?
	/// The size being built on `setupQueue`, so a frame doesn't start the same build twice.
	private var building: Key?
	/// The last size whose scaler couldn't be made: not tried again until the size changes.
	private var failed: Key?
	private var _forceCopy = false
	/// What the last frame was scaled to, for the stats ("" when frames went through unscaled).
	private var _output = ""
	/// GPU time of the last upscaled frame, in ms, for the stats log.
	private var _gpuMs = 0.0
	/// Frames skipped because the GPU was still busy with earlier ones, for the stats log.
	private var _busySkips = 0
	/// Upscaled frames in a row whose GPU work failed; after `maxErrors` upscaling gives up.
	private var errors = 0
	static let maxErrors = 3
	/// For tests: treat the next this-many upscaled frames as failed on the GPU.
	private var _failForTesting = 0

	/// Called once, from any thread, when upscaling turns out not to work here, with a short reason.
	var onUnavailable: (@Sendable (String) -> Void)?

	/// Switching off frees the scaler, its textures and its frames straight away. (Frames already
	/// on the GPU keep what they use until they're done.)
	var enabled: Bool {
		get { lock.withLock { _enabled && _unavailable == nil } }
		set {
			lock.withLock {
				_enabled = newValue
				if !newValue { releaseLocked() }
			}
		}
	}
	var unavailable: String? { lock.withLock { _unavailable } }
	var output: String { lock.withLock { _output } }
	/// Whether MetalFX writes straight into the display layer's frame (no copy pass).
	var direct: Bool { lock.withLock { current != nil && current?.scaled == nil } }
	/// Whether a scaler and its frames are allocated right now.
	var holdsResources: Bool { lock.withLock { current != nil } }
	var gpuMs: Double { lock.withLock { _gpuMs } }
	var busySkips: Int { lock.withLock { _busySkips } }
	/// Whether Metal or a scaler for a new size is being set up right now.
	var preparing: Bool { lock.withLock { building != nil } }
	/// For tests: the next this-many upscaled frames fail as if the GPU had.
	var failForTesting: Int {
		get { lock.withLock { _failForTesting } }
		set { lock.withLock { _failForTesting = newValue } }
	}
	/// For tests: always take the half-float path with a copy at the end.
	var forceCopy: Bool {
		get { lock.withLock { _forceCopy } }
		set { lock.withLock { _forceCopy = newValue } }
	}
	/// The display layer's frame format: 10-bit for HDR, 8-bit otherwise.
	private var displayFormat: MTLPixelFormat { hdr ? .bgr10a2Unorm : .bgra8Unorm }

	/// Cheap: nothing touches Metal until upscaling is switched on and a frame arrives.
	init(hdr: Bool) {
		self.hdr = hdr
	}

	/// The stream window's drawable size in pixels. Frames are scaled to fit it.
	func setTarget(width: Int, height: Int) {
		lock.withLock { target = (width, height) }
	}

	/// The display layer refused an upscaled frame: upscaling stays off for this session.
	func displayRefused() {
		markUnavailable("The display couldn't show upscaled frames")
	}

	/// Waits for any build in progress. For tests.
	func settle() {
		setupQueue.sync {}
	}

	enum Outcome: Equatable {
		/// On the GPU: `done` will be called.
		case scaling
		/// Show the frame as it is: upscaling off, the window no bigger than the frame, the scaler still
		/// being built for a new size, or a frame that couldn't be set up.
		case plain
		/// The GPU is still busy with earlier frames: skip this one, so the last upscaled frame stays up.
		/// Showing it as it is instead would mix in a frame the display layer converts itself, and in
		/// HDR that one can differ in brightness, which flickers.
		case busy
	}

	/// Whether `buffer` went to the GPU (see `submit`).
	func upscale(_ buffer: CVPixelBuffer, done: @escaping (CVPixelBuffer?, CFTimeInterval) -> Void) -> Bool {
		submit(buffer, done: done) == .scaling
	}

	/// Scales `buffer` and calls `done` with the result and the host time it was ready, from Metal's
	/// completion thread, exactly once; with nil if the GPU work failed, so the caller shows `buffer` as
	/// it is instead (after several failures in a row upscaling turns itself off for the session).
	/// `done` is called only when this returns `.scaling`.
	func submit(_ buffer: CVPixelBuffer, done: @escaping (CVPixelBuffer?, CFTimeInterval) -> Void) -> Outcome {
		lock.lock()
		defer { lock.unlock() }
		guard _enabled, _unavailable == nil else { return .plain }
		let inW = CVPixelBufferGetWidth(buffer), inH = CVPixelBufferGetHeight(buffer)
		// Fit the frame's shape inside the window, in even pixels.
		let fit = min(Double(target.width) / Double(inW), Double(target.height) / Double(inH))
		let outW = Int(Double(inW) * fit) & ~1, outH = Int(Double(inH) * fit) & ~1
		// Less than 5% bigger isn't worth the work (or the memory).
		guard fit > 1.05, outW > 0, outH > 0 else {
			releaseLocked()
			return .plain
		}
		let key = Key(inW: inW, inH: inH, outW: outW, outH: outH, copy: _forceCopy)
		guard let gpu, let current, current.key == key else {
			// Build for this size off this thread; frames go out unscaled until it's ready.
			if building == nil, failed != key {
				building = key
				setupQueue.async { [weak self] in self?.build(key) }
			}
			return .plain
		}
		// Never queue frames up: a frame that would wait is skipped rather than adding delay.
		guard inFlight < 2 else {
			_busySkips += 1
			return .busy
		}

		let tenBit = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
		guard let y = texture(gpu.cache, buffer, plane: 0, format: tenBit ? .r16Unorm : .r8Unorm),
			  let c = texture(gpu.cache, buffer, plane: 1, format: tenBit ? .rg16Unorm : .rg8Unorm) else { return .plain }
		var outBuffer: CVPixelBuffer?
		guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, current.pool, &outBuffer) == kCVReturnSuccess, let outBuffer,
			  let out = texture(gpu.cache, outBuffer, plane: -1, format: displayFormat,
								usage: current.scaled == nil ? current.scaler.outputTextureUsage : .shaderWrite),
			  let commands = gpu.queue.makeCommandBuffer(),
			  let yTex = CVMetalTextureGetTexture(y), let cTex = CVMetalTextureGetTexture(c), let outTex = CVMetalTextureGetTexture(out)
		else { return .plain }

		let matrix = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
		let siting = CVBufferCopyAttachment(buffer, kCVImageBufferChromaLocationTopFieldKey, nil) as? String
		var params = Self.params(bt2020: matrix == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String), tenBit: tenBit, chroma: siting)
		guard let encoder = commands.makeComputeCommandEncoder() else { return .plain }
		encoder.setComputePipelineState(gpu.convert)
		encoder.setTexture(yTex, index: 0)
		encoder.setTexture(cTex, index: 1)
		encoder.setTexture(current.rgb, index: 2)
		encoder.setBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
		dispatch(encoder, gpu.convert, width: inW, height: inH)
		encoder.endEncoding()

		current.scaler.colorTexture = current.rgb
		current.scaler.outputTexture = current.scaled ?? outTex
		current.scaler.inputContentWidth = inW
		current.scaler.inputContentHeight = inH
		current.scaler.encode(commandBuffer: commands)

		if let scaled = current.scaled {
			guard let encoder = commands.makeComputeCommandEncoder() else { return .plain }
			encoder.setComputePipelineState(gpu.store)
			encoder.setTexture(scaled, index: 0)
			encoder.setTexture(outTex, index: 1)
			dispatch(encoder, gpu.store, width: outW, height: outH)
			encoder.endEncoding()
		}

		// Same colour tags as the decoded frame (primaries, transfer, HDR metadata), minus the YCbCr ones.
		if let tags = CVBufferCopyAttachments(buffer, .shouldPropagate) {
			CVBufferSetAttachments(outBuffer, tags, .shouldPropagate)
		}
		CVBufferRemoveAttachment(outBuffer, kCVImageBufferYCbCrMatrixKey)
		CVBufferRemoveAttachment(outBuffer, kCVImageBufferChromaLocationTopFieldKey)
		CVBufferRemoveAttachment(outBuffer, kCVImageBufferChromaLocationBottomFieldKey)

		inFlight += 1
		_output = "\(outW)×\(outH)"
		// Everything the GPU work reads and writes must outlive it, including the scaler and its
		// textures, which switching off or a resize may drop from `current` while this frame is in flight.
		let keep: [AnyObject] = [y, c, out, current.scaler, current.rgb] + (current.scaled.map { [$0] } ?? [])
		let fail = _failForTesting > 0
		if fail { _failForTesting -= 1 }
		commands.addCompletedHandler { [weak self] cb in
			withExtendedLifetime(keep) {}
			let at = CACurrentMediaTime()
			let ok = cb.status == .completed && !fail
			let giveUp = self?.lock.withLock { () -> Bool in
				guard let self else { return false }
				self.inFlight -= 1
				self._gpuMs = (cb.gpuEndTime - cb.gpuStartTime) * 1000
				self.errors = ok ? 0 : self.errors + 1
				return self.errors == Self.maxErrors
			} ?? false
			if !ok {
				self?.log.error("MetalFX frame failed on the GPU: \(cb.error?.localizedDescription ?? "status \(cb.status.rawValue)", privacy: .public); showing it unscaled")
			}
			done(ok ? outBuffer : nil, at)
			if giveUp { self?.markUnavailable("The graphics chip kept failing to upscale frames") }
		}
		commands.commit()
		return .scaling
	}

	// MARK: - Private

	/// Frees the scaler, its textures and its frames. Call with the lock held.
	private func releaseLocked() {
		_output = ""
		guard let current else { return }
		CVPixelBufferPoolFlush(current.pool, .excessBuffers)
		self.current = nil
		if let gpu { CVMetalTextureCacheFlush(gpu.cache, 0) }
	}

	private func markUnavailable(_ reason: String) {
		let first = lock.withLock { () -> Bool in
			guard _unavailable == nil else { return false }
			_unavailable = reason
			releaseLocked()
			return true
		}
		guard first else { return }
		log.error("MetalFX upscaling off for this session: \(reason, privacy: .public)")
		onUnavailable?(reason)
	}

	/// On `setupQueue`: sets up Metal if this is the first time, then builds the scaler for `key`.
	private func build(_ key: Key) {
		defer { lock.withLock { if building == key { building = nil } } }
		var gpu = lock.withLock { self.gpu }
		if gpu == nil {
			do {
				gpu = try Self.makeGPU()
			} catch {
				markUnavailable((error as? SetupError)?.reason ?? "Metal couldn't be set up")
				return
			}
			lock.withLock { self.gpu = gpu }
		}
		guard let gpu else { return }
		let made = makeScaler(gpu, key)
		lock.withLock {
			// Switched off while this was building: keep nothing. (If the size has moved on since, the
			// next frame sees the mismatch and builds again.)
			guard _enabled, _unavailable == nil else { return }
			if let made {
				current = made
				failed = nil
			} else {
				failed = key
			}
		}
		if made == nil {
			log.error("MetalFX scaler \(key.inW)x\(key.inH) → \(key.outW)x\(key.outH) couldn't be made; frames go out unscaled at this size")
		}
	}

	private struct SetupError: Error { let reason: String }

	private static func makeGPU() throws -> GPU {
		guard let device = MTLCreateSystemDefaultDevice(), MTLFXSpatialScalerDescriptor.supportsDevice(device) else {
			throw SetupError(reason: "This Mac's graphics don't support MetalFX")
		}
		var cache: CVMetalTextureCache?
		guard let queue = device.makeCommandQueue(),
			  CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess, let cache else {
			throw SetupError(reason: "Metal couldn't be set up")
		}
		do {
			let library = try device.makeLibrary(source: shaders, options: nil)
			guard let c = library.makeFunction(name: "yuvToRGB"), let s = library.makeFunction(name: "storeRGB") else {
				throw SetupError(reason: "The upscaling shaders are missing")
			}
			return GPU(device: device, queue: queue, convert: try device.makeComputePipelineState(function: c),
					   store: try device.makeComputePipelineState(function: s), cache: cache)
		} catch let error as SetupError {
			throw error
		} catch {
			Logger(subsystem: "Couchwire", category: "Video").error("MetalFX shaders failed: \(error.localizedDescription, privacy: .public)")
			throw SetupError(reason: "The upscaling shaders couldn't be built")
		}
	}

	/// The scaler and its textures for one frame and window size.
	private func makeScaler(_ gpu: GPU, _ key: Key) -> Scaler? {
		func make(_ input: MTLPixelFormat, _ output: MTLPixelFormat) -> MTLFXSpatialScaler? {
			let desc = MTLFXSpatialScalerDescriptor()
			desc.inputWidth = key.inW
			desc.inputHeight = key.inH
			desc.outputWidth = key.outW
			desc.outputHeight = key.outH
			desc.colorTextureFormat = input
			desc.outputTextureFormat = output
			// Gamma- or PQ-encoded values, not linear light.
			desc.colorProcessingMode = .perceptual
			return desc.makeSpatialScaler(device: gpu.device)
		}
		// Quickest: the frame in the display's own format, scaled straight into the frame the display
		// layer gets (no extra copy, and half the memory traffic of half floats). Otherwise half floats
		// and a copy at the end.
		var direct = true
		var inputFormat = displayFormat
		var s = key.copy ? nil : make(displayFormat, displayFormat)
		if s == nil {
			direct = false
			inputFormat = .rgba16Float
			s = make(.rgba16Float, .rgba16Float)
		}
		guard let s else { return nil }
		let rgbDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: inputFormat, width: key.inW, height: key.inH, mipmapped: false)
		rgbDesc.storageMode = .private
		rgbDesc.usage = s.colorTextureUsage.union([.shaderWrite, .shaderRead])
		var o: MTLTexture?
		if !direct {
			let outDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: key.outW, height: key.outH, mipmapped: false)
			outDesc.storageMode = .private
			outDesc.usage = s.outputTextureUsage.union([.shaderRead])
			o = gpu.device.makeTexture(descriptor: outDesc)
			if o == nil { return nil }
		}
		let attrs: [CFString: Any] = [
			kCVPixelBufferPixelFormatTypeKey: hdr ? kCVPixelFormatType_ARGB2101010LEPacked : kCVPixelFormatType_32BGRA,
			kCVPixelBufferWidthKey: key.outW,
			kCVPixelBufferHeightKey: key.outH,
			kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
			kCVPixelBufferMetalCompatibilityKey: true,
		]
		var pool: CVPixelBufferPool?
		guard let r = gpu.device.makeTexture(descriptor: rgbDesc),
			  CVPixelBufferPoolCreate(kCFAllocatorDefault, [kCVPixelBufferPoolMinimumBufferCountKey: 4] as CFDictionary,
									  attrs as CFDictionary, &pool) == kCVReturnSuccess, let pool else { return nil }
		log.notice("MetalFX upscaling \(key.inW)x\(key.inH) → \(key.outW)x\(key.outH)\(self.hdr ? " (HDR)" : "", privacy: .public)\(direct ? "" : ", with a copy", privacy: .public)")
		return Scaler(key: key, scaler: s, rgb: r, scaled: o, pool: pool)
	}

	/// A Metal view of one plane of `buffer` (-1 for a buffer without planes).
	private func texture(_ cache: CVMetalTextureCache, _ buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat,
						 usage: MTLTextureUsage = .shaderRead) -> CVMetalTexture? {
		let w = plane < 0 ? CVPixelBufferGetWidth(buffer) : CVPixelBufferGetWidthOfPlane(buffer, plane)
		let h = plane < 0 ? CVPixelBufferGetHeight(buffer) : CVPixelBufferGetHeightOfPlane(buffer, plane)
		let attrs = [kCVMetalTextureUsage: usage.rawValue] as CFDictionary
		var tex: CVMetalTexture?
		guard CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, buffer, attrs, format, w, h, max(plane, 0), &tex) == kCVReturnSuccess else { return nil }
		return tex
	}

	private func dispatch(_ encoder: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, width: Int, height: Int) {
		let w = pipeline.threadExecutionWidth
		let h = max(pipeline.maxTotalThreadsPerThreadgroup / w, 1)
		encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
								threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
	}

	/// Matches the shaders' `Params`: 48 bytes of matrix, then six floats.
	struct Params {
		var matrix: simd_float3x3
		var yOffset: Float, yScale: Float, cOffset: Float, cScale: Float
		/// Where luma pixel 0 falls in the chroma plane, in chroma texels from its edge: 0.5 for chroma
		/// sited with even pixels (left, or top), 0.25 for chroma between two pixels (centre), 0 for bottom.
		var chromaX: Float, chromaY: Float
	}

	/// Where 4:2:0 chroma sits for a `kCVImageBufferChromaLocation…` value. Untagged means left, the
	/// H.264 and HEVC default.
	static func chromaSiting(_ location: String?) -> (x: Float, y: Float) {
		let sitings: [CFString: (x: Float, y: Float)] = [
			kCVImageBufferChromaLocation_Center: (0.25, 0.25),
			kCVImageBufferChromaLocation_TopLeft: (0.5, 0.5),
			kCVImageBufferChromaLocation_Top: (0.25, 0.5),
			kCVImageBufferChromaLocation_BottomLeft: (0.5, 0),
			kCVImageBufferChromaLocation_Bottom: (0.25, 0),
		]
		return location.flatMap { sitings[$0 as CFString] } ?? (0.5, 0.25)
	}

	/// Video-range YCbCr to RGB for BT.709 or BT.2020. 10-bit samples sit in the top of 16-bit texels.
	static func params(bt2020: Bool, tenBit: Bool, chroma: String? = nil) -> Params {
		let siting = chromaSiting(chroma)
		let (kr, kgb, kgr, kb): (Float, Float, Float, Float) = bt2020
			? (1.4746, 0.16455, 0.57135, 1.8814)
			: (1.5748, 0.1873, 0.4681, 1.8556)
		let matrix = simd_float3x3(columns: (SIMD3(1, 1, 1), SIMD3(0, -kgb, kb), SIMD3(kr, -kgr, 0)))
		if tenBit {
			let unit: Float = 64 / 65535
			return Params(matrix: matrix, yOffset: 64 * unit, yScale: 1 / (876 * unit), cOffset: 512 * unit, cScale: 1 / (896 * unit),
						  chromaX: siting.x, chromaY: siting.y)
		}
		return Params(matrix: matrix, yOffset: 16 / 255, yScale: 255 / 219, cOffset: 128 / 255, cScale: 255 / 224,
					  chromaX: siting.x, chromaY: siting.y)
	}

	private static let shaders = """
	#include <metal_stdlib>
	using namespace metal;

	struct Params { float3x3 matrix; float yOffset; float yScale; float cOffset; float cScale; float chromaX; float chromaY; };

	kernel void yuvToRGB(texture2d<float, access::read> luma [[texture(0)]],
						 texture2d<float, access::sample> chroma [[texture(1)]],
						 texture2d<float, access::write> out [[texture(2)]],
						 constant Params &p [[buffer(0)]],
						 uint2 gid [[thread_position_in_grid]]) {
		if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
		constexpr sampler s(filter::linear, coord::normalized, address::clamp_to_edge);
		float y = (luma.read(gid).r - p.yOffset) * p.yScale;
		// Half-size chroma, sampled where this pixel falls given how it's sited.
		float2 uv = (float2(gid) * 0.5 + float2(p.chromaX, p.chromaY)) / float2(chroma.get_width(), chroma.get_height());
		float2 c = (chroma.sample(s, uv).rg - p.cOffset) * p.cScale;
		out.write(float4(saturate(p.matrix * float3(y, c.x, c.y)), 1), gid);
	}

	kernel void storeRGB(texture2d<float, access::read> src [[texture(0)]],
						 texture2d<float, access::write> dst [[texture(1)]],
						 uint2 gid [[thread_position_in_grid]]) {
		if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
		dst.write(float4(saturate(src.read(gid).rgb), 1), gid);
	}
	"""
}
