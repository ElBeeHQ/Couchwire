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

	func testStillMouseLeavesTheStickCentred() {
		var m = MouseStick()
		let p = m.tick(dt: 1.0 / 120)
		XCTAssertEqual(p.x, 0)
		XCTAssertEqual(p.y, 0)
	}

	func testMovingRightAndDownTiltsRightAndDown() {
		var m = MouseStick()
		var p = (x: Int16(0), y: Int16(0))
		for _ in 0..<5 {
			m.move(dx: 5, dy: 5)
			p = m.tick(dt: 1.0 / 120)
		}
		XCTAssertGreaterThan(p.x, 0)
		XCTAssertGreaterThan(p.y, 0)
		XCTAssertEqual(p.x, p.y)
	}

	func testSlowMovementStillClearsTheDeadZone() {
		var m = MouseStick()
		var p = (x: Int16(0), y: Int16(0))
		for _ in 0..<10 {
			m.move(dx: 0.2, dy: 0)
			p = m.tick(dt: 1.0 / 120)
		}
		XCTAssertGreaterThan(Double(p.x) / 32767, MouseStick.lift * 0.9)
	}

	func testFastMovementIsCapped() {
		var m = MouseStick()
		var p = (x: Int16(0), y: Int16(0))
		for _ in 0..<20 {
			m.move(dx: 500, dy: 0)
			p = m.tick(dt: 1.0 / 120)
		}
		XCTAssertLessThanOrEqual(p.x, 32767)
		XCTAssertGreaterThan(p.x, 32000)
	}

	func testHigherSensitivityTiltsFurther() {
		func tilt(_ sensitivity: Double) -> Int16 {
			var m = MouseStick()
			m.sensitivity = sensitivity
			var p = (x: Int16(0), y: Int16(0))
			for _ in 0..<10 {
				m.move(dx: 3, dy: 0)
				p = m.tick(dt: 1.0 / 120)
			}
			return p.x
		}
		XCTAssertGreaterThan(tilt(2), tilt(1))
		XCTAssertGreaterThan(tilt(1), tilt(0.5))
	}

	func testInvertFlipsUpAndDown() {
		var m = MouseStick()
		m.invertY = true
		var p = (x: Int16(0), y: Int16(0))
		for _ in 0..<5 {
			m.move(dx: 0, dy: 5)
			p = m.tick(dt: 1.0 / 120)
		}
		XCTAssertLessThan(p.y, 0)
	}

	func testStickReturnsToCentreWhenTheMouseStops() {
		var m = MouseStick()
		for _ in 0..<5 {
			m.move(dx: 10, dy: 0)
			_ = m.tick(dt: 1.0 / 120)
		}
		var p = (x: Int16(1), y: Int16(0))
		for _ in 0..<10 { p = m.tick(dt: 1.0 / 120) }
		XCTAssertEqual(p.x, 0)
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
