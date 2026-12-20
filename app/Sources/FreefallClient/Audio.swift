import AudioToolbox
import AVFoundation
import Combine
import CoreAudio
import CoreMedia
import Foundation

/// Converts any PCM buffer to 24 kHz mono 16-bit little-endian samples.
public final class PCMConverter {
    public static let outputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: true)!
    let converter: AVAudioConverter

    public init?(from input: AVAudioFormat) {
        guard let c = AVAudioConverter(from: input, to: Self.outputFormat) else { return nil }
        // A discrete microphone layout has no speaker positions for a mono
        // downmix. Core Audio may return full buffers of zeros in that case.
        // Take the first input channel, leaving standard layouts unchanged.
        if input.channelCount > 1,
           input.channelLayout?.layoutTag == (kAudioChannelLayoutTag_DiscreteInOrder | input.channelCount) {
            c.channelMap = [0]
        }
        converter = c
    }

    public func convert(_ buffer: AVAudioPCMBuffer) -> [Int16] {
        let ratio = Self.outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 32)
        guard let out = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: capacity) else { return [] }
        var fed = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard err == nil, let p = out.int16ChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: p[0], count: Int(out.frameLength)))
    }
}

/// Collects samples and emits fixed-size chunks (default 40 ms at 24 kHz).
public struct PCMChunker {
    public let samplesPerChunk: Int
    var pending: [Int16] = []

    public init(chunkMs: Int = 40, sampleRate: Int = 24_000) {
        precondition((20...40).contains(chunkMs), "chunks are 20-40 ms")
        samplesPerChunk = sampleRate * chunkMs / 1000
    }

    /// Little-endian PCM16 chunks ready to send.
    public mutating func push(_ samples: [Int16]) -> [Data] {
        pending += samples
        var out: [Data] = []
        while pending.count >= samplesPerChunk {
            let chunk = pending.prefix(samplesPerChunk)
            pending.removeFirst(samplesPerChunk)
            out.append(Self.littleEndian(Array(chunk)))
        }
        return out
    }

    public mutating func flush() -> Data? {
        guard !pending.isEmpty else { return nil }
        defer { pending.removeAll() }
        return Self.littleEndian(pending)
    }

    public static func littleEndian(_ s: [Int16]) -> Data {
        var d = Data(capacity: s.count * 2)
        for v in s {
            let u = UInt16(bitPattern: v)
            d.append(UInt8(u & 0xFF))
            d.append(UInt8(u >> 8))
        }
        return d
    }
}

/// RMS level in 0...1 (dBFS -50...0 mapped linearly), drives the listening rings.
public enum AudioLevel {
    public static func rms(_ s: [Int16]) -> Double {
        guard !s.isEmpty else { return 0 }
        var sum = 0.0
        for v in s { let f = Double(v) / 32768; sum += f * f }
        return (sum / Double(s.count)).squareRoot()
    }

    public static func level(_ s: [Int16]) -> Double {
        let r = rms(s)
        guard r > 0 else { return 0 }
        let db = 20 * log10(r)
        return min(1, max(0, (db + 50) / 50))
    }

    /// RMS level in 0...1 directly from little-endian PCM16 chunk data.
    public static func level(pcm16Data data: Data) -> Double {
        let count = data.count / 2
        guard count > 0 else { return 0 }
        var sum = 0.0
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for i in 0..<count {
                let lo = UInt16(bytes[i * 2])
                let hi = UInt16(bytes[i * 2 + 1]) << 8
                let sample = Int16(bitPattern: lo | hi)
                let f = Double(sample) / 32768.0
                sum += f * f
            }
        }
        let r = (sum / Double(count)).squareRoot()
        guard r > 0 else { return 0 }
        let db = 20 * log10(r)
        return min(1, max(0, (db + 50) / 50))
    }
}

/// Conservative local barge-in detector for Live playback. It intentionally
/// uses the already-normalized mic and speaker levels, requires two adjacent
/// microphone callbacks, and demands a margin above the speaker level. This is not
/// acoustic echo cancellation: when the user is too close to the speaker's
/// level, it stays silent and lets the server's VAD decide.
public struct LocalBargeInDetector: Sendable {
    public var threshold: Double = 0.58
    public var speakerMargin: Double = 0.22
    public var requiredChunks: Int = 2
    public var cooldown: TimeInterval = 0.45
    private var consecutive = 0
    private var lastOnset: TimeInterval = -.infinity
    private var lastSample: TimeInterval = -.infinity

    public init() {}

    public mutating func update(micLevel: Double, speakerLevel: Double, now: TimeInterval,
                                speakerActive: Bool) -> Bool {
        if now - lastSample > 0.15 { consecutive = 0 }
        lastSample = now
        guard speakerActive,
              micLevel.isFinite, speakerLevel.isFinite,
              micLevel >= threshold,
              micLevel >= speakerLevel + speakerMargin else {
            consecutive = 0
            return false
        }
        consecutive += 1
        guard consecutive >= max(1, requiredChunks), now - lastOnset >= cooldown else { return false }
        consecutive = 0
        lastOnset = now
        return true
    }

    /// Clear the current onset run. Pass `now` after a local flush to retain
    /// the cooldown and avoid immediately flushing again on the same echo.
    public mutating func reset(now: TimeInterval? = nil) {
        consecutive = 0
        if let now { lastOnset = max(lastOnset, now) }
        else { lastOnset = -.infinity }
    }
}

/// Request access without opening an audio stream.
@MainActor
public final class MicrophonePermission: ObservableObject {
    @Published public private(set) var status: AVAuthorizationStatus
    @Published public private(set) var requesting = false
    private let readStatus: () -> AVAuthorizationStatus
    private let request: () async -> Bool

    public convenience init() {
        self.init(readStatus: { MicStreamer.permission },
                  request: { await AVCaptureDevice.requestAccess(for: .audio) })
    }

    init(readStatus: @escaping () -> AVAuthorizationStatus, request: @escaping () async -> Bool) {
        self.readStatus = readStatus
        self.request = request
        status = readStatus()
    }

    public func refresh() {
        let current = readStatus()
        if current != status { status = current }
    }

    public func resolve(openSettings: () -> Void) async {
        guard !requesting else { return }
        refresh()
        guard status == .notDetermined else {
            openSettings()
            return
        }
        requesting = true
        defer { requesting = false }
        _ = await request()
        refresh()
    }
}

/// The microphone stream `AppState` drives. `MicStreamer` is the real one;
/// tests substitute a fake that records calls and feeds synthetic PCM.
public protocol MicrophoneStreaming: AnyObject {
    var onChunk: ((Data) -> Void)? { get set }
    var onLevel: ((Double) -> Void)? { get set }
    var deviceID: UInt32? { get set }
    func start() throws
    func stop()
}

/// Microphone -> 24 kHz mono PCM16 chunks. Starting it opens the mic (and may
/// prompt for permission); nothing starts it until the user holds the talk key.
public final class MicStreamer: MicrophoneStreaming {
    let engine = AVAudioEngine()
    var converter: PCMConverter?
    var chunker = PCMChunker()
    private var captureSession: AVCaptureSession?
    private var captureDelegate: CaptureDelegate?
    private let captureQueue = DispatchQueue(label: "ai.freefall.mic.capture")
    public var onChunk: ((Data) -> Void)?
    public var onLevel: ((Double) -> Void)?
    public private(set) var running = false
    /// Core Audio device to open; nil = the system default input.
    public var deviceID: UInt32?

    public init() {}

    public static var permission: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }

    public func start() throws {
        guard !running else { return }
        // When an explicit input device is selected (e.g., Built-in Mic while a
        // 16 kHz Bluetooth HFP device is system default), AVAudioEngine throws
        // CoreAudio -10868 (kAudioUnitErr_FormatNotSupported). AVCaptureSession
        // binds directly to the chosen device UID and resamples cleanly to 24 kHz.
        if let id = deviceID, let uid = Self.deviceUID(for: id) {
            do {
                try startCaptureSession(deviceUID: uid)
                running = true
                return
            } catch {
                // Fall back to system default capture/engine if the saved device vanished.
            }
        }
        do {
            try startAudioEngine()
            running = true
        } catch let engineError {
            do {
                try startCaptureSession(deviceUID: nil)
                running = true
            } catch {
                throw engineError
            }
        }
    }

    private func startAudioEngine() throws {
        let input = engine.inputNode
        let fmt = Self.tapFormat(hardware: input.inputFormat(forBus: 0), node: input.outputFormat(forBus: 0))
        converter = PCMConverter(from: fmt)
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, _ in self?.handle(buf) }
        do {
            try engine.start()
        } catch {
            // Left in place, this tap makes the next start install a second
            // one on bus 0, and AVAudioEngine raises an uncaught exception.
            input.removeTap(onBus: 0)
            throw error
        }
    }

    private func startCaptureSession(deviceUID: String?) throws {
        let device: AVCaptureDevice?
        if let uid = deviceUID {
            device = AVCaptureDevice(uniqueID: uid) ?? AVCaptureDevice.default(for: .audio)
        } else {
            device = AVCaptureDevice.default(for: .audio)
        }
        guard let device else {
            throw NSError(domain: "Freefall.MicStreamer", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "No microphone device available"])
        }
        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            throw NSError(domain: "Freefall.MicStreamer", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Cannot attach microphone input"])
        }
        session.addInput(input)
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 24_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let delegate = CaptureDelegate { [weak self] samples in
            self?.emitSamples(samples)
        }
        output.setSampleBufferDelegate(delegate, queue: captureQueue)
        guard session.canAddOutput(output) else {
            throw NSError(domain: "Freefall.MicStreamer", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "Cannot attach microphone output"])
        }
        session.addOutput(output)
        session.startRunning()
        guard session.isRunning else {
            session.stopRunning()
            throw NSError(domain: "Freefall.MicStreamer", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "Microphone capture session did not start"])
        }
        captureSession = session
        captureDelegate = delegate
    }

    private static func deviceUID(for id: UInt32) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(AudioDeviceID(id), &addr, 0, nil, &size, &value) == noErr,
              let v = value else { return nil }
        return v.takeRetainedValue() as String
    }

    /// The format the microphone tap is installed with: the input hardware's
    /// own (public #1207). After a switch to the saved device, the node's
    /// output format can still carry the output device's rate (44.1 kHz with
    /// the input at 48 kHz), and installTap then raises "format mismatch" and
    /// the mic never starts. `PCMConverter` resamples either way. The node's
    /// format stays the fallback when the hardware reports none.
    static func tapFormat(hardware: AVAudioFormat, node: AVAudioFormat) -> AVAudioFormat {
        hardware.sampleRate > 0 && hardware.channelCount > 0 ? hardware : node
    }

    public func stop() {
        guard running else { return }
        if let session = captureSession {
            session.stopRunning()
            captureSession = nil
            captureDelegate = nil
        } else {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        running = false
        if let tail = chunker.flush() { onChunk?(tail) }
    }

    /// Public so tests can feed generated buffers without a microphone.
    public func handle(_ buf: AVAudioPCMBuffer) {
        if converter == nil { converter = PCMConverter(from: buf.format) }
        guard let samples = converter?.convert(buf), !samples.isEmpty else { return }
        emitSamples(samples)
    }

    private func emitSamples(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        onLevel?(AudioLevel.level(samples))
        for c in chunker.push(samples) { onChunk?(c) }
    }

    private final class CaptureDelegate: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
        let onSamples: ([Int16]) -> Void
        init(_ onSamples: @escaping ([Int16]) -> Void) { self.onSamples = onSamples }

        func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                           from connection: AVCaptureConnection) {
            guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
            var length = 0
            var pointer: UnsafeMutablePointer<Int8>?
            let status = CMBlockBufferGetDataPointer(
                block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer
            )
            guard status == noErr, let pointer, length >= 2 else { return }
            let count = length / 2
            let raw = UnsafeRawPointer(pointer)
            var samples = [Int16](repeating: 0, count: count)
            samples.withUnsafeMutableBytes { dst in
                dst.copyMemory(from: UnsafeRawBufferPointer(start: raw, count: count * 2))
            }
            onSamples(samples)
        }
    }
}

/// Watches whether PCM is still arriving while capture is active. Pure and
/// clock-injected so tests can drive stalls and recoveries without waiting.
/// Any PCM counts, including silence: only missing callbacks are a stall.
public struct MicrophoneAudioWatch: Equatable, Sendable {
    public static let defaultTimeout: TimeInterval = 2.0
    public let timeout: TimeInterval
    private var startedAt: TimeInterval?
    private var lastPCM: TimeInterval?
    private var warned = false

    public init(timeout: TimeInterval = Self.defaultTimeout) { self.timeout = timeout }

    public var isActive: Bool { startedAt != nil }

    public mutating func start(now: TimeInterval) {
        startedAt = now
        lastPCM = nil
        warned = false
    }

    public mutating func stop() {
        startedAt = nil
        lastPCM = nil
        warned = false
    }

    /// A PCM callback arrived. Returns true when this ends a stall that was
    /// already warned about, so the caller can clear the warning once.
    @discardableResult
    public mutating func pcm(now: TimeInterval) -> Bool {
        guard startedAt != nil else { return false }
        lastPCM = now
        let recovered = warned
        warned = false
        return recovered
    }

    /// While a warned stall goes on: seconds since the last PCM (or since
    /// capture started). nil when there is no warned stall.
    public func stalledFor(now: TimeInterval) -> TimeInterval? {
        guard let start = startedAt, warned else { return nil }
        return now - (lastPCM ?? start)
    }

    /// True once per stall, when no PCM arrived for `timeout` seconds since
    /// capture started or the last callback.
    public mutating func check(now: TimeInterval) -> Bool {
        guard let start = startedAt, !warned else { return false }
        guard now - (lastPCM ?? start) >= timeout else { return false }
        warned = true
        return true
    }
}
