import AppKit
import XCTest
@testable import Couchwire

final class KeyboardMouseTests: XCTestCase {
	private let w: UInt16 = 13, a: UInt16 = 0, s: UInt16 = 1, d: UInt16 = 2, space: UInt16 = 49

	func testWASDTiltsTheLeftStickFully() {
		var st = KeyboardMouseState()
		st.key(w, down: true)
		XCTAssertEqual(st.output.leftX, 0)
		XCTAssertEqual(st.output.leftY, -32767)   // up is negative
		st.key(w, down: false)
		st.key(d, down: true)
		XCTAssertEqual(st.output.leftX, 32767)
		XCTAssertEqual(st.output.leftY, 0)
	}

	func testDiagonalsStayOnTheCircle() {
		var st = KeyboardMouseState()
		st.key(w, down: true)
		st.key(a, down: true)
		let out = st.output
		XCTAssertEqual(out.leftX, -23170)
		XCTAssertEqual(out.leftY, -23170)
		let length = (Double(out.leftX) * Double(out.leftX) + Double(out.leftY) * Double(out.leftY)).squareRoot()
		XCTAssertEqual(length, 32767, accuracy: 2)
	}

	func testOppositeKeysCancel() {
		var st = KeyboardMouseState()
		st.key(a, down: true)
		st.key(d, down: true)
		XCTAssertEqual(st.output.leftX, 0)
	}

	func testButtonsAndTriggers() {
		var st = KeyboardMouseState()
		XCTAssertTrue(st.key(space, down: true))
		XCTAssertTrue(st.mouseButton(0, down: true))   // left click: R2
		XCTAssertTrue(st.mouseButton(1, down: true))   // right click: L2
		let out = st.output
		XCTAssertEqual(out.buttons, UInt32(CW_BUTTON_CROSS))
		XCTAssertEqual(out.r2, 255)
		XCTAssertEqual(out.l2, 255)
		st.releaseAll()
		XCTAssertEqual(st.output, KeyboardMouseOutput())
	}

	func testUnmappedKeysAreIgnored() {
		var st = KeyboardMouseState()
		XCTAssertFalse(st.key(50, down: true))   // ` isn't mapped
		XCTAssertFalse(st.mouseButton(5, down: true))
		XCTAssertEqual(st.output, KeyboardMouseOutput())
	}

	func testLookKeysOverrideTheMouse() {
		var st = KeyboardMouseState()
		st.mouseStick = (1000, 2000)
		XCTAssertEqual(st.output.rightX, 1000)
		st.key(37, down: true)   // L: look right
		XCTAssertEqual(st.output.rightX, 32767)
		XCTAssertEqual(st.output.rightY, 0)
	}

	func testMouseButtonsNoLongerDownAreLetGo() {
		var st = KeyboardMouseState()
		st.mouseButton(0, down: true)
		st.mouseButton(1, down: true)
		XCTAssertFalse(st.releaseMouseButtons(notIn: 0b11))   // both still down
		XCTAssertTrue(st.releaseMouseButtons(notIn: 0b10))    // the left button's up went elsewhere
		XCTAssertEqual(st.output.r2, 0)
		XCTAssertEqual(st.output.l2, 255)
	}

	func testOnlyLeftShiftCountsForL3() {
		// Raw modifier flags: the generic Shift bit (0x20000) plus each key's own bit.
		XCTAssertTrue(KeyboardMouseState.leftShiftDown(modifierFlags: 0x20002))
		XCTAssertFalse(KeyboardMouseState.leftShiftDown(modifierFlags: 0x20004))   // Right Shift only
		XCTAssertTrue(KeyboardMouseState.leftShiftDown(modifierFlags: 0x20006))    // both
		XCTAssertFalse(KeyboardMouseState.leftShiftDown(modifierFlags: 0))
	}

	// MARK: Keys from the stream window

	private func keyEvent(_ code: UInt16, down: Bool, flags: NSEvent.ModifierFlags = []) -> NSEvent {
		NSEvent.keyEvent(with: down ? .keyDown : .keyUp, location: .zero, modifierFlags: flags, timestamp: 0,
						 windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
						 isARepeat: false, keyCode: code)!
	}

	@MainActor
	func testAKeyLetGoWhileCommandIsHeldIsReleased() throws {
		try XCTSkipUnless(KeyboardMouseSettings.enabled, "Keyboard and mouse is switched off in Settings")
		var sent: [KeyboardMouseOutput] = []
		let input = KeyboardMouseInput { sent.append($0) }
		input.streaming = true
		XCTAssertTrue(input.key(keyEvent(w, down: true), down: true))
		XCTAssertEqual(sent.last?.leftY, -32767)
		// Command pressed while W is held, then W let go.
		XCTAssertFalse(input.key(keyEvent(d, down: true, flags: .command), down: true))   // a shortcut
		XCTAssertTrue(input.key(keyEvent(w, down: false, flags: .command), down: false))
		XCTAssertEqual(sent.last, KeyboardMouseOutput())
	}

	@MainActor
	func testKeysWaitForTheStreamAndAreLetGoWhenItStops() throws {
		try XCTSkipUnless(KeyboardMouseSettings.enabled, "Keyboard and mouse is switched off in Settings")
		var sent: [KeyboardMouseOutput] = []
		let input = KeyboardMouseInput { sent.append($0) }
		XCTAssertFalse(input.key(keyEvent(w, down: true), down: true))   // still connecting
		XCTAssertTrue(sent.isEmpty)
		input.streaming = true
		XCTAssertTrue(input.key(keyEvent(w, down: true), down: true))
		input.streaming = false
		XCTAssertEqual(sent.last, KeyboardMouseOutput())
	}

	func testEscGoesBackAndCommandIsNeverMapped() {
		XCTAssertEqual(KeyboardMouseState.keys[53], .button(CW_BUTTON_CIRCLE))
		XCTAssertNil(KeyboardMouseState.keys[55])   // Command stays free for shortcuts
	}

	// MARK: Mouse look

	/// Moves at a steady `speed` (points per second, to the right) with reports `eventHz` times a second,
	/// ticking 120 times a second, and returns each tick's tilt from 0 to 1 after `warmUp` seconds.
	private func steadyTilts(speed: Double, eventHz: Double, sensitivity: Double = 1,
							 seconds: Double = 0.6, warmUp: Double = 0.2) -> [Double] {
		var m = MouseStick()
		m.sensitivity = sensitivity
		var out: [Double] = []
		var nextEvent = 0.0
		let start = 1000.0
		for i in 1...Int(seconds * 120) {
			let now = Double(i) / 120
			while nextEvent <= now {
				m.move(dx: speed / eventHz, dy: 0, at: start + nextEvent)
				nextEvent += 1 / eventHz
			}
			let p = m.tick(at: start + now)
			if now >= warmUp { out.append(Double(p.x) / 32767) }
		}
		return out
	}

	func testDelayedReportCannotReverseMouseLook() {
		var stick = MouseStick()
		stick.move(dx: 4, dy: 0, at: 10)
		stick.move(dx: 4, dy: 0, at: 9.98)
		XCTAssertGreaterThan(stick.tick(at: 10).x, 0)
	}

	func testStillMouseLeavesTheStickCentred() {
		var m = MouseStick()
		let p = m.tick(at: 10)
		XCTAssertEqual(p.x, 0)
		XCTAssertEqual(p.y, 0)
	}

	func testMovingRightAndDownTiltsRightAndDown() {
		var m = MouseStick()
		var p = (x: Int16(0), y: Int16(0))
		for i in 0..<5 {
			let t = 10 + Double(i) / 120
			m.move(dx: 5, dy: 5, at: t)
			p = m.tick(at: t)
		}
		XCTAssertGreaterThan(p.x, 0)
		XCTAssertGreaterThan(p.y, 0)
		XCTAssertEqual(p.x, p.y)
	}

	/// A trackpad reports about 60 times a second, half the tick rate. The stick must hold steady at the
	/// right tilt, not shake between ticks with and without a report.
	func testTrackpadRateGivesASteadyTilt() {
		for speed in [100.0, 300, 800] {
			let tilts = steadyTilts(speed: speed, eventHz: 60)
			let want = MouseStick.tilt(speed: speed, sensitivity: 1)
			for t in tilts { XCTAssertEqual(t, want, accuracy: 0.01, "\(speed) pt/s") }
		}
	}

	func testTrackpadAndMouseRatesTiltTheSame() {
		for hz in [60.0, 90, 125, 1000] {
			let tilts = steadyTilts(speed: 400, eventHz: hz)
			let mean = tilts.reduce(0, +) / Double(tilts.count)
			XCTAssertEqual(mean, MouseStick.tilt(speed: 400, sensitivity: 1), accuracy: 0.01, "\(hz) Hz")
			XCTAssertLessThan(tilts.max()! - tilts.min()!, 0.02, "\(hz) Hz shakes")
		}
	}

	func testSlowMovementStillClearsTheDeadZone() {
		let tilts = steadyTilts(speed: 10, eventHz: 60)
		XCTAssertGreaterThanOrEqual(tilts.min()!, MouseStick.lift)
	}

	func testFastMovementIsCapped() {
		let tilts = steadyTilts(speed: 20000, eventHz: 60)
		for t in tilts { XCTAssertEqual(t, 1, accuracy: 0.001) }
	}

	func testHigherSensitivityTiltsFurther() {
		func tilt(_ sensitivity: Double) -> Double { steadyTilts(speed: 200, eventHz: 60, sensitivity: sensitivity).last! }
		XCTAssertGreaterThan(tilt(2), tilt(1))
		XCTAssertGreaterThan(tilt(1), tilt(0.5))
	}

	func testInvertFlipsUpAndDown() {
		var m = MouseStick()
		m.invertY = true
		var p = (x: Int16(0), y: Int16(0))
		for i in 0..<5 {
			let t = 10 + Double(i) / 120
			m.move(dx: 0, dy: 5, at: t)
			p = m.tick(at: t)
		}
		XCTAssertLessThan(p.y, 0)
	}

	func testStickCentresSoonAfterTheMovementStops() {
		var m = MouseStick()
		for i in 0..<30 { m.move(dx: 10, dy: 0, at: 10 + Double(i) / 60) }
		let last = 10 + 29.0 / 60
		XCTAssertGreaterThan(m.tick(at: last + 0.01).x, 0)   // between reports: still moving
		XCTAssertEqual(m.tick(at: last + 0.05).x, 0)          // three reports missed: stopped
	}

	func testAPauseDoesNotChangeTheLearnedReportRate() {
		var m = MouseStick()
		for i in 0..<30 { m.move(dx: 5, dy: 0, at: 10 + Double(i) / 60) }
		let learned = m.interval
		XCTAssertEqual(learned, 1.0 / 60, accuracy: 0.0005)
		m.move(dx: 5, dy: 0, at: 12)   // after a pause of a second and a half
		XCTAssertEqual(m.interval, learned)
	}

	// MARK: Merging with a controller

	func testMergeCombinesButtonsAndOverridesOnlyTiltedSticks() {
		var pad = cw_controller_idle()
		pad.buttons = UInt32(CW_BUTTON_L1)
		pad.left_x = 1000
		pad.right_x = -2000
		pad.r2 = 100
		var km = KeyboardMouseOutput()
		km.buttons = UInt32(CW_BUTTON_CROSS)
		km.rightX = 30000
		km.r2 = 255
		let merged = ControllerInput.merge(pad: pad, keyboardMouse: km)
		XCTAssertEqual(merged.buttons, UInt32(CW_BUTTON_L1 | CW_BUTTON_CROSS))
		XCTAssertEqual(merged.left_x, 1000)      // keyboard left stick untouched: controller's stays
		XCTAssertEqual(merged.right_x, 30000)    // mouse is tilting: it wins
		XCTAssertEqual(merged.r2, 255)
	}

	func testMergeWithNothingHeldIsTheController() {
		var pad = cw_controller_idle()
		pad.buttons = UInt32(CW_BUTTON_SQUARE)
		pad.left_y = -5000
		let merged = ControllerInput.merge(pad: pad, keyboardMouse: KeyboardMouseOutput())
		XCTAssertEqual(merged.buttons, pad.buttons)
		XCTAssertEqual(merged.left_y, -5000)
	}
}
