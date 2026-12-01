import XCTest
@testable import Couchwire

final class StreamStatsTests: XCTestCase {
	/// The wait for the display's next refresh is measured from when the frame is handed over, after any
	/// smoothing hold or upscaling, not from when it was decoded.
	func testDisplayWaitStartsWhenTheFrameIsShown() {
		let stats = StreamStats(codec: "HEVC")
		let refresh = 1.0 / 60
		stats.vsync(timestamp: 100, duration: refresh)
		stats.frameDecoded(submittedAt: 100.001, decodedAt: 100.002)
		// Held (or upscaled) until 100.010; the next refresh is at 100 + 1/60.
		stats.frameShown(at: 100.010)
		let snap = stats.snapshot()
		XCTAssertEqual(snap.displayWaitAvgMs, (100 + refresh - 100.010) * 1000, accuracy: 0.01)
	}

	func testAFrameHeldPastARefreshWaitsForTheOneAfter() {
		let stats = StreamStats(codec: "HEVC")
		let refresh = 1.0 / 60
		stats.vsync(timestamp: 100, duration: refresh)
		stats.frameDecoded(submittedAt: 100.001, decodedAt: 100.002)
		stats.frameShown(at: 100.020)   // past the refresh at 100.0167
		XCTAssertEqual(stats.snapshot().displayWaitAvgMs, (100 + 2 * refresh - 100.020) * 1000, accuracy: 0.01)
	}
}
