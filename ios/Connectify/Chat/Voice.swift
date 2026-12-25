import AVFoundation
import ConnectifyCore
import Observation
import SwiftUI

/// Records a voice note to a temporary file and measures its level for the waveform.
@MainActor
@Observable
final class VoiceRecorder {
    private(set) var recording = false
    private(set) var seconds: TimeInterval = 0
    private(set) var level: Double = 0
    private var recorder: AVAudioRecorder?
    private var levels: [Double] = []
    private var timer: Timer?
    private var url: URL?

    struct Result {
        var data: Data
        var durationMs: Int
        var waveform: [Int]
    }

    /// Answers false when the microphone is not allowed.
    func start() async -> Bool {
        guard await AVAudioApplication.requestRecordPermission() else { return false }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
            try session.setActive(true)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("voz-\(UUID().uuidString).m4a")
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 24_000, AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 32_000, AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
            ]
            let recorder = try AVAudioRecorder(url: url, settings: settings)
            recorder.isMeteringEnabled = true
            guard recorder.record(forDuration: TimeInterval(Waveform.maxDurationMs) / 1000) else { return false }
            self.recorder = recorder
            self.url = url
            levels = []
            seconds = 0
            recording = true
            timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
            return true
        } catch {
            return false
        }
    }

    private func tick() {
        guard let recorder, recorder.isRecording else { return }
        recorder.updateMeters()
        // From decibels (-60…0) to 0…1.
        let value = max(0, min(1, (Double(recorder.averagePower(forChannel: 0)) + 60) / 60))
        levels.append(value)
        level = value
        seconds = recorder.currentTime
    }

    /// Stops and answers the note, or nil when it was too short to mean anything.
    func finish() -> Result? {
        guard let recorder, let url else { return nil }
        let duration = Int(recorder.currentTime * 1000)
        end()
        defer { try? FileManager.default.removeItem(at: url) }
        guard duration >= Waveform.minDurationMs, let data = try? Data(contentsOf: url) else { return nil }
        return Result(data: data, durationMs: duration, waveform: Waveform.encode(levels))
    }

    func cancel() {
        let url = url
        end()
        if let url { try? FileManager.default.removeItem(at: url) }
    }

    private func end() {
        timer?.invalidate()
        timer = nil
        recorder?.stop()
        recorder = nil
        url = nil
        recording = false
        level = 0
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// Plays one voice note at a time.
@MainActor
@Observable
final class VoicePlayer: NSObject, AVAudioPlayerDelegate {
    static let shared = VoicePlayer()
    private(set) var playingId: String?
    private(set) var progress: Double = 0
    private var player: AVAudioPlayer?
    private var timer: Timer?

    func toggle(id: String, data: @escaping () async -> Data?) {
        if playingId == id {
            stop()
            return
        }
        stop()
        playingId = id
        Task {
            guard let bytes = await data(), playingId == id else {
                if playingId == id { stop() }
                return
            }
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
            try? AVAudioSession.sharedInstance().setActive(true)
            guard let player = try? AVAudioPlayer(data: bytes) else {
                stop()
                return
            }
            player.delegate = self
            player.play()
            self.player = player
            followProgress()
        }
    }

    private func followProgress() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let player = self.player, player.duration > 0 else { return }
                self.progress = player.currentTime / player.duration
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        player?.stop()
        player = nil
        playingId = nil
        progress = 0
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.stop() }
    }
}

struct VoiceBubble: View {
    let item: Payload.Media
    let tint: Color
    /// Over the button, which is filled with the tint.
    var icon: Color = .white
    @Environment(AppSession.self) private var session
    private var player: VoicePlayer { VoicePlayer.shared }

    var body: some View {
        let playing = player.playingId == item.id
        let heights = Waveform.heights(item.waveform)
        HStack(spacing: 10) {
            Button {
                let session = session
                let item = item
                player.toggle(id: item.id) { await session.file(item) }
            } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(icon)
                    .frame(width: 36, height: 36)
                    .background(tint, in: Circle())
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(PressStyle(scale: 0.88))
            .accessibilityLabel(playing ? "Pausar nota de voz" : "Reproducir nota de voz")
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .center, spacing: 1.5) {
                    ForEach(heights.indices, id: \.self) { index in
                        let done = playing && Double(index) / Double(heights.count) < player.progress
                        Capsule()
                            .fill(done ? tint : tint.opacity(0.35))
                            .frame(width: 2, height: max(3, heights[index] * 22))
                    }
                }
                .frame(height: 22)
                Text(TimeText.duration(ms: item.durationMs ?? 0))
                    .font(.caption2.monospacedDigit())
                    .opacity(0.75)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
