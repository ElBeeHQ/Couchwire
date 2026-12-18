import AVFoundation
import os

/// Plays the decoded PCM stream through AVAudioEngine. A small ring buffer sits between
/// libchiaki's network thread (producer) and the real-time render callback (consumer),
/// keeping just enough in reserve to cover the network's unevenness.
final class AudioPlayer: @unchecked Sendable {
	private let engine = AVAudioEngine()
	private var sourceNode: AVAudioSourceNode?
	/// The ring libchiaki writes into, read for the stats panel on the main thread. Guarded: the main
	/// thread ends playback while libchiaki's audio thread may still be writing.
	private struct Shared {
		var ring: PCMRingBuffer?
		var sampleRate: Double = 48_000
		/// After `finish`: libchiaki's last sound is ignored and playback isn't restarted.
		var finished = false
	}
	private let shared = OSAllocatedUnfairLock(initialState: Shared())
	/// The source node's format, to connect it again after the output device changes.
	private var sourceFormat: AVAudioFormat?
	private var configObserver: NSObjectProtocol?
	private var restart: DispatchWorkItem?
	/// Runs on its own engine; see MicrophoneCapture.
	let microphone = MicrophoneCapture()
	private let log = Logger(subsystem: "Couchwire", category: "Audio")

	/// The smallest audio reserve. More over the internet, where packets arrive less evenly.
	var minimumLatency: TimeInterval = 0.02
	/// The largest it may grow to. Mobile networks need more.
	var maximumLatency: TimeInterval = 0.15
	/// At home: once the network has been calm for a while, bring the reserve back down quickly
	/// after a burst (a Wi-Fi scan, say), so the sound doesn't trail the picture for minutes.
	var fastRecovery = false

	/// The reserve now and how many gaps there have been, for the stats panel.
	var status: (bufferedMs: Double, targetMs: Double, gaps: Int)? {
		let snapshot = shared.withLock { $0 }
		return snapshot.ring?.status(sampleRate: snapshot.sampleRate)
	}

	var volume: Float {
		get { engine.mainMixerNode.outputVolume }
		set { engine.mainMixerNode.outputVolume = newValue }
	}

	/// libchiaki's audio thread, when the stream's format is known.
	func configure(channels: Int, sampleRate: Double) {
		let ring = PCMRingBuffer(sampleRate: sampleRate, channels: channels,
								 minimum: minimumLatency, maximum: maximumLatency, fastRecovery: fastRecovery)
		// Publish the buffer before the first PCM callback. Keep engine changes on
		// the same queue as device recovery and teardown.
		let accepted = shared.withLock { state in
			guard !state.finished else { return false }
			state.ring = ring
			state.sampleRate = sampleRate
			return true
		}
		guard accepted else { return }
		DispatchQueue.main.async { [weak self] in
			guard let self, self.shared.withLock({ $0.ring === ring }) else { return }
			self.startPlayback(ring: ring, channels: channels, sampleRate: sampleRate)
		}
	}

	private func startPlayback(ring: PCMRingBuffer, channels: Int, sampleRate: Double) {
		if let sourceNode {
			engine.stop()
			engine.detach(sourceNode)
			self.sourceNode = nil
		}
		guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
										 channels: AVAudioChannelCount(channels), interleaved: false) else { return }

		let node = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
			ring.read(into: UnsafeMutableAudioBufferListPointer(audioBufferList), frames: Int(frameCount))
			return noErr
		}
		sourceNode = node
		sourceFormat = format
		engine.attach(node)
		engine.connect(node, to: engine.mainMixerNode, format: format)
		// macOS stops the engine when the output device's format changes: headphones or AirPods
		// plugged in or out, or AirPods switching to their headset mode when the mic comes on.
		if configObserver == nil {
			configObserver = NotificationCenter.default.addObserver(
				forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
			) { [weak self] _ in self?.scheduleRestart() }
		}
		do {
			try engine.start()
			log.info("Audio started: \(channels) ch @ \(sampleRate) Hz")
		} catch {
			log.error("Audio engine failed to start: \(error.localizedDescription, privacy: .public)")
		}
	}

	/// Several changes often come in a row while a device switches over: wait for them to settle.
	private func scheduleRestart() {
		restart?.cancel()
		let work = DispatchWorkItem { [weak self] in self?.restartAfterDeviceChange() }
		restart = work
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
	}

	/// Main thread. Starts the engine again on the new device; the ring buffer has kept filling, and
	/// throws away what's gone stale.
	private func restartAfterDeviceChange() {
		guard !shared.withLock({ $0.finished }), let sourceNode, let sourceFormat, !engine.isRunning else { return }
		engine.connect(sourceNode, to: engine.mainMixerNode, format: sourceFormat)
		do {
			try engine.start()
			log.notice("Audio restarted after the output device changed")
		} catch {
			log.error("Audio couldn't restart after the output device changed: \(error.localizedDescription, privacy: .public)")
		}
	}

	/// libchiaki's audio thread.
	func enqueue(_ samples: UnsafeBufferPointer<Int16>) {
		shared.withLock { $0.ring }?.write(samples)
	}

	/// How long the mic keeps running after a mute before the input is released (and the
	/// orange indicator goes out). Quick mute/unmute within this window is seamless.
	static let micReleaseDelay: TimeInterval = 5 * 60
	/// Much shorter with a Bluetooth microphone (AirPods, say): while it's in use the headset stays
	/// in its call mode, which makes the game sound muffled and mono.
	static let bluetoothMicReleaseDelay: TimeInterval = 5
	private var micRelease: DispatchWorkItem?

	/// Unmutes (starting the mic if needed) or mutes. Muting drops your voice at once and
	/// releases the input after `micReleaseDelay`. Main thread only. Returns whether it's live.
	@discardableResult
	func setMicrophone(_ on: Bool) -> Bool {
		micRelease?.cancel()
		micRelease = nil
		if on {
			microphone.muted = false
			return microphone.start()
		}
		microphone.muted = true
		let release = DispatchWorkItem { [microphone] in microphone.stop() }
		micRelease = release
		let delay = MicrophoneCapture.inputIsBluetooth ? Self.bluetoothMicReleaseDelay : Self.micReleaseDelay
		DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: release)
		return false
	}

	/// The stream is ending. Main thread, before the session is freed: the microphone stops at once,
	/// as its frames go to the session, and no more sound is taken from libchiaki (what's already
	/// buffered plays out, then silence). The engine is stopped by `stopPlayback` once the session's
	/// threads have finished.
	func finish() {
		microphone.send = nil
		micRelease?.cancel()
		micRelease = nil
		microphone.stop()
		shared.withLock {
			$0.ring = nil
			$0.finished = true
		}
	}

	/// Stops the engine on the main thread after the session is freed.
	func stopPlayback() {
		if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
		configObserver = nil
		restart?.cancel()
		restart = nil
		engine.stop()
		if let sourceNode {
			engine.detach(sourceNode)
		}
		sourceNode = nil
	}
}

/// Single-producer/single-consumer interleaved Int16 ring buffer that de-interleaves to
/// Float32 on read, with an adaptive reserve (jitter buffer). Lock-free: the writer and the
/// real-time reader share only two running sample counts, so the audio callback never waits.
///
/// The reserve starts at `minimum` and grows by 20 ms each time it runs dry (a gap you'd hear),
/// up to `maximum`. After 10 s without a gap it shrinks by 5 ms, back towards `minimum`. A backlog
/// is worked off by playing 2% faster, blending neighbouring frames, which you can't hear, rather than by skipping ahead.
///
/// With `fastRecovery` (home), once there's been no gap for 30 s it shrinks by 10 ms every 3 s
/// instead, and works off anything over the reserve, so it's back to normal in about half a
/// minute. While gaps keep coming it stays up, as before.
final class PCMRingBuffer: @unchecked Sendable {
	private let storage: UnsafeMutablePointer<Int16>
	private let capacity: Int
	/// Shared counts (atomics): samples ever written, samples ever read, and for the stats panel
	/// the reserve (frames) and gaps so far. Only the writer stores `written`; only the reader
	/// stores the rest.
	private let shared: UnsafeMutablePointer<Int64>
	private static let written = 0, readCount = 1, targetShown = 2, gapsShown = 3
	private let channels: Int

	// Reader-only state from here on.
	private var primed = false
	private var readTotal = 0
	private let minTarget: Int
	private let maxTarget: Int
	private let step: Int
	private let shrinkStep: Int
	private let calmFrames: Int
	private let fastRecovery: Bool
	private let settledFrames: Int
	private let fastShrinkStep: Int
	private let fastCalmFrames: Int
	private var lastGap = 0
	/// Frames to have buffered before playing.
	private var target: Int
	private var framesPlayed = 0
	private var lastChange = 0
	/// While catching up: how far between two frames the next one is read, so it can be blended
	/// from both. Moves on by `catchUpStep` a frame.
	private var catchUpFraction = 0.0
	/// Catching up plays 2% faster.
	private static let catchUpStep = 0.02
	private var underrunsTotal = 0
	/// Ramps the first few frames after a gap up from silence, so restarts don't click.
	private var fadeIn = 0

	init(sampleRate: Double, channels: Int, minimum: TimeInterval, maximum: TimeInterval, fastRecovery: Bool = false) {
		self.channels = channels
		// Room for 1 s, far beyond the largest reserve.
		capacity = Int(sampleRate) * channels
		storage = .allocate(capacity: capacity)
		storage.initialize(repeating: 0, count: capacity)
		shared = .allocate(capacity: 4)
		shared.initialize(repeating: 0, count: 4)
		minTarget = Int(sampleRate * minimum)
		maxTarget = Int(sampleRate * maximum)
		step = Int(sampleRate * 0.02)
		shrinkStep = Int(sampleRate * 0.005)
		calmFrames = Int(sampleRate * 10)
		self.fastRecovery = fastRecovery
		settledFrames = Int(sampleRate * 30)
		fastShrinkStep = Int(sampleRate * 0.01)
		fastCalmFrames = Int(sampleRate * 3)
		target = minTarget
		cw_atomic_store(shared + Self.targetShown, Int64(target))
	}

	deinit {
		storage.deallocate()
		shared.deallocate()
	}

	/// The reserve now, in ms, and how many gaps there have been. Any thread.
	func status(sampleRate: Double) -> (bufferedMs: Double, targetMs: Double, gaps: Int) {
		let read = cw_atomic_load(shared + Self.readCount)
		let count = Int(cw_atomic_load(shared + Self.written) - read)
		let target = Int(cw_atomic_load(shared + Self.targetShown))
		return (Double(count / channels) / sampleRate * 1000, Double(target) / sampleRate * 1000,
				Int(cw_atomic_load(shared + Self.gapsShown)))
	}

	/// The producer (libchiaki's audio thread). If the ring is full, the newest whole frames are
	/// dropped; the reader skips ahead once it's far behind, so that only happens after a long stall.
	func write(_ samples: UnsafeBufferPointer<Int16>) {
		let written = Int(shared[Self.written]) // only this thread stores it
		let count = written - Int(cw_atomic_load(shared + Self.readCount))
		var n = min(samples.count, capacity - count)
		n -= n % channels
		guard n > 0 else { return }
		for i in 0..<n {
			storage[(written + i) % capacity] = samples[i]
		}
		cw_atomic_store(shared + Self.written, Int64(written + n))
	}

	/// The consumer: the real-time render callback. Never blocks.
	func read(into abl: UnsafeMutableAudioBufferListPointer, frames: Int) {
		let cap = capacity
		var readIndex = readTotal
		var count = Int(cw_atomic_load(shared + Self.written)) - readIndex
		// Full: playback stalled and the writer has been dropping the newest sound, so what's here is
		// stale. Throw it all away and rebuild the reserve from live sound.
		if count >= capacity - channels {
			readIndex += count
			count = 0
		}
		// Hopelessly behind (a long stall, then everything at once): skip to the reserve rather
		// than play seconds late.
		if count / channels > target + maxTarget * 2 {
			let drop = (count / channels - target) * channels
			readIndex += drop
			count -= drop
		}
		let gapsBefore = underrunsTotal
		let targetBefore = target
		for frame in 0..<frames {
			// Fast recovery only once there's been no gap for a while.
			let settled = fastRecovery && framesPlayed - lastGap > settledFrames
			if !primed && count / channels >= target {
				primed = true
				fadeIn = 64
			}
			let available = primed && count >= channels
			if available {
				let gain: Float = fadeIn > 0 ? Float(64 - fadeIn) / 64 : 1
				if fadeIn > 0 { fadeIn -= 1 }
				// Well over the reserve: play 2% faster to catch up gently, blending neighbouring frames
				// so the sound stays smooth (dropping whole frames clicked on steady tones). Once back
				// under, carry on to the next whole frame before playing normally again.
				let over = count / channels > (settled ? target + step : target * 2 + step)
				if !over, catchUpFraction < Self.catchUpStep { catchUpFraction = 0 }
				if (over || catchUpFraction > 0), count >= 2 * channels {
					let t = Float(catchUpFraction)
					for ch in 0..<min(channels, abl.count) {
						let a = Float(storage[(readIndex + ch) % cap])
						let b = Float(storage[(readIndex + channels + ch) % cap])
						abl[ch].mData!.assumingMemoryBound(to: Float.self)[frame] = (a + (b - a) * t) / 32768.0 * gain
					}
					readIndex += channels
					count -= channels
					catchUpFraction += Self.catchUpStep
					if catchUpFraction >= 1 {
						catchUpFraction -= 1
						readIndex += channels
						count -= channels
					}
				} else {
					catchUpFraction = 0
					for ch in 0..<min(channels, abl.count) {
						abl[ch].mData!.assumingMemoryBound(to: Float.self)[frame] =
							Float(storage[(readIndex + ch) % cap]) / 32768.0 * gain
					}
					readIndex += channels
					count -= channels
				}
			} else {
				for ch in 0..<min(channels, abl.count) {
					abl[ch].mData!.assumingMemoryBound(to: Float.self)[frame] = 0
				}
				if primed {
					// Ran dry: a gap. Keep more in reserve from now on.
					primed = false
					underrunsTotal += 1
					target = min(target + step, maxTarget)
					lastChange = framesPlayed
					lastGap = framesPlayed
				}
			}
			framesPlayed += 1
			if framesPlayed - lastChange > (settled ? fastCalmFrames : calmFrames), target > minTarget {
				target = max(target - (settled ? fastShrinkStep : shrinkStep), minTarget)
				lastChange = framesPlayed
			}
		}
		readTotal = readIndex
		cw_atomic_store(shared + Self.readCount, Int64(readIndex))
		if target != targetBefore { cw_atomic_store(shared + Self.targetShown, Int64(target)) }
		if underrunsTotal != gapsBefore { cw_atomic_store(shared + Self.gapsShown, Int64(underrunsTotal)) }
	}
}
