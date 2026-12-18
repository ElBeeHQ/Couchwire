import AVFoundation
import QuartzCore
import os

/// Turns the Mac's microphone into the 48 kHz stereo 16-bit frames libchiaki's Opus encoder
/// wants, through Apple's voice processing (echo cancellation, noise suppression).
///
/// It runs on its own engine, started on unmute and released on mute, so muting really stops
/// the input (and the orange mic indicator). Game audio plays on a separate engine that is
/// never touched: switching voice processing off on the playback engine left it unable to
/// restart and silenced the game.
final class MicrophoneCapture: @unchecked Sendable {
	static let sampleRate = Double(CW_MIC_SAMPLE_RATE)
	static let frameSamples = Int(CW_MIC_FRAME_SAMPLES)

	private let log = Logger(subsystem: "Couchwire", category: "Microphone")
	private var engine: AVAudioEngine?
	private var converter: AVAudioConverter?
	private let monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
										   channels: 1, interleaved: false)!
	/// Mono samples waiting to fill the next 480-sample frame. Only touched on the tap thread.
	private var pending: [Float] = []
	private var frame = [Int16](repeating: 0, count: frameSamples * 2)
	private var configObserver: NSObjectProtocol?
	private var rebuild: DispatchWorkItem?
	/// Recent rebuilds, so a device that keeps changing can't keep the mic restarting.
	private var rebuilds: [CFTimeInterval] = []

	/// While true, frames are captured but dropped. Muting sets this straight away and only
	/// releases the input later, because starting or stopping voice processing makes macOS
	/// reconfigure the output device, which hiccups the game audio.
	var muted: Bool {
		get { os_unfair_lock_lock(&sendLock); defer { os_unfair_lock_unlock(&sendLock) }; return _muted }
		set { os_unfair_lock_lock(&sendLock); _muted = newValue; os_unfair_lock_unlock(&sendLock) }
	}
	private var _muted = false

	private var sendLock = os_unfair_lock()
	private var _send: ((UnsafeMutablePointer<Int16>) -> Void)?
	/// Receives each frame (960 interleaved samples). Cleared before the session is freed.
	var send: ((UnsafeMutablePointer<Int16>) -> Void)? {
		get { os_unfair_lock_lock(&sendLock); defer { os_unfair_lock_unlock(&sendLock) }; return _send }
		set { os_unfair_lock_lock(&sendLock); _send = newValue; os_unfair_lock_unlock(&sendLock) }
	}

	static func requestAccess() async -> Bool {
		switch AVCaptureDevice.authorizationStatus(for: .audio) {
		case .authorized: return true
		case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
		default: return false
		}
	}

	var isRunning: Bool { engine != nil }

	/// Whether the Mac's sound input is a Bluetooth device, such as AirPods.
	static var inputIsBluetooth: Bool {
		var device = AudioDeviceID(0)
		var size = UInt32(MemoryLayout<AudioDeviceID>.size)
		var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
												 mScope: kAudioObjectPropertyScopeGlobal,
												 mElement: kAudioObjectPropertyElementMain)
		guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
			  device != 0 else { return false }
		var transport: UInt32 = 0
		size = UInt32(MemoryLayout<UInt32>.size)
		address.mSelector = kAudioDevicePropertyTransportType
		guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr else { return false }
		return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
	}

	/// Starts capturing. Returns false if the input can't be used.
	func start() -> Bool {
		if engine != nil { return true }
		let engine = AVAudioEngine()
		let input = engine.inputNode
		do {
			try input.setVoiceProcessingEnabled(true)
		} catch {
			log.error("Voice processing unavailable: \(error.localizedDescription, privacy: .public)")
			return false
		}
		// Don't turn other apps down while chatting.
		input.voiceProcessingOtherAudioDuckingConfiguration =
			AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
		let format = input.outputFormat(forBus: 0)
		guard format.sampleRate > 0, format.channelCount > 0,
			  let converter = AVAudioConverter(from: format, to: monoFormat) else {
			log.error("No usable microphone input (\(format, privacy: .public))")
			try? input.setVoiceProcessingEnabled(false)
			return false
		}
		// Only the first channel is the processed voice; the rest are references.
		converter.channelMap = [0]
		self.converter = converter
		pending.removeAll(keepingCapacity: true)
		input.installTap(onBus: 0, bufferSize: 480, format: format) { [weak self] buffer, _ in
			self?.process(buffer)
		}
		do {
			try engine.start()
		} catch {
			log.error("Microphone engine failed to start: \(error.localizedDescription, privacy: .public)")
			input.removeTap(onBus: 0)
			self.converter = nil
			return false
		}
		self.engine = engine
		// A new input or output device (AirPods connecting, say) stops the engine. Its input format
		// may have changed too, so it's rebuilt from scratch rather than restarted.
		configObserver = NotificationCenter.default.addObserver(
			forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
		) { [weak self] _ in self?.scheduleRebuild() }
		log.info("Microphone on: \(format.channelCount) ch @ \(format.sampleRate) Hz, voice processing")
		return true
	}

	/// Stops capturing and releases the input. Main thread.
	func stop() {
		if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
		configObserver = nil
		rebuild?.cancel()
		rebuild = nil
		guard let engine else { return }
		engine.stop()
		engine.inputNode.removeTap(onBus: 0)
		self.engine = nil
		converter = nil
		log.info("Microphone off")
	}

	/// Main queue, after automatic recovery has stopped capture.
	var onRecoveryFailure: (@MainActor () -> Void)?

	@MainActor private func reportRecoveryFailure() {
		guard !muted else { return }
		muted = true
		onRecoveryFailure?()
	}

	/// Several changes often come in a row while a device switches over: wait for them to settle.
	private func scheduleRebuild() {
		rebuild?.cancel()
		let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.rebuildAfterDeviceChange() } }
		rebuild = work
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
	}

	/// Main thread. A new engine, set up as in `start` (voice processing first, then the input's
	/// format), keeping whether it's muted.
	@MainActor private func rebuildAfterDeviceChange() {
		guard let engine, !engine.isRunning else { return }
		let now = CACurrentMediaTime()
		rebuilds.removeAll { now - $0 > 10 }
		guard rebuilds.count < 3 else {
			log.error("Microphone input keeps changing; leaving it off")
			stop()
			reportRecoveryFailure()
			return
		}
		rebuilds.append(now)
		stop()
		if start() {
			log.notice("Microphone restarted after the audio device changed")
		} else {
			log.error("Microphone couldn't restart after the audio device changed")
			reportRecoveryFailure()
		}
	}

	private func process(_ buffer: AVAudioPCMBuffer) {
		guard let converter else { return }
		if muted { pending.removeAll(keepingCapacity: true); return }
		let ratio = monoFormat.sampleRate / buffer.format.sampleRate
		let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
		guard let out = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: capacity) else { return }
		var fed = false
		var error: NSError?
		converter.convert(to: out, error: &error) { _, status in
			if fed { status.pointee = .noDataNow; return nil }
			fed = true
			status.pointee = .haveData
			return buffer
		}
		guard error == nil, let samples = out.floatChannelData?[0] else { return }
		pending.append(contentsOf: UnsafeBufferPointer(start: samples, count: Int(out.frameLength)))

		let n = Self.frameSamples
		while pending.count >= n {
			for i in 0..<n {
				let v = Int16(max(-1, min(1, pending[i])) * 32767)
				frame[2 * i] = v
				frame[2 * i + 1] = v
			}
			pending.removeFirst(n)
			if let send { frame.withUnsafeMutableBufferPointer { send($0.baseAddress!) } }
		}
	}
}
