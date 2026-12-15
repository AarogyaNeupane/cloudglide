import AppKit
import CoreAudio

/// Short, mono feedback sounds. NSSound owns playback, so feedback never
/// configures or restarts the microphone's audio engine.
@MainActor
public final class SoundFeedback {
    public static let shared = SoundFeedback()
    public var isEnabled = true {
        didSet {
            if !isEnabled { sounds.values.forEach { $0.stop() } }
        }
    }

    private var sounds: [Cue: NSSound] = [:]

    public init() {}

    public func playVoiceStart() { play(.start) }
    public func playVoiceStop() { play(.stop) }
    public func playActionClick() { play(.click) }
    public func playAnnotation() { play(.annotation) }
    public func playCancel() { play(.cancel) }
    public func playComplete() { play(.complete) }

    private func play(_ cue: Cue) {
        guard isEnabled, hasOutputDevice else { return }
        if sounds[cue] == nil {
            sounds[cue] = NSSound(data: cue.wave())
        }
        guard let sound = sounds[cue], !sound.isPlaying else { return }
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

    private enum Cue {
        case start, stop, click, annotation, cancel, complete

        // Time in milliseconds. A rounded attack and a damped, windowed
        // release bring every partial to zero at both ends of the buffer.
        typealias Tone = (hz: Double, delay: Double, gain: Double)
        var recipe: (length: Int, attack: Double, decay: Double, tones: [Tone]) {
            switch self {
            case .start: (140, 7, 2.3, [(523.25, 0, 0.068), (784, 43, 0.052), (1046.5, 0, 0.009)])
            case .stop: (120, 6, 2.6, [(698.46, 0, 0.055), (466.16, 37, 0.064)])
            case .click: (35, 1, 5.7, [(960, 0, 0.074), (2120, 0, 0.042), (3190, 0, 0.014)])
            case .annotation: (160, 12, 2, [(1046.5, 0, 0.035), (1568, 24, 0.026), (2096, 47, 0.013)])
            case .cancel: (90, 3, 4.2, [(174.61, 0, 0.088), (349.23, 0, 0.028), (520, 0, 0.01)])
            case .complete: (140, 5, 2.7, [(659.26, 0, 0.061), (987.77, 18, 0.04), (1318.51, 0, 0.01)])
            }
        }

        func wave() -> Data {
            let (length, attack, decay, tones) = recipe
            let rate = 48_000
            let count = rate * length / 1000
            let bytes = UInt32(count * 2)
            var data = Data(capacity: 44 + Int(bytes))
            func append<T: FixedWidthInteger>(_ value: T) {
                withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
            }
            data.append(contentsOf: "RIFF".utf8)
            append(bytes + 36)
            data.append(contentsOf: "WAVEfmt ".utf8)
            append(UInt32(16))
            append(UInt16(1)) // PCM
            append(UInt16(1)) // mono
            append(UInt32(rate))
            append(UInt32(rate * 2))
            append(UInt16(2))
            append(UInt16(16))
            data.append(contentsOf: "data".utf8)
            append(bytes)

            for index in 0..<count {
                let ms = Double(index) * 1000 / Double(rate)
                var sample = 0.0
                for tone in tones where ms >= tone.delay {
                    let t = ms - tone.delay
                    let progress = t / (Double(length) - tone.delay)
                    let rise = 0.5 - 0.5 * cos(.pi * min(1, t / attack))
                    let tail = exp(-decay * progress) * (0.5 + 0.5 * cos(.pi * progress))
                    sample += tone.gain * rise * tail * sin(2 * .pi * tone.hz * t / 1000)
                }
                append(Int16(clamping: Int(sample * Double(Int16.max))))
            }
            return data
        }
    }
}
