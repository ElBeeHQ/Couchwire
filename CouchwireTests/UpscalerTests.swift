import AVFoundation
import CoreVideo
import QuartzCore
import XCTest
import os
@testable import Couchwire

/// Runs real frames through MetalFX on this Mac's GPU: the size comes out right, colours survive the
/// YCbCr → RGB → scale → store trip, and it's quick enough for a 60 fps stream.
final class UpscalerTests: XCTestCase {
	/// A video-range frame filled with one YCbCr value.
	private func frame(tenBit: Bool, y: UInt16, cb: UInt16, cr: UInt16, hdr: Bool) throws -> CVPixelBuffer {
		try frame(tenBit: tenBit, y: y, hdr: hdr) { _ in (cb, cr) }
	}

	/// A video-range frame of one luma value, with chroma (Cb, Cr) chosen per chroma column.
	private func frame(tenBit: Bool, y: UInt16, hdr: Bool, chroma: (Int) -> (UInt16, UInt16)) throws -> CVPixelBuffer {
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
					let values = plane == 0 ? [y] : { let c = chroma(x); return [c.0, c.1] }()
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

	/// Upscales one frame, waiting first for the scaler to be built if the size is new.
	private func run(_ upscaler: Upscaler, _ input: CVPixelBuffer) throws -> (CVPixelBuffer, Double) {
		let done = expectation(description: "upscaled")
		nonisolated(unsafe) var result: CVPixelBuffer?
		nonisolated(unsafe) var took = 0.0
		var accepted = false
		for _ in 0..<3 where !accepted {
			let start = CACurrentMediaTime()
			accepted = upscaler.upscale(input) { out, at in
				result = out
				took = (at - start) * 1000
				done.fulfill()
			}
			if !accepted { upscaler.settle() }
		}
		XCTAssertTrue(accepted, "never upscaled")
		if accepted { wait(for: [done], timeout: 2) }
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
			let upscaler = Upscaler(hdr: hdr)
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
			let upscaler = Upscaler(hdr: hdr)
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
		let upscaler = Upscaler(hdr: false)
		let input = try frame(tenBit: false, y: 126, cb: 128, cr: 128, hdr: false)
		upscaler.setTarget(width: 3840, height: 2160)
		XCTAssertFalse(upscaler.upscale(input) { _, _ in XCTFail("off") })
		upscaler.enabled = true
		upscaler.setTarget(width: 1920, height: 1080)
		XCTAssertFalse(upscaler.upscale(input) { _, _ in XCTFail("window no bigger") })
		upscaler.settle()
		XCTAssertFalse(upscaler.holdsResources)
	}

	/// Off means off: nothing is built while it's off, and switching off frees the scaler and frames.
	func testBuildsNothingWhileOffAndFreesWhenSwitchedOff() throws {
		let upscaler = Upscaler(hdr: true)
		upscaler.setTarget(width: 3024, height: 1964)
		let input = try frame(tenBit: true, y: 502, cb: 512, cr: 512, hdr: true)
		for _ in 0..<5 { XCTAssertFalse(upscaler.upscale(input) { _, _ in XCTFail("off") }) }
		upscaler.settle()
		XCTAssertFalse(upscaler.holdsResources)
		XCTAssertEqual(upscaler.output, "")

		upscaler.enabled = true
		_ = try run(upscaler, input)
		XCTAssertTrue(upscaler.holdsResources)
		upscaler.enabled = false
		XCTAssertFalse(upscaler.holdsResources)
		XCTAssertEqual(upscaler.output, "")
		XCTAssertFalse(upscaler.upscale(input) { _, _ in XCTFail("off again") })
		// And back on, it rebuilds.
		upscaler.enabled = true
		let (out, _) = try run(upscaler, input)
		XCTAssertEqual(CVPixelBufferGetWidth(out), 3024)
	}

	/// A new window size builds a new scaler; frames go out unscaled (not stalled) while it builds.
	func testRebuildsForANewWindowSize() throws {
		let upscaler = Upscaler(hdr: false)
		upscaler.enabled = true
		upscaler.setTarget(width: 3024, height: 1964)
		let input = try frame(tenBit: false, y: 126, cb: 128, cr: 128, hdr: false)
		let (small, _) = try run(upscaler, input)
		XCTAssertEqual(CVPixelBufferGetWidth(small), 3024)
		upscaler.setTarget(width: 5120, height: 2880)
		XCTAssertFalse(upscaler.upscale(input) { _, _ in XCTFail("not built for 5K yet") }, "first frame at the new size goes out as it is")
		let (big, _) = try run(upscaler, input)
		XCTAssertEqual(CVPixelBufferGetWidth(big), 5120)
		XCTAssertEqual(CVPixelBufferGetHeight(big), 2880)
		XCTAssertEqual(upscaler.output, "5120×2880")
	}

	/// Switched off and on again while frames are on the GPU, like pressing ⌃⌘U mid-stream: every frame
	/// it took comes back exactly once, none while it's off, and it picks up again afterwards.
	func testToggleWhileFramesInFlight() throws {
		let upscaler = Upscaler(hdr: true)
		upscaler.setTarget(width: 3024, height: 1964)
		let input = try frame(tenBit: true, y: 502, cb: 512, cr: 512, hdr: true)
		upscaler.enabled = true
		_ = try run(upscaler, input)

		let returned = OSAllocatedUnfairLock(initialState: 0)
		let group = DispatchGroup()
		var accepted = 0, acceptedWhileOff = 0, acceptedAfter = 0
		for i in 0..<120 {
			if i == 40 {
				upscaler.enabled = false
				XCTAssertFalse(upscaler.holdsResources)
			}
			if i == 80 { upscaler.enabled = true }
			group.enter()
			let took = upscaler.upscale(input) { _, _ in
				returned.withLock { $0 += 1 }
				group.leave()
			}
			if took {
				accepted += 1
				if (40..<80).contains(i) { acceptedWhileOff += 1 }
				if i >= 80 { acceptedAfter += 1 }
			} else {
				group.leave()
			}
			Thread.sleep(forTimeInterval: 0.004)
		}
		XCTAssertEqual(group.wait(timeout: .now() + 3), .success)
		XCTAssertEqual(returned.withLock { $0 }, accepted)
		XCTAssertGreaterThan(accepted, 20)
		XCTAssertEqual(acceptedWhileOff, 0)
		XCTAssertGreaterThan(acceptedAfter, 0, "upscaling picks up again after switching back on")
	}

	/// Chroma at an edge lands where H.264 and HEVC put it (left-sited), not half a pixel to the right.
	func testChromaEdgeIsLeftSited() throws {
		let upscaler = Upscaler(hdr: false)
		upscaler.enabled = true
		upscaler.setTarget(width: 3024, height: 1964)
		// Grey luma; red chroma in chroma columns 0-479 (luma 0-959), neutral from column 480 (luma 960).
		let input = try frame(tenBit: false, y: 126, hdr: false) { x in x < 480 ? (115, 184) : (128, 128) }
		let (out, _) = try run(upscaler, input)
		CVPixelBufferLockBaseAddress(out, .readOnly)
		defer { CVPixelBufferUnlockBaseAddress(out, .readOnly) }
		let row = CVPixelBufferGetBaseAddress(out)! + 850 * CVPixelBufferGetBytesPerRow(out)
		func red(_ x: Int) -> Double { Double(row.load(fromByteOffset: x * 4 + 2, as: UInt8.self)) / 255 }
		// Where red falls halfway between its two sides, to a fraction of a pixel.
		let high = red(1400), low = red(1650), half = (high + low) / 2
		var crossing = -1.0
		for x in 1450..<1570 where red(x) >= half && red(x + 1) < half {
			crossing = Double(x) + (red(x) - half) / (red(x) - red(x + 1))
		}
		let scale = 3024.0 / 1920
		// Chroma 479 sits at luma 958 and chroma 480 at luma 960, so the halfway point is luma 959,
		// shown at (959 + 0.5) × scale - 0.5. Centre-sited chroma would put it at luma 959.5.
		let left = (959 + 0.5) * scale - 0.5, centre = (959.5 + 0.5) * scale - 0.5
		print("Chroma edge at \(crossing), left-sited \(left), centre-sited \(centre)")
		XCTAssertLessThan(abs(crossing - left), abs(crossing - centre))
		XCTAssertEqual(crossing, left, accuracy: 0.3)
	}

	func testChromaSiting() {
		XCTAssertEqual(Upscaler.chromaSiting(nil).x, 0.5)
		XCTAssertEqual(Upscaler.chromaSiting(kCVImageBufferChromaLocation_Left as String).y, 0.25)
		XCTAssertEqual(Upscaler.chromaSiting(kCVImageBufferChromaLocation_Center as String).x, 0.25)
		XCTAssertEqual(Upscaler.chromaSiting(kCVImageBufferChromaLocation_TopLeft as String).y, 0.5)
		XCTAssertEqual(MemoryLayout<Upscaler.Params>.stride, 80, "must match the shader's struct")
	}

	/// A frame the GPU fails on comes back as nil, so it's shown unscaled rather than not at all; after
	/// three in a row upscaling turns itself off for the session, with a reason, and says so once.
	func testGPUErrorsShowTheFrameThenTurnItOff() throws {
		let upscaler = Upscaler(hdr: false)
		upscaler.enabled = true
		upscaler.setTarget(width: 3024, height: 1964)
		let reasons = OSAllocatedUnfairLock(initialState: [String]())
		upscaler.onUnavailable = { reason in reasons.withLock { $0.append(reason) } }
		let input = try frame(tenBit: false, y: 126, cb: 128, cr: 128, hdr: false)
		_ = try run(upscaler, input)

		func once() -> CVPixelBuffer?? {
			let done = expectation(description: "frame back")
			nonisolated(unsafe) var got: CVPixelBuffer?
			guard upscaler.upscale(input, done: { out, _ in got = out; done.fulfill() }) else { return .none }
			wait(for: [done], timeout: 2)
			return .some(got)
		}
		// Two failures, then a good frame: the count starts again.
		upscaler.failForTesting = 2
		for _ in 0..<2 { XCTAssertEqual(once(), .some(nil), "a failed frame comes back as nil") }
		XCTAssertNotNil(once() ?? nil, "a good frame resets the count")
		XCTAssertNil(upscaler.unavailable)
		// Three in a row: off for the session.
		upscaler.failForTesting = 3
		for _ in 0..<3 { XCTAssertEqual(once(), .some(nil)) }
		XCTAssertNotNil(upscaler.unavailable)
		XCTAssertFalse(upscaler.enabled)
		XCTAssertFalse(upscaler.holdsResources)
		XCTAssertFalse(upscaler.upscale(input) { _, _ in XCTFail("unavailable") })
		XCTAssertEqual(reasons.withLock { $0.count }, 1)
	}

	/// Scaled and plain frames reach the display layer from different threads: one that arrives after a
	/// newer frame has gone out is dropped, never shown out of order.
	func testFramesNeverShownOutOfOrder() throws {
		let renderer = AVSampleBufferDisplayLayer().sampleBufferRenderer
		let decoder = VideoDecoder(codec: .h264, renderer: renderer, stats: StreamStats(codec: "H.264"))
		let input = try frame(tenBit: false, y: 126, cb: 128, cr: 128, hdr: false)
		let now = CACurrentMediaTime()
		decoder.present(2, input, at: now, pts: .zero, scaled: false)
		decoder.present(1, input, at: now, pts: .zero, scaled: true)
		XCTAssertEqual(decoder.droppedOutOfOrder, 1)
		decoder.present(3, input, at: now, pts: .zero, scaled: true)
		XCTAssertEqual(decoder.droppedOutOfOrder, 1)
	}

	/// Frames in a rush while two are already on the GPU are skipped ("busy"), never sent out as they are:
	/// a plain frame among upscaled ones is converted by the display layer instead, and in HDR it can
	/// differ in brightness, which flickered.
	func testARushOfFramesIsSkippedNotShownPlain() throws {
		let upscaler = Upscaler(hdr: true)
		upscaler.setTarget(width: 3024, height: 1964)
		let input = try frame(tenBit: true, y: 502, cb: 512, cr: 512, hdr: true)
		upscaler.enabled = true
		_ = try run(upscaler, input)

		let group = DispatchGroup()
		var outcomes: [Upscaler.Outcome] = []
		for _ in 0..<8 {
			group.enter()
			let outcome = upscaler.submit(input) { _, _ in group.leave() }
			if outcome != .scaling { group.leave() }
			outcomes.append(outcome)
		}
		XCTAssertEqual(group.wait(timeout: .now() + 3), .success)
		XCTAssertFalse(outcomes.contains(.plain), "\(outcomes)")
		XCTAssertTrue(outcomes.contains(.busy), "\(outcomes)")
		XCTAssertEqual(upscaler.busySkips, outcomes.filter { $0 == .busy }.count)
	}
}
