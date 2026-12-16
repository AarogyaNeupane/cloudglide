import AppKit
import CoreAudio

/// Short, mono feedback sounds. NSSound owns playback, so feedback never
/// configures or restarts the microphone's audio engine.
@MainActor
public final class SoundFeedback {
    public static let shared = SoundFeedback()
    public var isEnabled: Bool {
        didSet {
            if !isEnabled {
                pendingCues.removeAll()
                sounds.values.forEach { $0.stop() }
            }
        }
    }

    // Share the immutable WAVs across instances, but keep NSSound on the main actor.
    private static let waveforms = Task.detached(priority: .utility) { () -> [Cue: Data] in
        Dictionary(uniqueKeysWithValues: Cue.allCases.map { ($0, $0.wave()) })
    }
    private var sounds: [Cue: NSSound] = [:]
    private var isWarmingUp = false
    private var pendingCues: [Cue] = []

    public init() {
        isEnabled = UserDefaults.standard.object(forKey: "soundEffectsEnabled") as? Bool ?? true
        prewarm()
    }

    public func prewarm() {
        guard !isWarmingUp, sounds.isEmpty else { return }
        isWarmingUp = true
        let waveforms = Self.waveforms
        Task { @MainActor [weak self] in
            let data = await waveforms.value
            guard let self else { return }
            sounds = data.compactMapValues { NSSound(data: $0) }
            isWarmingUp = false
            if let last = pendingCues.last { play(last) }
            pendingCues.removeAll()
        }
    }

    public func playVoiceStart() { play(.start) }
    public func playVoiceStop() { play(.stop) }
    public func playPushToTalkStart() { play(.pttStart) }
    public func playPushToTalkEnd() { play(.pttEnd) }
    public func playActionClick() { play(.click) }
    public func playAnnotation() { play(.annotation) }
    public func playCancel() { play(.cancel) }
    public func playComplete() { play(.complete) }

    private func play(_ cue: Cue) {
        guard isEnabled else { return }
        if isWarmingUp {
            pendingCues.append(cue)
            return
        }
        guard let sound = sounds[cue], !sound.isPlaying, hasOutputDevice else { return }
        sound.play()
    }

    private var hasOutputDevice: Bool {
        var property = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout.size(ofValue: device))
        return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property, 0, nil,
                                          &size, &device) == noErr && device != kAudioObjectUnknown
    }

    package enum Cue: CaseIterable, Sendable {
        case start, stop, pttStart, pttEnd, click, annotation, cancel, complete

        // Time in milliseconds. A rounded attack and a damped, windowed
        // release bring every partial to zero at both ends of the buffer.
        package typealias Tone = (hz: Double, delay: Double, gain: Double)
        package var recipe: (length: Int, attack: Double, decay: Double, tones: [Tone]) {
            switch self {
            case .start: (140, 7, 2.3, [(523.25, 0, 0.068), (784, 43, 0.052), (1046.5, 0, 0.009)])
            case .stop: (120, 6, 2.6, [(698.46, 0, 0.055), (466.16, 37, 0.064)])
            case .pttStart: (28, 0.8, 4.6, [(760, 0, 0.045), (1240, 5, 0.04)])
            case .pttEnd: (26, 0.8, 4.6, [(1120, 0, 0.043), (680, 5, 0.04)])
            case .click: (35, 1, 5.7, [(960, 0, 0.074), (2120, 0, 0.042), (3190, 0, 0.014)])
            case .annotation: (160, 12, 2, [(1046.5, 0, 0.035), (1568, 24, 0.026), (2096, 47, 0.013)])
            case .cancel: (90, 3, 4.2, [(174.61, 0, 0.088), (349.23, 0, 0.028), (520, 0, 0.01)])
            case .complete: (140, 5, 2.7, [(659.26, 0, 0.061), (987.77, 18, 0.04), (1318.51, 0, 0.01)])
            }
        }

        package func wave() -> Data {
            let (length, attack, decay, tones) = recipe
            let rate = 48_000
            let count = rate * length / 1000
            let bytes = UInt32(count * 2)
            var data = Data(count: 44 + Int(bytes))
            data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
                func tag(_ text: String, at offset: Int) {
                    for (i, byte) in text.utf8.enumerated() { buffer[offset + i] = byte }
                }
                func write<T: FixedWidthInteger>(_ value: T, at offset: Int) {
                    buffer.storeBytes(of: value.littleEndian, toByteOffset: offset, as: T.self)
                }
                tag("RIFF", at: 0)
                write(bytes + 36, at: 4)
                tag("WAVEfmt ", at: 8)
                write(UInt32(16), at: 16)
                write(UInt16(1), at: 20) // PCM
                write(UInt16(1), at: 22) // mono
                write(UInt32(rate), at: 24)
                write(UInt32(rate * 2), at: 28)
                write(UInt16(2), at: 32)
                write(UInt16(16), at: 34)
                tag("data", at: 36)
                write(bytes, at: 40)

                // Data(count:) already zeroed the first and last samples.
                for index in 1..<(count - 1) {
                    let ms = Double(index) * 1000 / Double(rate)
                    var sample = 0.0
                    for tone in tones where ms >= tone.delay {
                        let t = ms - tone.delay
                        let progress = t / (Double(length) - tone.delay)
                        let rise = 0.5 - 0.5 * cos(.pi * min(1, t / attack))
                        let tail = exp(-decay * progress) * (0.5 + 0.5 * cos(.pi * progress))
                        sample += tone.gain * rise * tail * sin(2 * .pi * tone.hz * t / 1000)
                    }
                    write(Int16(clamping: Int(sample * Double(Int16.max))), at: 44 + index * 2)
                }
            }
            return data
        }
    }
}
