import ConnectifyCore
import os
import Speech
import SwiftUI

/// Voice notes turned into text, on this iPhone and nowhere else: the audio is never sent to a
/// server to be recognised, so the end to end encryption stays whole. Each chat chooses whether
/// the notes it receives are transcribed by themselves.
@MainActor
@Observable
final class Transcripts {
    static let shared = Transcripts()

    enum State: Equatable {
        case working
        case done(String)
        /// Nothing could be made out, or this iPhone cannot transcribe in its language.
        case failed
    }

    /// The chats where voice notes are transcribed as they arrive.
    private(set) var automatic: Set<String> = []
    private(set) var states: [String: State] = [:]
    @ObservationIgnored private var disk: SealedDisk?

    private struct Saved: Codable {
        var automatic: [String]
        var texts: [String: String]
    }

    func load(from disk: SealedDisk) async {
        self.disk = disk
        guard let saved = await disk.load(Saved.self, from: "transcripts.json") else { return }
        automatic = Set(saved.automatic)
        states = saved.texts.mapValues { .done($0) }
    }

    func forgetAll() {
        automatic = []
        states = [:]
        disk = nil
    }

    private func save() {
        var texts: [String: String] = [:]
        for (id, state) in states {
            if case .done(let text) = state { texts[id] = text }
        }
        let saved = Saved(automatic: automatic.sorted(), texts: texts)
        let disk = disk
        Task { await disk?.save(saved, as: "transcripts.json") }
    }

    func isAutomatic(_ conversationId: String) -> Bool { automatic.contains(conversationId) }

    /// Turns it on or off for one chat. Turning it on asks for the system's permission the first time.
    /// Answers why it stayed off, or nil when it was done.
    func setAutomatic(_ on: Bool, in conversationId: String) async -> String? {
        if on {
            guard await Self.allowed() else { return "Permite el reconocimiento de voz en Ajustes para transcribir las notas." }
            guard Self.recognizer() != nil else { return "Este iPhone no puede transcribir sin enviar el audio fuera, así que no se activa." }
            automatic.insert(conversationId)
        } else {
            automatic.remove(conversationId)
        }
        save()
        return nil
    }

    /// A voice note of someone else is on screen or has just arrived.
    func consider(_ item: Payload.Media, in conversationId: String, session: AppSession) {
        guard automatic.contains(conversationId), states[item.id] == nil else { return }
        transcribe(item, session: session)
    }

    /// Transcribes one note now, whatever the chat says.
    func transcribe(_ item: Payload.Media, session: AppSession) {
        if case .working = states[item.id] { return }
        if case .done = states[item.id] { return }
        states[item.id] = .working
        Task {
            var text: String?
            if await Self.allowed(), let audio = await session.file(item) { text = await Self.recognize(audio) }
            if let text, !text.isEmpty {
                states[item.id] = .done(text)
                save()
            } else {
                states[item.id] = .failed
            }
        }
    }

    // MARK: Recognition

    /// Off the main actor: the system answers on a thread of its own.
    private nonisolated static func allowed() async -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { status in continuation.resume(returning: status == .authorized) }
            }
        default: return false
        }
    }

    /// One that works without the network, in the language of the phone or else in Spanish.
    private nonisolated static func recognizer() -> SFSpeechRecognizer? {
        for locale in [Locale.current, Locale(identifier: "es-MX"), Locale(identifier: "es-ES"), Locale(identifier: "es-US")] {
            if let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable, recognizer.supportsOnDeviceRecognition { return recognizer }
        }
        return nil
    }

    private nonisolated static func recognize(_ audio: Data) async -> String? {
        guard let recognizer = recognizer() else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("transcribir-\(UUID().uuidString).m4a")
        do {
            try audio.write(to: url, options: [.atomic, .completeFileProtection])
        } catch {
            return nil
        }
        defer { try? FileManager.default.removeItem(at: url) }
        let request = SFSpeechURLRecognitionRequest(url: url)
        // Never to Apple's servers: on this iPhone or not at all.
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        let answered = OSAllocatedUnfairLock(initialState: false)
        return await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            recognizer.recognitionTask(with: request) { result, error in
                guard error != nil || result?.isFinal == true else { return }
                let first = answered.withLock { done in
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(returning: result?.bestTranscription.formattedString) }
            }
        }
    }
}

/// The text of a voice note, under its bubble.
struct TranscriptLine: View {
    let item: Payload.Media

    var body: some View {
        let state = Transcripts.shared.states[item.id]
        Group {
            switch state {
            case .working:
                Label("Transcribiendo…", systemImage: "waveform")
                    .font(.footnote)
                    .opacity(0.7)
            case .done(let text):
                Text(text)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            case .failed:
                Text("No se pudo transcribir.")
                    .font(.footnote)
                    .opacity(0.7)
            case nil:
                EmptyView()
            }
        }
    }
}

/// The switch in the settings of a chat.
struct TranscribeToggle: View {
    let conversationId: String
    @Environment(AppSession.self) private var session

    var body: some View {
        Section {
            Toggle(isOn: Binding(
                get: { Transcripts.shared.isAutomatic(conversationId) },
                set: { on in
                    Task {
                        if let reason = await Transcripts.shared.setAutomatic(on, in: conversationId) { session.notice = reason }
                    }
                }
            )) {
                Label("Transcribir notas de voz", systemImage: "text.bubble")
            }
        } footer: {
            Text("Las notas de voz que recibas en este chat se pasan a texto solas. Se hace en tu iPhone: el audio no sale de él.")
        }
    }
}
