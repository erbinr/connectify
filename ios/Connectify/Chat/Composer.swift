import ConnectifyCore
import PhotosUI
import SwiftUI

/// Where messages are written: text, photos and voice notes.
struct Composer: View {
    let conversationId: String
    @Binding var draft: String
    @Binding var replyingTo: ChatMessage?
    @Environment(AppSession.self) private var session
    @State private var picked: [PhotosPickerItem] = []
    @State private var photos: [PreparedPhoto] = []
    @State private var loadingPhotos = false
    @State private var ephemeral = false
    @State private var recorder = VoiceRecorder()
    @FocusState private var focused: Bool

    private var hasText: Bool { !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            if let replyingTo { replyBar(replyingTo) }
            if !photos.isEmpty || loadingPhotos { photoTray }
            if recorder.recording {
                recordingBar
            } else {
                inputBar
            }
        }
        .background(.bar)
        .animation(.snappy(duration: 0.2), value: replyingTo?.id)
        .animation(.snappy(duration: 0.2), value: photos.count)
        .animation(.snappy(duration: 0.2), value: recorder.recording)
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            loadingPhotos = true
            Task {
                let loaded = await ImageTools.load(items)
                photos = Array((photos + loaded).prefix(10))
                picked = []
                loadingPhotos = false
            }
        }
        .onChange(of: replyingTo?.id) { _, id in
            if id != nil { focused = true }
        }
    }

    private var inputBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            PhotosPicker(selection: $picked, maxSelectionCount: 10, matching: .images) {
                Image(systemName: "paperclip").font(.system(size: 21)).frame(width: 36, height: 36)
            }
            .accessibilityLabel("Adjuntar fotos")
            TextField("Mensaje", text: $draft, axis: .vertical)
                .lineLimit(1...6)
                .focused($focused)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 19, style: .continuous))
                .onChange(of: draft) { _, value in
                    if !value.isEmpty { session.noteTyping(in: conversationId) }
                }
            if hasText || !photos.isEmpty {
                Button(action: send) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(Color.accentColor, in: Circle())
                }
                .transition(.scale.combined(with: .opacity))
                .accessibilityLabel("Enviar")
            } else {
                Button {
                    Task {
                        if await recorder.start() {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        } else {
                            session.notice = "Permite el micrófono en Ajustes para enviar notas de voz."
                        }
                    }
                } label: {
                    Image(systemName: "mic").font(.system(size: 21)).frame(width: 36, height: 36)
                }
                .transition(.scale.combined(with: .opacity))
                .accessibilityLabel("Grabar nota de voz")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .animation(.snappy(duration: 0.15), value: hasText)
    }

    private var recordingBar: some View {
        HStack(spacing: 12) {
            Button(role: .destructive) { recorder.cancel() } label: {
                Image(systemName: "trash").font(.system(size: 19)).frame(width: 36, height: 36)
            }
            .accessibilityLabel("Descartar la grabación")
            Circle().fill(.red).frame(width: 9, height: 9).opacity(0.4 + recorder.level * 0.6)
            Text(TimeText.duration(ms: Int(recorder.seconds * 1000))).font(.body.monospacedDigit())
            Capsule().fill(Color.accentColor.opacity(0.3)).frame(height: 4)
                .overlay(alignment: .leading) {
                    GeometryReader { area in
                        Capsule().fill(Color.accentColor).frame(width: area.size.width * recorder.level)
                    }
                }
                .animation(.linear(duration: 0.05), value: recorder.level)
            Button {
                guard let note = recorder.finish() else {
                    session.notice = "La nota es demasiado corta."
                    return
                }
                Task { await session.send(voice: note.data, durationMs: note.durationMs, waveform: note.waveform, in: conversationId) }
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(Color.accentColor, in: Circle())
            }
            .accessibilityLabel("Enviar nota de voz")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private func replyBar(_ message: ChatMessage) -> some View {
        HStack(spacing: 10) {
            Capsule().fill(Color.accentColor).frame(width: 3, height: 32)
            VStack(alignment: .leading, spacing: 1) {
                Text(message.senderId == session.me ? "Tú" : (session.user(message.senderId)?.name ?? ""))
                    .font(.caption.weight(.semibold)).foregroundStyle(Color.accentColor)
                Text(message.preview).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button { replyingTo = nil } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                .accessibilityLabel("No responder")
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private var photoTray: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(photos.indices, id: \.self) { index in
                        if let image = UIImage(data: photos[index].jpeg) {
                            Image(uiImage: image)
                                .resizable().scaledToFill()
                                .frame(width: 64, height: 64)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(alignment: .topTrailing) {
                                    Button { photos.remove(at: index) } label: {
                                        Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.6))
                                    }
                                    .offset(x: 5, y: -5)
                                    .accessibilityLabel("Quitar foto")
                                }
                        }
                    }
                    if loadingPhotos { ProgressView().frame(width: 64, height: 64) }
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
            }
            Toggle(isOn: $ephemeral) {
                Label("Desaparece al verse", systemImage: "timer").font(.footnote)
            }
            .toggleStyle(.button)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .padding(.horizontal, 12)
        }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func send() {
        let text = draft
        let reply = replyingTo?.id
        let toSend = photos
        let once = ephemeral
        // The field empties at once; the message is already in the chat as "sending".
        draft = ""
        replyingTo = nil
        photos = []
        ephemeral = false
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        if toSend.isEmpty {
            session.send(text: text, replyTo: reply, in: conversationId)
        } else {
            Task { await session.send(photos: toSend, caption: text, ephemeral: once, in: conversationId) }
        }
    }
}
