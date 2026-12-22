import Foundation
import Network
import QuartzCore

/// Automatic quality: picks the stream settings each session starts with from the kind of
/// connection and how earlier sessions on it went, never above the settings the user chose.
///
/// The PS5 fixes resolution, frame rate and bitrate when a session starts, so quality can only
/// change between sessions. Each session's result moves that connection one step down the ladder
/// (it struggled) or one step up (it ran smoothly for a while). A session that was clearly excellent
/// (a short, steady round trip and nothing lost) goes straight back to 30 Mbps at 1080p.
enum ConnectionQuality {
	/// The kind of link a session runs over. Each remembers its own step.
	enum Link: String {
		case homeWired, homeWireless, internet, internetMobile

		var name: String {
			switch self {
			case .homeWired: "Home network, wired"
			case .homeWireless: "Home network, Wi-Fi"
			case .internet: "Internet"
			case .internetMobile: "Internet, mobile hotspot"
			}
		}

		/// Where a connection starts before Couchwire has learned anything about it.
		fileprivate var defaultStep: Int {
			switch self {
			case .homeWired: 1
			case .homeWireless: 2
			case .internet: 4
			case .internetMobile: 5
			}
		}

		/// The best step this link can reach. 50 Mbps is for home networks only: over the internet the
		/// home connection's upload speed is the limit.
		fileprivate var topStep: Int {
			switch self {
			case .homeWired, .homeWireless: 0
			case .internet, .internetMobile: 1
			}
		}

		fileprivate var isHome: Bool { self == .homeWired || self == .homeWireless }
	}

	struct Step: Equatable {
		let resolution: StreamSettings.Resolution
		let fps: Int
		/// Kbps.
		let bitrate: Int
	}

	/// Best first. Bitrate drops before resolution, and frame rate goes last.
	static let ladder: [Step] = [
		Step(resolution: .p1080, fps: 60, bitrate: 50_000),
		Step(resolution: .p1080, fps: 60, bitrate: 30_000),
		Step(resolution: .p1080, fps: 60, bitrate: 20_000),
		Step(resolution: .p1080, fps: 60, bitrate: 15_000),
		Step(resolution: .p720, fps: 60, bitrate: 10_000),
		Step(resolution: .p720, fps: 60, bitrate: 6_000),
		Step(resolution: .p720, fps: 30, bitrate: 3_000),
	]

	static var isOn: Bool {
		UserDefaults.standard.object(forKey: "autoQuality") as? Bool ?? true
	}

	/// The link this Mac is on right now. Home sessions are wired or Wi-Fi; internet sessions on a
	/// metered or Low Data Mode connection (a phone hotspot, tethering) count as mobile.
	static func currentLink(internet: Bool) -> Link {
		let path = PathWatcher.shared.path
		if internet {
			// macOS marks hotspots as expensive or, more often, Low Data Mode ("constrained"). iPhone
			// hotspots also always hand out 172.20.10.x.
			let mobile = path.map { $0.isExpensive || $0.isConstrained || $0.usesInterfaceType(.cellular) } ?? false
				|| LocalNetwork.contains("172.20.10.1")
			return mobile ? .internetMobile : .internet
		}
		let wired = path?.usesInterfaceType(.wiredEthernet) ?? false
		return wired ? .homeWired : .homeWireless
	}

	/// The step to start this link at.
	static func step(for link: Link) -> Int {
		let defaults = UserDefaults.standard
		var stored = defaults.object(forKey: key(link)) as? Int
		// Before 50 Mbps joined the top of the ladder, steps were saved one lower.
		if stored == nil, let old = defaults.object(forKey: legacyKey(link)) as? Int {
			stored = old + 1
		}
		return min(max(stored ?? link.defaultStep, link.topStep), ladder.count - 1)
	}

	/// The settings to stream with: the link's step, capped by the user's own settings (their
	/// codec always applies).
	static func settings(for link: Link, ceiling: StreamSettings) -> StreamSettings {
		apply(ladder[step(for: link)], ceiling: ceiling)
	}

	static func apply(_ step: Step, ceiling: StreamSettings) -> StreamSettings {
		var s = ceiling
		if step.resolution == .p720 { s.resolution = .p720 }
		s.fps = min(step.fps, ceiling.fps)
		s.bitrate = min(step.bitrate, ceiling.bitrate)
		return s
	}

	static func setStep(_ step: Int, for link: Link) {
		guard !UserDefaults.standard.bool(forKey: "CouchwireDemo") else { return }
		UserDefaults.standard.set(min(max(step, link.topStep), ladder.count - 1), forKey: key(link))
	}

	/// The step for 1080p at 60 fps and 30 Mbps, where an excellent session jumps to.
	private static let fullHD = 1

	enum Outcome {
		case struggled, smooth
		/// Smooth, and the network was clearly good: a short, steady round trip with nothing lost.
		case excellent
	}

	/// Learn from a finished session.
	static func record(_ outcome: Outcome, link: Link) {
		let s = step(for: link)
		// Only a home network's round trip is measured live, so only home sessions can be excellent.
		let outcome = outcome == .excellent && !link.isHome ? .smooth : outcome
		let next = switch outcome {
		case .struggled: s + 1
		case .smooth: s - 1
		// Straight back to 1080p at 30 Mbps. 50 Mbps still takes one more good session at 30.
		case .excellent: s > fullHD ? fullHD : s - 1
		}
		let clamped = min(max(next, link.topStep), ladder.count - 1)
		if clamped != s { setStep(clamped, for: link) }
	}

	/// Forget what's been learned, so every link starts from its default again.
	static func reset() {
		for link in [Link.homeWired, .homeWireless, .internet, .internetMobile] {
			UserDefaults.standard.removeObject(forKey: key(link))
			UserDefaults.standard.removeObject(forKey: legacyKey(link))
		}
	}

	private static func key(_ link: Link) -> String { "qualityStep.\(link.rawValue)" }
	private static func legacyKey(_ link: Link) -> String { "quality.\(link.rawValue)" }
}

/// Keeps the Mac's current network path, for telling wired from Wi-Fi and spotting hotspots.
final class PathWatcher: @unchecked Sendable {
	static let shared = PathWatcher()
	private let monitor = NWPathMonitor()
	private let lock = NSLock()
	private var _path: NWPath?
	private var signature = ""
	private var changedAt: CFTimeInterval = 0

	var path: NWPath? {
		lock.lock(); defer { lock.unlock() }
		return _path
	}

	/// Seconds since the Mac last moved to a different network (or lost or regained one).
	var secondsSinceChange: Double {
		lock.lock(); defer { lock.unlock() }
		return changedAt > 0 ? CACurrentMediaTime() - changedAt : .infinity
	}

	private init() {
		monitor.pathUpdateHandler = { [weak self] p in
			guard let self else { return }
			// Moving between Wi-Fi networks keeps the same interface (en0), so compare the
			// gateways too: they change with the network.
			let sig = "\(p.status) \(p.availableInterfaces.map(\.name)) \(p.gateways.map(\.debugDescription))"
			lock.lock()
			let changed = _path != nil && sig != signature
			if changed { changedAt = CACurrentMediaTime() }
			_path = p
			signature = sig
			lock.unlock()
			if changed { NotificationCenter.default.post(name: Self.didChange, object: self) }
		}
		monitor.start(queue: DispatchQueue(label: "Couchwire.path"))
	}

	/// Posted (on the watcher's queue) when the Mac moves to a different network, or loses or regains one.
	static let didChange = Notification.Name("CouchwirePathDidChange")

	/// Start watching early, so the first session already knows the path.
	static func start() { _ = shared }

	/// Connected through Wi-Fi or Ethernet, where a PS5 at home could be.
	var onLocalNetwork: Bool {
		guard let p = path, p.status == .satisfied else { return false }
		return p.availableInterfaces.contains { $0.type == .wifi || $0.type == .wiredEthernet }
	}

	/// Whether traffic is going through a VPN: the path's main interface is a tunnel (utun,
	/// ipsec, ppp) rather than Wi-Fi or Ethernet.
	var usesVPN: Bool {
		guard let p = path, let first = p.availableInterfaces.first else { return false }
		return first.type == .other && ["utun", "ipsec", "ppp", "tun", "tap", "wg"].contains { first.name.hasPrefix($0) }
	}
}

/// Counts packets sent on awdl0, the peer-to-peer Wi-Fi link AirDrop uses. Apps that look for nearby
/// devices (AirDrop, or file-sharing apps through Bonjour) turn it on, and while it's on the Wi-Fi radio
/// keeps leaving the home network's channel for others, so stream packets get lost. The count only
/// moves while something is using it.
struct AWDLCounter {
	private var last: UInt32?

	/// Whether packets went out on awdl0 since the last call.
	mutating func used() -> Bool {
		guard let now = Self.sent() else { return false }
		defer { last = now }
		guard let last else { return false }
		return now != last
	}

	static func sent() -> UInt32? {
		var list: UnsafeMutablePointer<ifaddrs>?
		guard getifaddrs(&list) == 0, let first = list else { return nil }
		defer { freeifaddrs(list) }
		for ifa in sequence(first: first, next: { $0.pointee.ifa_next }) {
			let a = ifa.pointee
			guard String(cString: a.ifa_name) == "awdl0", a.ifa_addr?.pointee.sa_family == UInt8(AF_LINK),
				  let data = a.ifa_data else { continue }
			return data.assumingMemoryBound(to: if_data.self).pointee.ifi_opackets
		}
		return nil
	}
}

/// Spots another app's peer-to-peer Wi-Fi (see `AWDLCounter`) causing the stream's loss: bursts of loss
/// that start while it's in use. Bounce, for one, looks for nearby phones every 5 minutes, and each
/// look hops channels for about 18 s.
struct PeerWiFiDetector {
	/// How long the radio keeps hopping after the link was last used.
	static let activeFor: Double = 25
	/// Loss after this long clean starts a new burst.
	static let quietBefore: Double = 10
	/// Bursts that must line up before it's blamed.
	static let needed = 2

	private var lastUse = -Double.infinity
	private var useStart = -Double.infinity
	private var countedStart = -Double.infinity
	private var lastLoss = -Double.infinity
	private(set) var linked = 0
	var suspected: Bool { linked >= Self.needed }

	/// Feed each half-second sample. Returns true when a burst has just been linked to the link's use.
	mutating func add(time t: Double, linkUsed: Bool, loss: Bool) -> Bool {
		if linkUsed {
			if t - lastUse > Self.activeFor { useStart = t }
			lastUse = t
		}
		guard loss else { return false }
		let burstStarts = t - lastLoss > Self.quietBefore
		lastLoss = t
		guard burstStarts, t - lastUse <= Self.activeFor, useStart != countedStart else { return false }
		countedStart = useStart
		linked += 1
		return true
	}
}

/// Spots AirDrop itself causing the stream's stutters. While AirDrop is on, the radio hops channels the whole
/// time, so there are no separate uses for `PeerWiFiDetector` to match; and the stutters are too short and
/// scattered for `StruggleDetector`. What gives it away is frames being lost again while the round trip to the
/// PS5 is unsteady. On 22 Dec 2026 its jitter was 6–16 ms with AirDrop on, and frames were lost now and then;
/// with it off, 1–5 ms and none lost.
struct AirDropDetector {
	/// Loss in the first seconds is the stream settling.
	static let grace: Double = 6
	/// Loss after this long clean starts a new burst.
	static let quietBefore: Double = 10
	/// Bursts this close together count towards the tip.
	static let within: Double = 600
	static let needed = 2
	/// A round trip varying this much (ms) points to the radio leaving the channel, not to a one-off loss.
	static let unsteadyMs: Double = 5

	private var bursts: [Double] = []
	private var lastLoss = -Double.infinity
	private(set) var suspected = false

	/// Feed each half-second sample. `framesLost`: whether frames were really lost, not just packets that
	/// error correction made up for. Returns true when AirDrop has just become the likely cause.
	mutating func add(time t: Double, airDropOn: Bool, framesLost: Bool, jitterMs: Double) -> Bool {
		// Turned off: whatever happened before no longer counts.
		guard airDropOn else {
			bursts = []
			suspected = false
			if framesLost { lastLoss = t }
			return false
		}
		guard framesLost else { return false }
		let burstStarts = t - lastLoss > Self.quietBefore
		lastLoss = t
		guard t >= Self.grace, burstStarts, jitterMs >= Self.unsteadyMs else { return false }
		bursts.removeAll { t - $0 > Self.within }
		bursts.append(t)
		guard !suspected, bursts.count >= Self.needed else { return false }
		suspected = true
		return true
	}
}

/// Watches a running stream and decides whether it's struggling. Fed the twice-a-second stats.
struct StruggleDetector {
	/// Seconds of stats kept.
	private static let window = 20 // half-second samples: 10 s
	/// Ignore the first few seconds: the stream settles and the first keyframe is big. Longer just after
	/// the Mac changed network, as Wi-Fi takes a while to settle and frames are lost meanwhile.
	private let grace: Int

	/// `afterNetworkChange`: the stream started soon after the Mac joined this network.
	init(afterNetworkChange: Bool = false) {
		grace = afterNetworkChange ? 60 : 12 // half-second samples: 30 s or 6 s
	}

	private var samples: [Bool] = []
	private var count = 0
	private var badTotal = 0
	private var lastFramesLost = 0
	/// Half-seconds with a live round trip under 10 ms and jitter under 3 ms, and whether any frame was lost.
	private var steadyCount = 0
	private var anyLost = false

	/// True once the last 10 s were mostly bad, and stays true: the session counts as struggling.
	private(set) var struggling = false
	/// Whether it's struggling now: set when the last 10 s were mostly bad, cleared once they're
	/// mostly fine again. For the banner.
	private(set) var strugglingNow = false
	/// What went wrong most often, once struggling.
	private(set) var reason: Reason = .late
	private var lossCount = 0, lateCount = 0

	enum Reason { case loss, late }

	/// Whether one half-second of stats looks bad: real packet loss, frames lost on the way, or
	/// many frames arriving well behind the beat.
	mutating func add(_ s: StreamStats.Snapshot) {
		count += 1
		let lost = s.framesLost - lastFramesLost
		lastFramesLost = s.framesLost
		guard count > grace else { return }
		if lost > 0 { anyLost = true }
		if let ping = s.pingMs, ping < 10, s.pingJitterMs < 3 { steadyCount += 1 }
		let lossy = s.packetLoss > 0.02 || lost > 1
		let late = s.lateFrameRatio > 0.1
		let bad = lossy || late
		if bad { badTotal += 1 }
		if lossy { lossCount += 1 }
		if late { lateCount += 1 }
		samples.append(bad)
		if samples.count > Self.window { samples.removeFirst() }
		guard samples.count == Self.window else { return }
		let badRecent = samples.filter { $0 }.count
		if badRecent >= Self.window * 6 / 10 {
			struggling = true
			strugglingNow = true
			reason = lossCount >= lateCount ? .loss : .late
		} else if badRecent <= Self.window / 5 {
			strugglingNow = false
		}
	}

	/// How the session went, once it has run long enough to tell.
	var outcome: ConnectionQuality.Outcome? {
		if struggling { return .struggled }
		let measured = count - grace
		// Smooth: at least 90 s with under 3% bad samples.
		guard measured >= 180, Double(badTotal) / Double(measured) < 0.03 else { return nil }
		// Excellent: nothing bad or lost, and the round trip short and steady 95% of the time.
		if badTotal == 0, !anyLost, Double(steadyCount) / Double(measured) >= 0.95 { return .excellent }
		return .smooth
	}
}

/// Blip shield: hide passing loss from the PS5. It cuts its bitrate hard on any reported loss (43 to
/// 1.5 Mbps in 15 s when told about 10%) and climbs back at only about 1.3 Mbps a minute, so one Wi-Fi
/// scan (a few seconds of loss) could leave the picture soft for half an hour. Loss that lasts over
/// 10 s (or over 30 s when it's light) is still passed on, so the PS5 can ease off for real congestion.
/// At home only.
enum BlipShield {
	/// On unless switched off with `defaults write com.elbeehq.couchwire blipShield -bool false`.
	static var isOn: Bool { UserDefaults.standard.object(forKey: "blipShield") as? Bool ?? true }
	/// The most loss passed on once it has lasted: libchiaki's usual.
	static let cap = 0.05
}
