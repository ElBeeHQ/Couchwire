import Foundation
import os
import QuartzCore

private let coreLog = Logger(subsystem: "Couchwire", category: "Core")

func logFromCore(_ level: Int32, _ msg: UnsafePointer<CChar>?) {
	guard let msg else { return }
	let raw = String(cString: msg)
	switch level {
	case Int32(CW_LOG_ERROR.rawValue), Int32(CW_LOG_WARNING.rawValue):
		LocalNetworkWatch.shared.note(raw)
	default:
		// Info level isn't stored, so it stays as it was (readable with `log stream --level info`).
		if !keepCoreLog { coreLog.info("\(raw, privacy: .public)"); return }
	}
	// These lines are kept, so network addresses in them are hidden. The rest stays readable,
	// so a slow or failed connect can still be looked into.
	var s = maskAddresses(raw)
	// The one kept chiaki line that names the console.
	if s.hasSuffix(" successfully registered for Remote Play") { s = "<console> successfully registered for Remote Play" }
	switch level {
	case Int32(CW_LOG_ERROR.rawValue): coreLog.error("\(s, privacy: .public)")
	case Int32(CW_LOG_WARNING.rawValue): coreLog.warning("\(s, privacy: .public)")
	default:
		// Kept (notice) while an internet connection is being set up, so slow ones can be looked into.
		coreLog.notice("\(s, privacy: .public)")
	}
}

private let ipv4 = try! NSRegularExpression(pattern: #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#)
/// Three or more colon-separated hex groups: IPv6 addresses (and MAC addresses).
private let ipv6 = try! NSRegularExpression(pattern: #"(?<![0-9A-Za-z:])(?:[0-9A-Fa-f]{0,4}:){3,7}[0-9A-Fa-f]{0,4}(?![0-9A-Za-z:])"#)

/// Replaces IPv4, IPv6 and MAC addresses with "<address>".
func maskAddresses(_ s: String) -> String {
	guard s.contains(".") || s.contains(":") else { return s }
	var out = s
	for re in [ipv4, ipv6] {
		out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "<address>")
	}
	return out
}

/// Replaces each of `names` (console nicknames) in `s` with "<console>".
func maskNames(_ s: String, _ names: [String]) -> String {
	names.filter { !$0.isEmpty }.reduce(s) { $0.replacingOccurrences(of: $1, with: "<console>") }
}

/// Spots macOS blocking Couchwire's Local Network access. Discovery asks for consoles twice a second,
/// and while access is blocked every ask fails with "No route to host". This happens with no prompt:
/// after a network change, or after switching to another Mac account and back.
final class LocalNetworkWatch: @unchecked Sendable {
	static let shared = LocalNetworkWatch()
	/// With asks every 0.5 s, this long without a refusal means access is back.
	static let window: Double = 3
	private let lock = NSLock()
	private var refusedAt: CFTimeInterval = -.infinity

	/// Fed chiaki's error and warning lines.
	func note(_ line: String) {
		guard Self.isRefusal(line) else { return }
		lock.lock(); refusedAt = CACurrentMediaTime(); lock.unlock()
	}

	var secondsSinceRefusal: Double {
		lock.lock(); defer { lock.unlock() }
		return CACurrentMediaTime() - refusedAt
	}

	/// chiaki's line when a discovery ask can't be sent.
	static func isRefusal(_ line: String) -> Bool {
		line.hasPrefix("Discovery failed to send") && line.hasSuffix("No route to host")
	}

	/// Blocked: the Mac is on Wi-Fi or Ethernet, yet asks on it were refused just now. (Off any
	/// network, sends fail too, but that isn't something the setting can fix.)
	static func isBlocked(secondsSinceRefusal: Double, onLocalNetwork: Bool) -> Bool {
		onLocalNetwork && secondsSinceRefusal < window
	}
}

/// On while an internet connection is being set up. A plain flag: an off-by-one log line doesn't matter.
nonisolated(unsafe) var keepCoreLog = false

let cLog: CWLogCallback = { level, msg, _ in logFromCore(level, msg) }

// MARK: - Discovery

/// Continuously discovers consoles on the LAN. Callback is delivered on the main actor.
final class DiscoveryService: @unchecked Sendable {
	private var handle: OpaquePointer?
	private let onUpdate: @MainActor ([DiscoveredConsole]) -> Void
	/// Ties each run's results to that run, so a list from a stopped run that arrives late is ignored.
	private final class Run: @unchecked Sendable {
		weak var service: DiscoveryService?
		init(_ service: DiscoveryService) { self.service = service }
	}
	private var run: Run?

	init(onUpdate: @escaping @MainActor ([DiscoveredConsole]) -> Void) {
		self.onUpdate = onUpdate
	}

	var isRunning: Bool { handle != nil }

	/// Main thread. The interfaces to ask on are read now, so it's started again after a network change.
	func start() {
		guard handle == nil else { return }
		let run = Run(self)
		let ctx = Unmanaged.passRetained(run).toOpaque()
		handle = cw_discovery_start({ hosts, count, user in
			let run = Unmanaged<Run>.fromOpaque(user!).takeUnretainedValue()
			let list = (0..<count).map { DiscoveredConsole(hosts![$0]) }
			Task { @MainActor in
				guard let me = run.service, me.run === run else { return }
				me.onUpdate(list)
			}
		}, cLog, ctx)
		if handle == nil {
			Unmanaged.passUnretained(run).release()
		} else {
			self.run = run
		}
	}

	/// Main thread.
	func stop() {
		guard let handle else { return }
		// Joins the discovery thread, so no more callbacks use the run after this.
		cw_discovery_stop(handle)
		self.handle = nil
		if let run { Unmanaged.passUnretained(run).release() }
		run = nil
	}

	deinit { stop() }

	static func wake(address: String, keys: ConsoleKeys, ps5: Bool) -> Bool {
		var key = [CChar](repeating: 0, count: 16)
		keys.registKey.withUnsafeBytes { raw in
			for i in 0..<min(16, raw.count) { key[i] = CChar(bitPattern: raw[i]) }
		}
		return cw_wakeup(address, key, ps5, cLog, nil) == 0
	}
}

// MARK: - Registration

enum RegistrationError: LocalizedError {
	case invalidAccountID, invalidPIN, failedToStart, unreachable, rejected
	var errorDescription: String? {
		switch self {
		case .invalidAccountID: "That Account ID doesn’t look right. It’s 12 characters ending in “=”. Signing in fills it in for you."
		case .invalidPIN: "Enter the 8-digit code shown on your PS5."
		case .failedToStart: "Couldn’t reach the PS5. Check it’s switched on and on the same network as your Mac."
		case .unreachable: "The PS5 didn’t answer. Check it’s switched on and on the same network as your Mac, and that Couchwire is allowed in System Settings › Privacy & Security › Local Network."
		case .rejected: "The PS5 didn’t accept the code. Check you typed the code shown on the TV, or choose Link Device again for a new one. If it still fails, make sure you signed in with the PSN account you use on this PS5."
		}
	}
}

struct RegistrationResult: Sendable {
	let nickname: String
	let hostID: String
	let isPS5: Bool
	let keys: ConsoleKeys
}

/// Pairs this Mac with a console. One-shot; await `register`.
final class RegistrationService: @unchecked Sendable {
	/// Guards `handle` and `finished`: the result can arrive on chiaki's thread before
	/// `cw_regist_start` has returned the handle.
	private let lock = NSLock()
	private var handle: OpaquePointer?
	private var finished = false
	private var continuation: CheckedContinuation<RegistrationResult, Error>?

	func register(address: String, accountID: String, pin: String, ps5: Bool) async throws -> RegistrationResult {
		guard let account = Data(base64Encoded: accountID.trimmingCharacters(in: .whitespaces)), account.count == 8 else {
			throw RegistrationError.invalidAccountID
		}
		let digits = pin.filter(\.isNumber)
		guard digits.count == 8, let pinValue = UInt32(digits) else { throw RegistrationError.invalidPIN }

		return try await withCheckedThrowingContinuation { cont in
			continuation = cont
			let ctx = Unmanaged.passRetained(self).toOpaque()
			let started: OpaquePointer? = account.withUnsafeBytes { raw in
				cw_regist_start(address, raw.bindMemory(to: UInt8.self).baseAddress, pinValue, ps5, { result, user in
					let me = Unmanaged<RegistrationService>.fromOpaque(user!).takeRetainedValue()
					me.finish(result!.pointee)
				}, cLog, ctx)
			}
			if let started {
				lock.lock()
				if finished {
					// Already done: `finish` had no handle to free.
					lock.unlock()
					// Passed as a plain number: a C pointer isn't Sendable.
					let bits = UInt(bitPattern: started)
					DispatchQueue.global().async { cw_regist_free(OpaquePointer(bitPattern: bits)) }
				} else {
					handle = started
					lock.unlock()
				}
			} else {
				Unmanaged<RegistrationService>.fromOpaque(ctx).release()
				continuation = nil
				cont.resume(throwing: RegistrationError.failedToStart)
			}
		}
	}

	func cancel() {
		lock.lock()
		defer { lock.unlock() }
		cw_regist_cancel(handle) // only signals the thread; doesn't block
	}

	private func finish(_ r: CWRegistResult) {
		let cont = continuation
		continuation = nil
		// Free off the callback thread (free joins it).
		lock.lock()
		let h = handle
		handle = nil
		finished = true
		lock.unlock()
		if let h { DispatchQueue.global().async { cw_regist_free(h) } }

		cont?.resume(with: Self.outcome(r))
	}

	/// What chiaki's answer means: the console's keys, or why pairing failed.
	static func outcome(_ r: CWRegistResult) -> Result<RegistrationResult, RegistrationError> {
		var r = r
		guard r.success else { return .failure(r.reached ? .rejected : .unreachable) }
		let registKey = withUnsafeBytes(of: &r.regist_key) { Data($0) }
		let rpKey = withUnsafeBytes(of: &r.rp_key) { Data($0) }
		let mac = withUnsafeBytes(of: &r.server_mac) { Data($0) }
		return .success(RegistrationResult(
			nickname: cString(&r.server_nickname),
			hostID: mac.hexString,
			isPS5: r.is_ps5,
			keys: ConsoleKeys(registKey: registKey, rpKey: rpKey)))
	}
}
