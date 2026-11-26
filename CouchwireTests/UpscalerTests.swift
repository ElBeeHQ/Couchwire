import CoreVideo
import QuartzCore
import XCTest
@testable import Couchwire

/// Runs real frames through MetalFX on this Mac's GPU: the size comes out right, colours survive the
/// YCbCr → RGB → scale → store trip, and it's quick enough for a 60 fps stream.
final class UpscalerTests: XCTestCase {
	/// A video-range frame filled with one YCbCr value.
	private func frame(tenBit: Bool, y: UInt16, cb: UInt16, cr: UInt16, hdr: Bool) throws -> CVPixelBuffer {
		var buffer: CVPixelBuffer?
		let format = tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
		let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true]
		XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 1920, 1080, format, attrs as CFDictionary, &buffer), kCVReturnSuccess)
		let b = try XCTUnwrap(buffer)
		CVPixelBufferLockBaseAddress(b, [])
		for plane in 0..<2 {
			let base = CVPixelBufferGetBaseAddressOfPlane(b, plane)!
			let row = CVPixelBufferGetBytesPerRowOfPlane(b, plane), h = CVPixelBufferGetHeightOfPlane(b, plane)
			let w = CVPixelBufferGetWidthOfPlane(b, plane)
			for r in 0..<h {
				for x in 0..<w {
					let values = plane == 0 ? [y] : [cb, cr]
					for (i, v) in values.enumerated() {
						if tenBit {
							base.storeBytes(of: v << 6, toByteOffset: r * row + (x * values.count + i) * 2, as: UInt16.self)
						} else {
							base.storeBytes(of: UInt8(v), toByteOffset: r * row + x * values.count + i, as: UInt8.self)
						}
					}
				}
			}
		}
		CVPixelBufferUnlockBaseAddress(b, [])
		CVBufferSetAttachment(b, kCVImageBufferYCbCrMatrixKey, (hdr ? kCVImageBufferYCbCrMatrix_ITU_R_2020 : kCVImageBufferYCbCrMatrix_ITU_R_709_2), .shouldPropagate)
		CVBufferSetAttachment(b, kCVImageBufferTransferFunctionKey, (hdr ? kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ : kCVImageBufferTransferFunction_ITU_R_709_2), .shouldPropagate)
		return b
	}

	private func run(_ upscaler: Upscaler, _ input: CVPixelBuffer) throws -> (CVPixelBuffer, Double) {
		let done = expectation(description: "upscaled")
		nonisolated(unsafe) var result: CVPixelBuffer?
		let start = CACurrentMediaTime()
		nonisolated(unsafe) var took = 0.0
		XCTAssertTrue(upscaler.upscale(input) { out, at in
			result = out
			took = (at - start) * 1000
			done.fulfill()
		})
		wait(for: [done], timeout: 2)
		return (try XCTUnwrap(result), took)
	}

	/// The centre pixel of an upscaled frame as 0...1 red, green, blue.
	private func centre(_ out: CVPixelBuffer, hdr: Bool) -> [Double] {
		CVPixelBufferLockBaseAddress(out, .readOnly)
		defer { CVPixelBufferUnlockBaseAddress(out, .readOnly) }
		let px = CVPixelBufferGetBaseAddress(out)!.load(fromByteOffset: 850 * CVPixelBufferGetBytesPerRow(out) + 1512 * 4, as: UInt32.self)
		return hdr
			? [Double((px >> 20) & 0x3FF) / 1023, Double((px >> 10) & 0x3FF) / 1023, Double(px & 0x3FF) / 1023]
			: [Double((px >> 16) & 0xFF) / 255, Double((px >> 8) & 0xFF) / 255, Double(px & 0xFF) / 255]
	}

	func testScalesToWindowAndKeepsColour() throws {
		for (hdr, copy) in [(false, false), (true, false), (false, true), (true, true)] {
			let upscaler = try XCTUnwrap(Upscaler(hdr: hdr), "MetalFX unavailable")
			upscaler.enabled = true
			upscaler.forceCopy = copy
			// A 16:10 Retina window: the 16:9 frame fits its width.
			upscaler.setTarget(width: 3024, height: 1964)
			// Mid grey, then a muted red (0.75, 0.25, 0.25), which also catches red and blue swapped.
			let grey = try frame(tenBit: hdr, y: hdr ? 502 : 126, cb: hdr ? 512 : 128, cr: hdr ? 512 : 128, hdr: hdr)
			let red = try frame(tenBit: hdr, y: hdr ? 398 : 94, cb: hdr ? 449 : 115, cr: hdr ? 736 : 184, hdr: hdr)
			let (out, _) = try run(upscaler, grey)
			XCTAssertEqual(upscaler.direct, !copy, "hdr \(hdr) copy \(copy)")
			XCTAssertEqual(CVPixelBufferGetWidth(out), 3024)
			XCTAssertEqual(CVPixelBufferGetHeight(out), 1700)
			XCTAssertEqual(CVBufferCopyAttachment(out, kCVImageBufferTransferFunctionKey, nil) as? String,
						   (hdr ? kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ : kCVImageBufferTransferFunction_ITU_R_709_2) as String)
			XCTAssertNil(CVBufferCopyAttachment(out, kCVImageBufferYCbCrMatrixKey, nil))
			for v in centre(out, hdr: hdr) { XCTAssertEqual(v, 0.5, accuracy: 0.02, "grey, hdr \(hdr) copy \(copy)") }
			let (redOut, _) = try run(upscaler, red)
			for (v, want) in zip(centre(redOut, hdr: hdr), [0.75, 0.25, 0.25]) {
				XCTAssertEqual(v, want, accuracy: 0.02, "red, hdr \(hdr) copy \(copy)")
			}
		}
	}

	/// Like a stream: one frame every 16.7 ms, so the GPU idles between frames as it does in play.
	func testPacedLikeAStream() throws {
		for (hdr, copy) in [(true, true), (true, false), (false, false)] {
			let upscaler = try XCTUnwrap(Upscaler(hdr: hdr))
			upscaler.enabled = true
			upscaler.forceCopy = copy
			upscaler.setTarget(width: 3024, height: 1964)
			let input = try frame(tenBit: hdr, y: hdr ? 502 : 126, cb: hdr ? 512 : 128, cr: hdr ? 512 : 128, hdr: hdr)
			var wall: [Double] = [], gpu: [Double] = []
			for i in 0..<150 {
				let start = CACurrentMediaTime()
				let (_, ms) = try run(upscaler, input)
				if i >= 30 { wall.append(ms); gpu.append(upscaler.gpuMs) }
				let left = 1.0 / 60 - (CACurrentMediaTime() - start)
				if left > 0 { Thread.sleep(forTimeInterval: left) }
			}
			wall.sort(); gpu.sort()
			print("MetalFX paced \(hdr ? "HDR" : "SDR") \(copy ? "with copy" : "direct"): median \(wall[wall.count / 2]) ms, 90% \(wall[wall.count * 9 / 10]) ms, GPU median \(gpu[gpu.count / 2]) ms")
			XCTAssertLessThan(wall[wall.count / 2], 8)
		}
	}

	func testPassesThroughWhenOffOrWindowSmall() throws {
		let upscaler = try XCTUnwrap(Upscaler(hdr: false))
		let input = try frame(tenBit: false, y: 126, cb: 128, cr: 128, hdr: false)
		upscaler.setTarget(width: 3840, height: 2160)
		XCTAssertFalse(upscaler.upscale(input) { _, _ in XCTFail("off") })
		upscaler.enabled = true
		upscaler.setTarget(width: 1920, height: 1080)
		XCTAssertFalse(upscaler.upscale(input) { _, _ in XCTFail("window no bigger") })
	}
}
