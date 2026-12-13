import XCTest
@testable import Couchwire

final class AnnexBTests: XCTestCase {
	private func ranges(_ bytes: [UInt8]) -> [[UInt8]] {
		bytes.withUnsafeBufferPointer { buf in VideoDecoder.nalRanges(buf).map { Array(buf[$0]) } }
	}

	func testSplitsOnThreeAndFourByteStartCodes() {
		let stream: [UInt8] = [0, 0, 0, 1, 0x40, 1, 2, 0, 0, 1, 0x42, 3, 0, 0, 0, 1, 0x26, 9, 9]
		XCTAssertEqual(ranges(stream), [[0x40, 1, 2], [0x42, 3], [0x26, 9, 9]])
	}

	func testEmptyAndOddInputs() {
		XCTAssertEqual(ranges([]), [])
		XCTAssertEqual(ranges([1, 2, 3]), [], "no start code, no units")
		XCTAssertEqual(ranges([0, 0, 1]), [], "a start code with nothing after it")
		XCTAssertEqual(ranges([0, 0, 1, 0, 0, 1, 7]), [[7]], "empty units are left out")
		XCTAssertEqual(ranges([0, 0, 1, 1, 1, 0, 1]), [[1, 1, 0, 1]], "01 bytes inside a unit aren't start codes")
	}

	/// Matches the old byte-by-byte splitter on random streams made mostly of 00 and 01.
	func testMatchesASimpleSplitter() {
		func simple(_ buf: [UInt8]) -> [[UInt8]] {
			var result: [[UInt8]] = []
			var i = 0, start = -1
			while i + 2 < buf.count {
				if buf[i] == 0, buf[i + 1] == 0, buf[i + 2] == 1 {
					if start >= 0 {
						var end = i
						if end > start, buf[end - 1] == 0 { end -= 1 }
						if end > start { result.append(Array(buf[start..<end])) }
					}
					i += 3
					start = i
				} else { i += 1 }
			}
			if start >= 0, start < buf.count { result.append(Array(buf[start...])) }
			return result
		}
		for _ in 0..<5000 {
			let bytes = (0..<Int.random(in: 0...48)).map { _ in [0, 0, 0, 1, 2, 0x40].randomElement()! as UInt8 }
			XCTAssertEqual(ranges(bytes), simple(bytes), "\(bytes)")
		}
	}

	func testPacksWithBigEndianLengths() {
		let stream: [UInt8] = [0, 0, 0, 1, 0x26, 1, 2, 0, 0, 1, 0x02, 3]
		var out = [UInt8](repeating: 0xEE, count: 4 + 3 + 4 + 2)
		stream.withUnsafeBufferPointer { buf in
			let nals = VideoDecoder.nalRanges(buf)
			out.withUnsafeMutableBytes { VideoDecoder.packAVCC(buf, nals: nals, into: $0) }
		}
		XCTAssertEqual(out, [0, 0, 0, 3, 0x26, 1, 2, 0, 0, 0, 2, 0x02, 3])
	}
}

final class CRC32Tests: XCTestCase {
	func testKnownValues() {
		XCTAssertEqual(CRC32.update(0, Array("123456789".utf8)), 0xCBF4_3926)
		XCTAssertEqual(CRC32.update(0, [UInt8]()), 0)
		// Feeding in pieces gives the same result, as the Bluetooth report does.
		let whole = CRC32.update(0, [0xA2, 1, 2, 3, 4])
		XCTAssertEqual(CRC32.update(CRC32.update(0, [0xA2]), [1, 2, 3, 4]), whole)
	}
}

final class HexTests: XCTestCase {
	func testRoundTrip() {
		let data = Data([0x00, 0x7F, 0xA5, 0xFF])
		XCTAssertEqual(data.hexString, "007FA5FF")
		XCTAssertEqual(Data(hexString: "007FA5FF"), data)
		XCTAssertEqual(Data(hexString: "007fa5ff"), data)
		XCTAssertEqual(Data(hexString: ""), Data())
	}

	func testRejectsWhatIsNotHex() {
		XCTAssertNil(Data(hexString: "ABC"), "odd length")
		XCTAssertNil(Data(hexString: "zz"))
		XCTAssertNil(Data(hexString: "+f"), "a sign inside a byte")
		XCTAssertNil(Data(hexString: "0 "))
		XCTAssertNil(Data(hexString: "é1"))
	}
}

final class TriggerEffectTests: XCTestCase {
	private func params(_ bytes: [UInt8]) -> [UInt8] { bytes + [UInt8](repeating: 0, count: 10 - bytes.count) }

	func testOffAndUnknown() {
		XCTAssertEqual(TriggerEffect(type: 0x00, params: params([])), .off)
		XCTAssertEqual(TriggerEffect(type: 0x05, params: params([])), .off)
		XCTAssertNil(TriggerEffect(type: 0x7F, params: params([])))
		XCTAssertNil(TriggerEffect(type: 0x21, params: [1, 2]), "too few bytes")
	}

	func testSimpleWeapon() {
		XCTAssertEqual(TriggerEffect(type: 0x02, params: params([51, 102, 255])),
					   .weapon(start: 0.2, end: 0.4, strength: 1))
	}

	func testZonedFeedback() {
		// Zones 0 and 9 on; zone 0 strength 7 (full), zone 9 strength 0 (one eighth).
		let mask: UInt16 = 1 | 1 << 9
		let effect = TriggerEffect(type: 0x21, params: params([UInt8(mask & 0xFF), UInt8(mask >> 8), 7, 0, 0, 0]))
		guard case .feedback(let s)? = effect else { return XCTFail("\(String(describing: effect))") }
		XCTAssertEqual(s.count, 10)
		XCTAssertEqual(s[0], 1)
		XCTAssertEqual(s[9], 0.125)
		XCTAssertEqual(s[1...8].reduce(0, +), 0)
	}

	func testZonedWeaponUsesFirstAndLastZone() {
		let mask: UInt16 = 1 << 2 | 1 << 5
		let effect = TriggerEffect(type: 0x25, params: params([UInt8(mask & 0xFF), UInt8(mask >> 8), 3]))
		XCTAssertEqual(effect, .weapon(start: 2.0 / 9, end: 5.0 / 9, strength: 0.5))
		XCTAssertEqual(TriggerEffect(type: 0x25, params: params([0, 0, 3])), .off, "no zones")
	}
}

final class LogMaskingTests: XCTestCase {
	func testHidesAddresses() {
		XCTAssertEqual(maskAddresses("Connecting to 192.168.1.20:9295"), "Connecting to <address>:9295")
		XCTAssertEqual(maskAddresses("candidate fe80::1c2b:3a4d:5e6f:7a8b%en0"), "candidate <address>%en0")
		XCTAssertEqual(maskAddresses("mac a0:b1:c2:d3:e4:f5 seen"), "mac <address> seen")
		XCTAssertEqual(maskNames("Couldn’t connect to PS5-304 over the internet.", ["", "PS5-304"]),
					   "Couldn’t connect to <console> over the internet.")
		XCTAssertEqual(maskNames("No console named here", ["PS5-304"]), "No console named here")
	}

	func testLeavesOrdinaryTextAlone() {
		for line in ["PSN: no answer from the console yet; asking again",
					 "session.c:123: something", "Bitrate 15.5 Mbps", "at 12:30"] {
			XCTAssertEqual(maskAddresses(line), line)
		}
	}
}

/// Pairing: how chiaki's answer is read, and that a failure is reported rather than quitting the app.
final class PairingTests: XCTestCase {
	private func result(success: Bool, reached: Bool) -> CWRegistResult {
		var r = CWRegistResult()
		r.success = success
		r.reached = reached
		r.is_ps5 = true
		withUnsafeMutableBytes(of: &r.server_nickname) { raw in
			for (i, b) in "Living Room".utf8.enumerated() { raw[i] = b }
		}
		withUnsafeMutableBytes(of: &r.regist_key) { raw in for i in 0..<16 { raw[i] = UInt8(0x30 + i % 10) } }
		withUnsafeMutableBytes(of: &r.rp_key) { raw in for i in 0..<16 { raw[i] = UInt8(i) } }
		withUnsafeMutableBytes(of: &r.server_mac) { raw in for i in 0..<6 { raw[i] = UInt8(0xA0 + i) } }
		return r
	}

	func testSuccessGivesTheConsoleAndItsKeys() throws {
		let paired = try RegistrationService.outcome(result(success: true, reached: true)).get()
		XCTAssertEqual(paired.nickname, "Living Room")
		XCTAssertEqual(paired.hostID, "A0A1A2A3A4A5")
		XCTAssertTrue(paired.isPS5)
		XCTAssertEqual(paired.keys.registKey, Data("0123456789012345".utf8))
		XCTAssertEqual(paired.keys.rpKey, Data(0..<16))
	}

	func testAConsoleThatAnsweredAndSaidNoIsAWrongCode() {
		XCTAssertThrowsError(try RegistrationService.outcome(result(success: false, reached: true)).get()) {
			XCTAssertEqual($0 as? RegistrationError, .rejected)
		}
	}

	func testAConsoleThatNeverAnsweredIsUnreachable() {
		XCTAssertThrowsError(try RegistrationService.outcome(result(success: false, reached: false)).get()) {
			XCTAssertEqual($0 as? RegistrationError, .unreachable)
		}
	}

	/// The crash: macOS raised SIGPIPE on a send the system had cut off, which quit Couchwire.
	/// A write to a closed socket must come back as EPIPE instead.
	func testBrokenPipeIsAnErrorNotAQuit() {
		var fds: [Int32] = [0, 0]
		XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
		close(fds[1])
		defer { close(fds[0]) }
		let sent = write(fds[0], "x", 1)
		XCTAssertEqual(sent, -1)
		XCTAssertEqual(errno, EPIPE)
	}

	/// Pairing with nothing at the address fails with "didn't answer", and the app is still running.
	func testPairingWithNoConsoleFailsCleanly() async {
		_ = cw_init()
		let account = Data(repeating: 7, count: 8).base64EncodedString()
		let started = Date()
		do {
			_ = try await RegistrationService().register(address: "127.0.0.1", accountID: account, pin: "12345678", ps5: true)
			XCTFail("nothing should answer on this Mac")
		} catch {
			XCTAssertEqual(error as? RegistrationError, .unreachable)
		}
		XCTAssertLessThan(Date().timeIntervalSince(started), 10)
	}
}

/// Spotting macOS blocking Couchwire from the local network, and the help shown for it.
final class LocalNetworkTests: XCTestCase {
	func testRecognisesARefusedDiscoveryAsk() {
		XCTAssertTrue(LocalNetworkWatch.isRefusal("Discovery failed to send: No route to host"))
		XCTAssertFalse(LocalNetworkWatch.isRefusal("Discovery failed to send: Network is down"))
		XCTAssertFalse(LocalNetworkWatch.isRefusal("Session request connect failed: Network error"))
	}

	func testBlockedOnlyWhileRefusalsKeepComingOnANetwork() {
		XCTAssertTrue(LocalNetworkWatch.isBlocked(secondsSinceRefusal: 0.5, onLocalNetwork: true))
		XCTAssertFalse(LocalNetworkWatch.isBlocked(secondsSinceRefusal: 5, onLocalNetwork: true), "refusals stopped: access is back")
		XCTAssertFalse(LocalNetworkWatch.isBlocked(secondsSinceRefusal: 0.5, onLocalNetwork: false), "no network: not the setting's fault")
		XCTAssertFalse(LocalNetworkWatch.isBlocked(secondsSinceRefusal: .infinity, onLocalNetwork: true))
	}

	func testARefusalLineMarksIt() {
		let before = LocalNetworkWatch.shared.secondsSinceRefusal
		logFromCore(Int32(CW_LOG_ERROR.rawValue), "Discovery failed to send: No route to host")
		XCTAssertLessThan(LocalNetworkWatch.shared.secondsSinceRefusal, 1)
		XCTAssertLessThan(LocalNetworkWatch.shared.secondsSinceRefusal, before)
	}

	@MainActor func testHelpIsAddedOnce() {
		let once = AppModel.withLocalNetworkHelp("Couldn’t connect.")
		XCTAssertTrue(once.hasSuffix(AppModel.localNetworkHelp))
		XCTAssertEqual(AppModel.withLocalNetworkHelp(once), once)
	}
}

/// Blaming another app's peer-to-peer Wi-Fi (AirDrop's link) for loss, as with Bounce's search every 5 minutes.
final class PeerWiFiTests: XCTestCase {
	/// Half-second samples from `from` to `to` s.
	private func feed(_ d: inout PeerWiFiDetector, from: Double, to: Double, used: (Double) -> Bool, loss: (Double) -> Bool) -> Int {
		var linkedNow = 0
		var t = from
		while t < to {
			if d.add(time: t, linkUsed: used(t), loss: loss(t)) { linkedNow += 1 }
			t += 0.5
		}
		return linkedNow
	}

	/// The pattern from the 29 Nov stream: the link used at 0, 300, 600 s; loss from 1 s after each for 15 s.
	func testBurstsThatStartWithTheLinkAreBlamed() {
		var d = PeerWiFiDetector()
		let starts: [Double] = [0, 300, 600]
		let used = { (t: Double) in starts.contains { t >= $0 && t < $0 + 18 && Int(t * 2) % 6 == 0 } }
		let loss = { (t: Double) in starts.contains { t >= $0 + 1 && t < $0 + 16 } }
		XCTAssertEqual(feed(&d, from: 0, to: 299, used: used, loss: loss), 1)
		XCTAssertFalse(d.suspected, "one burst could be chance")
		XCTAssertEqual(feed(&d, from: 299, to: 900, used: used, loss: loss), 2)
		XCTAssertTrue(d.suspected)
		XCTAssertEqual(d.linked, 3)
	}

	func testLossWithoutTheLinkIsNotBlamed() {
		var d = PeerWiFiDetector()
		let loss = { (t: Double) in Int(t) % 120 < 5 }
		XCTAssertEqual(feed(&d, from: 0, to: 600, used: { _ in false }, loss: loss), 0)
		XCTAssertFalse(d.suspected)
	}

	func testTheLinkWithoutLossIsNotBlamed() {
		var d = PeerWiFiDetector()
		XCTAssertEqual(feed(&d, from: 0, to: 600, used: { Int($0) % 300 < 18 }, loss: { _ in false }), 0)
	}

	/// Loss that was already going on before the link came up isn't a new burst.
	func testOngoingLossIsNotCountedAgain() {
		var d = PeerWiFiDetector()
		XCTAssertEqual(feed(&d, from: 0, to: 120, used: { t in t >= 30 && t < 48 }, loss: { _ in true }), 0)
	}

	func testReadsTheAWDLCounter() {
		XCTAssertNotNil(AWDLCounter.sent(), "awdl0 exists on Macs with Wi-Fi")
	}
}

/// Blaming AirDrop itself, when it's on for the whole stream. Times and jitter are from the streams of 22 Dec 2026.
final class AirDropTests: XCTestCase {
	/// Half-second samples up to `to` s, losing frames in the sample each of `losses` falls in. Returns when it was blamed.
	private func feed(_ d: inout AirDropDetector, from: Double = 0, to: Double, on: Bool = true, losses: [Double], jitter: Double) -> [Double] {
		var blamed: [Double] = []
		var t = from
		while t < to {
			let lost = losses.contains { $0 >= t && $0 < t + 0.5 }
			if d.add(time: t, airDropOn: on, framesLost: lost, jitterMs: jitter) { blamed.append(t) }
			t += 0.5
		}
		return blamed
	}

	/// 17 minutes of short, scattered stutters that never counted as struggling.
	func testScatteredStuttersWithAirDropOnAreBlamedOnce() {
		var d = AirDropDetector()
		let losses = [39.8, 78.6, 447.2, 465.0, 508.5, 1002.4, 1049.6]
		XCTAssertEqual(feed(&d, to: 1053, losses: losses, jitter: 9.7), [78.5])
		XCTAssertTrue(d.suspected)
	}

	/// The very same stutters slip past the other two detectors, which is why this one exists.
	func testTheOtherDetectorsMissThem() {
		let losses = [39.8, 78.6, 447.2, 465.0, 508.5, 1002.4, 1049.6]
		var peer = PeerWiFiDetector()
		var struggle = StruggleDetector()
		var lost = 0
		for i in 0..<2106 {
			let t = Double(i) / 2
			let now = losses.contains { $0 >= t && $0 < t + 0.5 }
			if now { lost += 4 }
			_ = peer.add(time: t, linkUsed: true, loss: now)
			var s = StreamStats.Snapshot()
			s.framesLost = lost
			s.pingMs = 5
			s.pingJitterMs = 9.7
			struggle.add(s)
		}
		XCTAssertFalse(peer.suspected)
		XCTAssertFalse(struggle.struggling)
	}

	func testACleanStreamWithAirDropOnIsNotBlamed() {
		var d = AirDropDetector()
		XCTAssertEqual(feed(&d, to: 1200, losses: [], jitter: 12), [])
		XCTAssertFalse(d.suspected)
	}

	func testLossOnASteadyConnectionIsNotBlamed() {
		var d = AirDropDetector()
		XCTAssertEqual(feed(&d, to: 600, losses: [60, 120, 300], jitter: 1.5), [])
	}

	func testStuttersWithAirDropOffAreNotBlamed() {
		var d = AirDropDetector()
		XCTAssertEqual(feed(&d, to: 600, on: false, losses: [60, 120, 300], jitter: 12), [])
	}

	/// The stream settling, one long burst and bursts far apart each count as at most one.
	func testNeedsTwoSeparateRecentBursts() {
		var settling = AirDropDetector()
		XCTAssertEqual(feed(&settling, to: 300, losses: [2, 60], jitter: 12), [])
		var long = AirDropDetector()
		XCTAssertEqual(feed(&long, to: 300, losses: Array(stride(from: 60, to: 90, by: 0.5)), jitter: 12), [])
		var apart = AirDropDetector()
		XCTAssertEqual(feed(&apart, to: 900, losses: [60, 700], jitter: 12), [])
	}

	/// Turning AirDrop off takes the tip away, and turning it back on starts afresh.
	func testTurningAirDropOffClearsIt() {
		var d = AirDropDetector()
		XCTAssertEqual(feed(&d, to: 100, losses: [40, 80], jitter: 9), [80])
		_ = feed(&d, from: 100, to: 101, on: false, losses: [], jitter: 9)
		XCTAssertFalse(d.suspected)
		XCTAssertEqual(feed(&d, from: 101, to: 200, losses: [150], jitter: 9), [])
	}
}

/// Spotting a console that took the request but never started the stream (seen 13 Dec 2026: 45 s of
/// waiting, then "Unknown Error in Stream Connection", until the PS5 was restarted).
final class StalledStartTests: XCTestCase {
	/// The lines chiaki logged for it, in order.
	private let stalled = [
		"Ctrl did not receive session id",
		"Takion recv failed: Connection refused",
		"Takion hasn't received init ack yet, retrying init [attempt 2] ...",
		"Takion recv failed: Connection refused",
		"Takion failed to receive init ack",
		"Senkusha connect timeout",
		"Takion recv failed: Connection refused",
		"Takion failed to receive init ack",
	]

	func testFiresOnceWhenTheStreamPortIsRefusedAfterNoSessionID() {
		let watch = StalledStartWatch()
		XCTAssertEqual(stalled.map(watch.note), [false, false, false, false, true, false, false, false])
	}

	func testNoSessionIDAloneIsFine() {
		// Some consoles never send one and stream fine with chiaki's stand-in.
		let watch = StalledStartWatch()
		XCTAssertFalse(watch.note("Ctrl did not receive session id"))
		XCTAssertFalse(watch.note("Takion failed to receive init ack"), "lost on the way, not refused")
	}

	func testRefusalWithASessionIDIsLeftToChiaki() {
		let watch = StalledStartWatch()
		XCTAssertFalse(watch.note("Takion recv failed: Connection refused"))
		XCTAssertFalse(watch.note("Takion failed to receive init ack"))
	}

	@MainActor func testMessageNamesTheConsoleAndHowToRestartIt() {
		let ps5 = StreamSession.stalledStartMessage("PS5-304", ps5: true)
		XCTAssertTrue(ps5.hasPrefix("PS5-304 answered"))
		XCTAssertTrue(ps5.contains("Restart PS5"))
		XCTAssertTrue(StreamSession.stalledStartMessage("Living room", ps5: false).contains("Restart PS4"))
	}
}
