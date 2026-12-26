import ConnectifyCore
import PhotosUI
import SwiftUI

/// Where messages are written: text, photos and voice notes.
struct Composer: View {
    let conversationId: String
    @Binding var replyingTo: ChatMessage?
    /// A message of mine whose text is being changed. While set, the field holds that text.
    @Binding var editing: ChatMessage?
    @Environment(AppSession.self) private var session
    @State private var draft = ""
    /// What was in the field before the edit began: it comes back afterwards.
    @State private var aside = ""
    @State private var picked: [PhotosPickerItem] = []
    @State private var photos: [PreparedPhoto] = []
    @State private var loadingPhotos = false
    @State private var ephemeral = false
    @State private var recorder = VoiceRecorder()
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var focused: Bool

    private var hasText: Bool { !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            if let editing { editBar(editing) } else if let replyingTo { replyBar(replyingTo) }
            if editing == nil, !photos.isEmpty || loadingPhotos { photoTray }
            if recorder.recording {
                recordingBar.transition(.opacity)
            } else {
                inputBar.transition(.opacity)
            }
        }
        .floating(in: RoundedRectangle(cornerRadius: 25, style: .continuous))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .animation(.snappy(duration: 0.22), value: replyingTo?.id)
        .animation(.snappy(duration: 0.22), value: editing?.id)
        .animation(.snappy(duration: 0.22), value: photos.count)
        .animation(.snappy(duration: 0.22), value: recorder.recording)
        .onAppear { draft = session.drafts[conversationId] ?? "" }
        .onDisappear { session.keepDraft(editing == nil ? draft : aside, in: conversationId) }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { session.keepDraft(editing == nil ? draft : aside, in: conversationId) }
        }
        .onChange(of: editing?.id) { before, id in
            if id != nil {
                if before == nil { aside = draft }
                draft = editing?.text ?? ""
                focused = true
            } else {
                draft = aside
                aside = ""
            }
        }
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
        HStack(alignment: .bottom, spacing: 2) {
            if editing == nil {
                PhotosPicker(selection: $picked, maxSelectionCount: 10, matching: .images) {
                    Image(systemName: "photo.on.rectangle.angled").font(.system(size: 19, weight: .medium)).frame(width: 46, height: 46).contentShape(Rectangle())
                }
                .buttonStyle(PressStyle(scale: 0.88))
                .foregroundStyle(Color.accentColor)
                .accessibilityLabel("Adjuntar fotos")
            } else {
                Color.clear.frame(width: 14, height: 46)
            }
            TextField("Mensaje", text: $draft, axis: .vertical)
                .lineLimit(1...6)
                .focused($focused)
                .padding(.vertical, 12)
                .onChange(of: draft) { _, value in
                    if focused, !value.isEmpty, editing == nil { session.noteTyping(in: conversationId) }
                }
            // One button that changes its job, so the hand does not have to look for it.
            if editing != nil {
                Button { saveEdit() } label: { roundButton("checkmark", filled: hasText) }
                    .buttonStyle(PressStyle(scale: 0.85))
                    .disabled(!hasText)
                    .accessibilityLabel("Guardar el cambio")
            } else {
                Button {
                    if canSend { send() } else { record() }
                } label: {
                    roundButton(canSend ? "arrow.up" : "mic.fill", filled: canSend)
                }
                .buttonStyle(PressStyle(scale: 0.85))
                .animation(.snappy(duration: 0.18), value: canSend)
                .accessibilityLabel(canSend ? "Enviar" : "Grabar nota de voz")
            }
        }
        .frame(minHeight: 50)
    }

    private var canSend: Bool { hasText || !photos.isEmpty }

    private func roundButton(_ symbol: String, filled: Bool) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .bold))
            .contentTransition(.symbolEffect(.replace))
            .foregroundStyle(filled ? .white : .accentColor)
            .frame(width: 38, height: 38)
            .background(Theme.brand.opacity(filled ? 1 : 0), in: Circle())
            .padding(6)
            .contentShape(Rectangle())
    }

    private func record() {
        Task {
            if await recorder.start() {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            } else {
                session.notice = "Permite el micrófono en Ajustes para enviar notas de voz."
            }
        }
    }

    private var recordingBar: some View {
        HStack(spacing: 12) {
            Button(role: .destructive) { recorder.cancel() } label: {
                Image(systemName: "trash").font(.system(size: 18, weight: .medium)).foregroundStyle(.red).frame(width: 46, height: 46).contentShape(Rectangle())
            }
            .buttonStyle(PressStyle(scale: 0.88))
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
                roundButton("arrow.up", filled: true)
            }
            .buttonStyle(PressStyle(scale: 0.85))
            .accessibilityLabel("Enviar nota de voz")
        }
        .frame(minHeight: 50)
    }

    private func replyBar(_ message: ChatMessage) -> some View {
        HStack(spacing: 10) {
            Capsule().fill(Color.accentColor).frame(width: 3, height: 32)
            VStack(alignment: .leading, spacing: 1) {
                Text(message.senderId == session.me ? "Tú" : (session.user(message.senderId)?.name ?? ""))
                    .font(.system(.caption, design: .rounded).weight(.bold)).foregroundStyle(Color.accentColor)
                Text(message.preview).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button { replyingTo = nil } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                .accessibilityLabel("No responder")
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func editBar(_ message: ChatMessage) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "pencil").font(.system(size: 15, weight: .semibold)).foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 1) {
                Text("Editando mensaje")
                    .font(.system(.caption, design: .rounded).weight(.bold)).foregroundStyle(Color.accentColor)
                Text(message.preview).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button { editing = nil } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                .accessibilityLabel("No editar")
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func saveEdit() {
        guard let message = editing else { return }
        let text = draft
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        editing = nil
        Task { await session.edit(message, text: text) }
    }

    private var photoTray: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(photos) { photo in
                        if let image = photo.thumbnail {
                            Image(uiImage: image)
                                .resizable().scaledToFill()
                                .frame(width: 64, height: 64)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .transition(.scale(scale: 0.6).combined(with: .opacity))
                                .overlay(alignment: .topTrailing) {
                                    Button { photos.removeAll { $0.id == photo.id } } label: {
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
            withAnimation(.snappy(duration: 0.28)) { session.send(text: text, replyTo: reply, in: conversationId) }
        } else {
            Task { await session.send(photos: toSend, caption: text, ephemeral: once, in: conversationId) }
        }
    }
}
