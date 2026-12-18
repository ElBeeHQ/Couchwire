import AppKit
import QuartzCore
import os

/// What the keyboard and mouse add to the controller state.
struct KeyboardMouseOutput: Equatable {
	var buttons: UInt32 = 0
	var l2: UInt8 = 0
	var r2: UInt8 = 0
	var leftX: Int16 = 0, leftY: Int16 = 0
	var rightX: Int16 = 0, rightY: Int16 = 0
}

/// The keyboard and mouse layout, and the keys and buttons currently held. Pure, so it can be tested.
///
/// WASD moves (left stick), the mouse or IJKL looks (right stick), the arrows are the D-pad, and
/// Esc is Circle, which goes back in the PS5's menus (while the pointer is captured, Esc lets it go).
/// The layout is fixed for now; it follows what most PC games use.
struct KeyboardMouseState {
	enum Direction { case up, down, left, right }
	enum Action: Equatable {
		case button(Int)
		case leftStick(Direction)
		case rightStick(Direction)
		case l2, r2
	}

	/// macOS virtual key codes (kVK_…).
	static let keys: [UInt16: Action] = [
		13: .leftStick(.up), 0: .leftStick(.left), 1: .leftStick(.down), 2: .leftStick(.right),       // W A S D
		34: .rightStick(.up), 38: .rightStick(.left), 40: .rightStick(.down), 37: .rightStick(.right), // I J K L
		126: .button(CW_BUTTON_DPAD_UP), 125: .button(CW_BUTTON_DPAD_DOWN),
		123: .button(CW_BUTTON_DPAD_LEFT), 124: .button(CW_BUTTON_DPAD_RIGHT),
		49: .button(CW_BUTTON_CROSS), 36: .button(CW_BUTTON_CROSS), 76: .button(CW_BUTTON_CROSS),  // Space, Return, Enter
		51: .button(CW_BUTTON_CIRCLE), 8: .button(CW_BUTTON_CIRCLE), 53: .button(CW_BUTTON_CIRCLE), // Delete, C, Esc (back)
		15: .button(CW_BUTTON_SQUARE),                                                              // R
		3: .button(CW_BUTTON_TRIANGLE),                                                             // F
		12: .button(CW_BUTTON_L1), 14: .button(CW_BUTTON_R1),                                       // Q E
		6: .l2, 7: .r2,                                                                             // Z X
		56: .button(CW_BUTTON_L3), 9: .button(CW_BUTTON_R3),                                        // Left Shift, V
		48: .button(CW_BUTTON_OPTIONS), 31: .button(CW_BUTTON_OPTIONS),                            // Tab, O
		46: .button(CW_BUTTON_CREATE),                                                              // M
		17: .button(CW_BUTTON_TOUCHPAD),                                                            // T
		35: .button(CW_BUTTON_PS),                                                                  // P
	]
	static let leftShift: UInt16 = 56
	/// Left button R2 (fire), right button L2 (aim), middle button R3.
	static let mouseButtons: [Int: Action] = [0: .r2, 1: .l2, 2: .button(CW_BUTTON_R3)]

	private(set) var heldKeys: Set<UInt16> = []
	private(set) var heldMouse: Set<Int> = []
	/// Right stick from the mouse, used while no look key is held.
	var mouseStick: (x: Int16, y: Int16) = (0, 0)

	/// Returns whether the key is part of the layout.
	@discardableResult
	mutating func key(_ code: UInt16, down: Bool) -> Bool {
		guard Self.keys[code] != nil else { return false }
		if down { heldKeys.insert(code) } else { heldKeys.remove(code) }
		return true
	}

	@discardableResult
	mutating func mouseButton(_ number: Int, down: Bool) -> Bool {
		guard Self.mouseButtons[number] != nil else { return false }
		if down { heldMouse.insert(number) } else { heldMouse.remove(number) }
		return true
	}

	mutating func releaseAll() {
		heldKeys.removeAll()
		heldMouse.removeAll()
		mouseStick = (0, 0)
	}

	/// Lets go of mouse buttons that aren't down any more (`pressed` as in `NSEvent.pressedMouseButtons`),
	/// in case a button-up went elsewhere. Returns whether anything changed.
	@discardableResult
	mutating func releaseMouseButtons(notIn pressed: Int) -> Bool {
		let gone = heldMouse.filter { pressed & (1 << $0) == 0 }
		heldMouse.subtract(gone)
		return !gone.isEmpty
	}

	/// Whether Left Shift is down, from a flags-changed event's raw modifier flags. The generic Shift flag
	/// is also set by Right Shift, so this reads the left key's own bit (NX_DEVICELSHIFTKEYMASK).
	static func leftShiftDown(modifierFlags raw: UInt) -> Bool {
		raw & 0x2 != 0
	}

	var output: KeyboardMouseOutput {
		var out = KeyboardMouseOutput()
		var left = Set<Direction>(), right = Set<Direction>()
		let actions = heldKeys.compactMap { Self.keys[$0] } + heldMouse.compactMap { Self.mouseButtons[$0] }
		for action in actions {
			switch action {
			case .button(let flag): out.buttons |= UInt32(flag)
			case .leftStick(let d): left.insert(d)
			case .rightStick(let d): right.insert(d)
			case .l2: out.l2 = 255
			case .r2: out.r2 = 255
			}
		}
		(out.leftX, out.leftY) = Self.stick(left)
		if right.isEmpty {
			(out.rightX, out.rightY) = mouseStick
		} else {
			(out.rightX, out.rightY) = Self.stick(right)
		}
		return out
	}

	/// Full tilt in the held direction; diagonals stay on the stick's circle. Y down is positive.
	static func stick(_ held: Set<Direction>) -> (Int16, Int16) {
		let x = (held.contains(.right) ? 1 : 0) - (held.contains(.left) ? 1 : 0)
		let y = (held.contains(.down) ? 1 : 0) - (held.contains(.up) ? 1 : 0)
		let full: Int16 = x != 0 && y != 0 ? 23170 : 32767   // 32767 / √2
		return (Int16(x) * full, Int16(y) * full)
	}
}

/// Turns mouse and trackpad movement into right-stick tilt: the faster the pointer moves, the further
/// the stick tilts. Games read a stick as a turning speed, so this feels like mouse look.
///
/// Speed is measured from the events' own timestamps, not per tick. A trackpad reports about 60 times
/// a second and a mouse up to 1000, while the stick is sent 120 times a second; counting movement per
/// tick made a trackpad's speed jump between nothing and double on alternate ticks, so the stick
/// shook and averaged well short of where it should be.
struct MouseStick {
	/// 1 is the default; the setting runs from 0.25 to 4.
	var sensitivity: Double = 1
	var invertY = false
	/// Pointer speed, in points per second, that tilts the stick fully at sensitivity 1.
	static let fullSpeed: Double = 1500
	/// The least tilt that moves at all, so slow movements get past a game's dead zone.
	static let lift: Double = 0.2
	/// Below 1, slow and middling speeds tilt further than a straight line would, for finer aim
	/// without a slow feel.
	static let curve: Double = 0.7
	/// Movement over at least this long is averaged, to even out uneven reports.
	static let window: Double = 0.03
	/// The stick centres once no movement has arrived for this long, or for 2.5 report intervals if
	/// that's longer.
	static let stopAfter: Double = 0.025
	/// A gap between reports longer than this is a pause, not the report rate.
	static let longestGap: Double = 0.05

	private struct Sample { var t, dx, dy: Double }
	private var samples: [Sample] = []
	/// Time between reports, learned from the events.
	private(set) var interval: Double = 1.0 / 60
	private var intervalLearned = false
	/// Pointer speed at the last tick, in points per second.
	private(set) var speed = 0.0
	private var x = 0.0, y = 0.0

	/// One movement report; `t` is the event's own time, in seconds since startup.
	mutating func move(dx: Double, dy: Double, at t: Double) {
		if let last = samples.last {
			// A delayed event can follow a report stamped with system uptime.
			// Never let a backwards timestamp reverse the velocity estimate.
			guard t >= last.t else { return }
			let gap = t - last.t
			if gap > 0, gap < Self.longestGap {
				let g = max(0.000_25, gap)
				interval = intervalLearned ? interval + (g - interval) * 0.2 : g
				intervalLearned = true
			}
		}
		samples.append(Sample(t: t, dx: dx, dy: invertY ? -dy : dy))
	}

	mutating func reset() {
		samples.removeAll()
		speed = 0; x = 0; y = 0
	}

	/// Tilt, from 0 to 1, for a pointer speed.
	static func tilt(speed: Double, sensitivity: Double) -> Double {
		guard speed > 0.5 else { return 0 }
		let share = min(1, speed * sensitivity / fullSpeed)
		return lift + (1 - lift) * pow(share, curve)
	}

	/// Returns the stick position at `now` (same clock as the events; Y down positive).
	mutating func tick(at now: Double) -> (x: Int16, y: Int16) {
		let stop = max(Self.stopAfter, 2.5 * interval)
		guard let last = samples.last, now - last.t <= stop else {
			reset()
			return current
		}
		let from = now - max(Self.window, 3 * interval)
		if let keep = samples.firstIndex(where: { $0.t >= from }) {
			samples.removeFirst(keep)
		} else {
			samples.removeAll()
		}
		guard let first = samples.first else { reset(); return current }
		// Each report carries the movement since the one before, so n reports cover n intervals.
		let span = last.t - first.t + interval
		var sx = 0.0, sy = 0.0
		for s in samples { sx += s.dx; sy += s.dy }
		let vx = sx / span, vy = sy / span
		speed = (vx * vx + vy * vy).squareRoot()
		let tilt = Self.tilt(speed: speed, sensitivity: sensitivity)
		if tilt > 0 {
			x = vx / speed * tilt
			y = vy / speed * tilt
		} else {
			x = 0; y = 0
		}
		return current
	}

	/// How far the stick is tilted, from 0 to 1.
	var tilt: Double { min(1, (x * x + y * y).squareRoot()) }

	private var current: (x: Int16, y: Int16) {
		(Int16(clamping: Int((x * 32767).rounded())), Int16(clamping: Int((y * 32767).rounded())))
	}
}

/// Keyboard and mouse settings, read when they're needed so a change applies to the stream
/// that's playing.
enum KeyboardMouseSettings {
	static let enabledKey = "keyboardMouse"
	static let sensitivityKey = "mouseSensitivity"
	static let invertKey = "invertMouseY"

	static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
	static var sensitivity: Double {
		let v = UserDefaults.standard.double(forKey: sensitivityKey)
		return v > 0 ? min(4, max(0.25, v)) : 1
	}
	static var invertY: Bool { UserDefaults.standard.bool(forKey: invertKey) }
}

/// The stream window's keyboard and mouse. Keys arrive from the video view while it has focus,
/// so typing in other windows never reaches the console. Clicking the stream captures the
/// pointer for mouse look; Esc lets it go.
@MainActor
final class KeyboardMouseInput {
	/// The input of the stream window, for its Esc handling.
	static weak var active: KeyboardMouseInput?

	private var state = KeyboardMouseState()
	private var stick = MouseStick()
	private let send: (KeyboardMouseOutput) -> Void
	private var last = KeyboardMouseOutput()
	private var timer: Timer?
	private var look = LookStats()
	private weak var capturedWindow: NSWindow?
	private var windowAcceptedMoves = false
	/// Takes mouse movement while captured and swallows it, so it never reaches SwiftUI's hover
	/// handling: at a mouse's report rate that kept the main thread busy and made frames late.
	private var moveMonitor: Any?
	private let log = Logger(subsystem: "Couchwire", category: "Input")

	private(set) var captured = false {
		didSet { if captured != oldValue { onCaptureChange?(captured) } }
	}
	var onCaptureChange: ((Bool) -> Void)?

	/// The stream is playing. Before that (connecting, the PIN prompt) and after, keys and clicks
	/// aren't taken, and the pointer can't be captured.
	var streaming = false {
		didSet { if !streaming { releaseAll() } }
	}

	init(send: @escaping (KeyboardMouseOutput) -> Void) {
		self.send = send
		Self.active = self
	}

	// MARK: Keyboard

	/// Returns whether the key was used.
	func key(_ event: NSEvent, down: Bool) -> Bool {
		guard KeyboardMouseSettings.enabled, streaming else { return false }
		// Command shortcuts go to the menus. A key let go while Command is held still counts, or a key
		// held before Command was pressed would stay down.
		if down, event.modifierFlags.contains(.command) { return false }
		if down, event.isARepeat { return Self.isMapped(event.keyCode) }
		guard state.key(event.keyCode, down: down) else { return false }
		emit()
		return true
	}

	/// Shift, Control, Option and Command arrive as flag changes. Only Left Shift is mapped (L3).
	func flagsChanged(_ event: NSEvent) {
		guard KeyboardMouseSettings.enabled, streaming, event.keyCode == KeyboardMouseState.leftShift else { return }
		state.key(event.keyCode, down: KeyboardMouseState.leftShiftDown(modifierFlags: event.modifierFlags.rawValue))
		emit()
	}

	static func isMapped(_ code: UInt16) -> Bool { KeyboardMouseState.keys[code] != nil }

	// MARK: Mouse

	/// A click on the stream. The first click captures the pointer; after that, buttons are
	/// controller buttons. Returns whether the click was used.
	func mouseButton(_ number: Int, down: Bool, in window: NSWindow?) -> Bool {
		guard KeyboardMouseSettings.enabled, streaming else { return false }
		if !captured {
			if down, number == 0, let window { capture(window) }
			return down && number == 0
		}
		guard state.mouseButton(number, down: down) else { return false }
		emit()
		return true
	}


	private func capture(_ window: NSWindow) {
		guard !captured else { return }
		stick = MouseStick()
		stick.sensitivity = KeyboardMouseSettings.sensitivity
		stick.invertY = KeyboardMouseSettings.invertY
		capturedWindow = window
		windowAcceptedMoves = window.acceptsMouseMovedEvents
		window.acceptsMouseMovedEvents = true
		moveMonitor = NSEvent.addLocalMonitorForEvents(
			matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
		) { [weak self] event in
			guard let self, captured, event.window === capturedWindow else { return event }
			let now = ProcessInfo.processInfo.systemUptime
			// Event times share the uptime clock; fall back to now if one is missing or far off.
			let t = event.timestamp > 0 && abs(event.timestamp - now) < 1 ? event.timestamp : now
			let dx = Double(event.deltaX), dy = Double(event.deltaY)
			stick.move(dx: dx, dy: dy, at: t)
			look.event(distance: (dx * dx + dy * dy).squareRoot(), subtype: Int(event.subtype.rawValue))
			return nil
		}
		CGAssociateMouseAndMouseCursorPosition(0)
		NSCursor.hide()
		captured = true
		look = LookStats(start: ProcessInfo.processInfo.systemUptime)
		let t = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
			MainActor.assumeIsolated { self?.tick() }
		}
		RunLoop.main.add(t, forMode: .common)
		timer = t
		log.info("Pointer captured for mouse look")
	}

	/// Gives the pointer back. Returns whether it was captured.
	@discardableResult
	func release() -> Bool {
		guard captured else { return false }
		timer?.invalidate()
		timer = nil
		if let moveMonitor { NSEvent.removeMonitor(moveMonitor) }
		moveMonitor = nil
		CGAssociateMouseAndMouseCursorPosition(1)
		NSCursor.unhide()
		capturedWindow?.acceptsMouseMovedEvents = windowAcceptedMoves
		capturedWindow = nil
		captured = false
		stick.reset()
		state.mouseStick = (0, 0)
		for number in state.heldMouse { state.mouseButton(number, down: false) }
		emit()
		log.info("Pointer released")
		return true
	}

	/// Focus left the stream: let go of everything, as no key-up events will follow.
	func releaseAll() {
		release()
		state.releaseAll()
		emit()
	}

	private func tick() {
		let now = ProcessInfo.processInfo.systemUptime
		state.mouseStick = stick.tick(at: now)
		look.tick(speed: stick.speed, tilt: stick.tilt)
		if now - look.start >= 1 {
			if look.events > 0 { log.notice("\(self.look.line(seconds: now - self.look.start, interval: self.stick.interval, sensitivity: self.stick.sensitivity), privacy: .public)") }
			look = LookStats(start: now)
		}
		state.releaseMouseButtons(notIn: NSEvent.pressedMouseButtons)
		emit()
	}

	/// A second of mouse look, logged so the feel can be checked against real numbers.
	private struct LookStats {
		var start: Double = 0
		var events = 0
		var distance = 0.0
		var subtypes = Set<Int>()
		var movingTicks = 0
		var speedSum = 0.0, speedMax = 0.0
		var tiltSum = 0.0, tiltMax = 0.0

		mutating func event(distance d: Double, subtype: Int) {
			events += 1
			distance += d
			subtypes.insert(subtype)
		}

		mutating func tick(speed: Double, tilt: Double) {
			guard tilt > 0 else { return }
			movingTicks += 1
			speedSum += speed; speedMax = max(speedMax, speed)
			tiltSum += tilt; tiltMax = max(tiltMax, tilt)
		}

		func line(seconds: Double, interval: Double, sensitivity: Double) -> String {
			let n = Double(max(1, movingTicks))
			return String(format: "Mouse look: %.0f events/s every %.1f ms, %.0f pt, speed avg %.0f max %.0f pt/s, "
						  + "tilt avg %.2f max %.2f, sensitivity %.2f, subtype %@",
						  Double(events) / seconds, interval * 1000, distance, speedSum / n, speedMax,
						  tiltSum / n, tiltMax, sensitivity, subtypes.sorted().map(String.init).joined(separator: ","))
		}
	}

	private func emit() {
		let out = state.output
		guard out != last else { return }
		last = out
		send(out)
	}
}
