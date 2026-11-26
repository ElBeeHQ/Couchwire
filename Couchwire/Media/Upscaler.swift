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
final class Upscaler: @unchecked Sendable {
	private let device: MTLDevice
	private let queue: MTLCommandQueue
	private let convert: MTLComputePipelineState
	private let store: MTLComputePipelineState
	private let cache: CVMetalTextureCache
	private let hdr: Bool
	private let log = Logger(subsystem: "Couchwire", category: "Video")

	/// Guards everything below (frames come from VideoToolbox's thread, settings from the main thread).
	private let lock = NSLock()
	private var _enabled = false
	/// The stream window's size in pixels.
	private var target = (width: 0, height: 0)
	private var inFlight = 0
	private var scaler: MTLFXSpatialScaler?
	private var key = (inW: 0, inH: 0, outW: 0, outH: 0)
	private var rgb: MTLTexture?
	/// Nil when MetalFX writes straight into the frame handed to the display layer; otherwise its
	/// output, copied into that frame by one more pass.
	private var scaled: MTLTexture?
	private var pool: CVPixelBufferPool?
	/// What the last frame was scaled to, for the stats ("" when frames went through unscaled).
	private var _output = ""
	/// Set when the display layer refused an upscaled frame: upscaling stays off for this session.
	private var refused = false

	var enabled: Bool {
		get { lock.withLock { _enabled && !refused } }
		set { lock.withLock { _enabled = newValue } }
	}
	var output: String { lock.withLock { _output } }
	/// Whether MetalFX writes straight into the display layer's frame (no copy pass).
	var direct: Bool { lock.withLock { scaler != nil && scaled == nil } }
	/// For tests: always take the half-float path with a copy at the end.
	var forceCopy = false
	/// The display layer's frame format: 10-bit for HDR, 8-bit otherwise.
	private var displayFormat: MTLPixelFormat { hdr ? .bgr10a2Unorm : .bgra8Unorm }
	/// GPU time of the last upscaled frame, in ms, for the stats log.
	private var _gpuMs = 0.0
	var gpuMs: Double { lock.withLock { _gpuMs } }

	/// Nil when this Mac can't run MetalFX spatial scaling.
	init?(hdr: Bool) {
		guard let device = MTLCreateSystemDefaultDevice(), MTLFXSpatialScalerDescriptor.supportsDevice(device),
			  let queue = device.makeCommandQueue() else { return nil }
		var cache: CVMetalTextureCache?
		guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess, let cache else { return nil }
		do {
			let library = try device.makeLibrary(source: Self.shaders, options: nil)
			guard let c = library.makeFunction(name: "yuvToRGB"), let s = library.makeFunction(name: "storeRGB") else { return nil }
			convert = try device.makeComputePipelineState(function: c)
			store = try device.makeComputePipelineState(function: s)
		} catch {
			Logger(subsystem: "Couchwire", category: "Video").error("MetalFX shaders failed: \(error.localizedDescription, privacy: .public)")
			return nil
		}
		self.device = device
		self.queue = queue
		self.cache = cache
		self.hdr = hdr
	}

	/// The stream window's drawable size in pixels. Frames are scaled to fit it.
	func setTarget(width: Int, height: Int) {
		lock.withLock { target = (width, height) }
	}

	/// The display layer refused an upscaled frame.
	func displayRefused() {
		let first = lock.withLock { () -> Bool in
			defer { refused = true; _output = "" }
			return !refused
		}
		if first { log.error("Display layer refused an upscaled frame; MetalFX upscaling off for this session") }
	}

	/// Scales `buffer` and calls `done` with the result and the host time it was ready, from Metal's
	/// completion thread. Returns false (and never calls `done`) when the frame should go out as it is:
	/// upscaling off, the window no bigger than the frame, or the GPU still busy with earlier frames.
	func upscale(_ buffer: CVPixelBuffer, done: @escaping (CVPixelBuffer, CFTimeInterval) -> Void) -> Bool {
		lock.lock()
		defer { lock.unlock() }
		guard _enabled, !refused else { return false }
		let inW = CVPixelBufferGetWidth(buffer), inH = CVPixelBufferGetHeight(buffer)
		// Fit the frame's shape inside the window, in even pixels.
		let fit = min(Double(target.width) / Double(inW), Double(target.height) / Double(inH))
		let outW = Int(Double(inW) * fit) & ~1, outH = Int(Double(inH) * fit) & ~1
		// Less than 5% bigger isn't worth the work.
		guard fit > 1.05, outW > 0, outH > 0 else { _output = ""; return false }
		// Never queue frames up: a late frame shows unscaled rather than adding delay.
		guard inFlight < 2 else { return false }
		guard prepare(inW: inW, inH: inH, outW: outW, outH: outH), let scaler, let rgb, let pool else { return false }

		let tenBit = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
		guard let y = texture(buffer, plane: 0, format: tenBit ? .r16Unorm : .r8Unorm),
			  let c = texture(buffer, plane: 1, format: tenBit ? .rg16Unorm : .rg8Unorm) else { return false }
		var outBuffer: CVPixelBuffer?
		guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &outBuffer) == kCVReturnSuccess, let outBuffer,
			  let out = texture(outBuffer, plane: -1, format: displayFormat, usage: scaled == nil ? scaler.outputTextureUsage : .shaderWrite),
			  let commands = queue.makeCommandBuffer(),
			  let yTex = CVMetalTextureGetTexture(y), let cTex = CVMetalTextureGetTexture(c), let outTex = CVMetalTextureGetTexture(out)
		else { return false }

		let matrix = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
		var params = Self.params(bt2020: matrix == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String), tenBit: tenBit)
		guard let encoder = commands.makeComputeCommandEncoder() else { return false }
		encoder.setComputePipelineState(convert)
		encoder.setTexture(yTex, index: 0)
		encoder.setTexture(cTex, index: 1)
		encoder.setTexture(rgb, index: 2)
		encoder.setBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
		dispatch(encoder, convert, width: inW, height: inH)
		encoder.endEncoding()

		scaler.colorTexture = rgb
		scaler.outputTexture = scaled ?? outTex
		scaler.inputContentWidth = inW
		scaler.inputContentHeight = inH
		scaler.encode(commandBuffer: commands)

		if let scaled {
			guard let encoder = commands.makeComputeCommandEncoder() else { return false }
			encoder.setComputePipelineState(store)
			encoder.setTexture(scaled, index: 0)
			encoder.setTexture(outTex, index: 1)
			dispatch(encoder, store, width: outW, height: outH)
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
		// The Metal textures must outlive the GPU work that reads and writes them.
		let keep = [y, c, out]
		commands.addCompletedHandler { [weak self] cb in
			withExtendedLifetime(keep) {}
			let at = CACurrentMediaTime()
			self?.lock.withLock {
				self?.inFlight -= 1
				self?._gpuMs = (cb.gpuEndTime - cb.gpuStartTime) * 1000
			}
			if cb.status == .completed { done(outBuffer, at) }
		}
		commands.commit()
		return true
	}

	// MARK: - Private

	/// (Re)builds the scaler and its textures when the frame or window size changes.
	private func prepare(inW: Int, inH: Int, outW: Int, outH: Int) -> Bool {
		if scaler != nil, key == (inW, inH, outW, outH) { return true }
		scaler = nil
		func make(_ input: MTLPixelFormat, _ output: MTLPixelFormat) -> MTLFXSpatialScaler? {
			let desc = MTLFXSpatialScalerDescriptor()
			desc.inputWidth = inW
			desc.inputHeight = inH
			desc.outputWidth = outW
			desc.outputHeight = outH
			desc.colorTextureFormat = input
			desc.outputTextureFormat = output
			// Gamma- or PQ-encoded values, not linear light.
			desc.colorProcessingMode = .perceptual
			return desc.makeSpatialScaler(device: device)
		}
		// Quickest: the frame in the display's own format, scaled straight into the frame the display
		// layer gets (no extra copy, and half the memory traffic of half floats). Otherwise half floats
		// and a copy at the end.
		var direct = true
		var inputFormat = displayFormat
		var s = forceCopy ? nil : make(displayFormat, displayFormat)
		if s == nil {
			direct = false
			inputFormat = .rgba16Float
			s = make(.rgba16Float, .rgba16Float)
		}
		guard let s else {
			log.error("MetalFX scaler \(inW)x\(inH) → \(outW)x\(outH) couldn't be made")
			return false
		}
		let rgbDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: inputFormat, width: inW, height: inH, mipmapped: false)
		rgbDesc.storageMode = .private
		rgbDesc.usage = s.colorTextureUsage.union([.shaderWrite, .shaderRead])
		var o: MTLTexture?
		if !direct {
			let outDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: outW, height: outH, mipmapped: false)
			outDesc.storageMode = .private
			outDesc.usage = s.outputTextureUsage.union([.shaderRead])
			o = device.makeTexture(descriptor: outDesc)
			if o == nil { return false }
		}
		let attrs: [CFString: Any] = [
			kCVPixelBufferPixelFormatTypeKey: hdr ? kCVPixelFormatType_ARGB2101010LEPacked : kCVPixelFormatType_32BGRA,
			kCVPixelBufferWidthKey: outW,
			kCVPixelBufferHeightKey: outH,
			kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
			kCVPixelBufferMetalCompatibilityKey: true,
		]
		var newPool: CVPixelBufferPool?
		guard let r = device.makeTexture(descriptor: rgbDesc),
			  CVPixelBufferPoolCreate(kCFAllocatorDefault, [kCVPixelBufferPoolMinimumBufferCountKey: 4] as CFDictionary,
									  attrs as CFDictionary, &newPool) == kCVReturnSuccess, let newPool else { return false }
		scaler = s
		rgb = r
		scaled = o
		pool = newPool
		key = (inW, inH, outW, outH)
		log.notice("MetalFX upscaling \(inW)x\(inH) → \(outW)x\(outH)\(self.hdr ? " (HDR)" : "", privacy: .public)\(direct ? "" : ", with a copy", privacy: .public)")
		return true
	}

	/// A Metal view of one plane of `buffer` (-1 for a buffer without planes).
	private func texture(_ buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat, usage: MTLTextureUsage = .shaderRead) -> CVMetalTexture? {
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

	/// Matches the shaders' `Params`: 48 bytes of matrix, then four floats.
	struct Params {
		var matrix: simd_float3x3
		var yOffset: Float, yScale: Float, cOffset: Float, cScale: Float
	}

	/// Video-range YCbCr to RGB for BT.709 or BT.2020. 10-bit samples sit in the top of 16-bit texels.
	static func params(bt2020: Bool, tenBit: Bool) -> Params {
		let (kr, kgb, kgr, kb): (Float, Float, Float, Float) = bt2020
			? (1.4746, 0.16455, 0.57135, 1.8814)
			: (1.5748, 0.1873, 0.4681, 1.8556)
		let matrix = simd_float3x3(columns: (SIMD3(1, 1, 1), SIMD3(0, -kgb, kb), SIMD3(kr, -kgr, 0)))
		if tenBit {
			let unit: Float = 64 / 65535
			return Params(matrix: matrix, yOffset: 64 * unit, yScale: 1 / (876 * unit), cOffset: 512 * unit, cScale: 1 / (896 * unit))
		}
		return Params(matrix: matrix, yOffset: 16 / 255, yScale: 255 / 219, cOffset: 128 / 255, cScale: 255 / 224)
	}

	private static let shaders = """
	#include <metal_stdlib>
	using namespace metal;

	struct Params { float3x3 matrix; float yOffset; float yScale; float cOffset; float cScale; };

	kernel void yuvToRGB(texture2d<float, access::read> luma [[texture(0)]],
						 texture2d<float, access::sample> chroma [[texture(1)]],
						 texture2d<float, access::write> out [[texture(2)]],
						 constant Params &p [[buffer(0)]],
						 uint2 gid [[thread_position_in_grid]]) {
		if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
		constexpr sampler s(filter::linear, coord::normalized, address::clamp_to_edge);
		float y = (luma.read(gid).r - p.yOffset) * p.yScale;
		float2 uv = (float2(gid) + 0.5) / float2(out.get_width(), out.get_height());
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
