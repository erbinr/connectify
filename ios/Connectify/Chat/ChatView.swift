import ConnectifyCore
import PhotosUI
import SwiftUI

struct ChatView: View {
    let conversationId: String
    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var replyingTo: ChatMessage?
    @State private var showingInfo = false
    @State private var reporting: ChatMessage?
    @State private var viewing: PhotoViewer.Selection?
    @State private var atBottom = true

    private var conversation: Conversation? { session.conversation(conversationId) }

    var body: some View {
        let messages = session.messages(in: conversationId)
        let rows = ChatRowModel.build(messages, me: session.me)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    if session.threads[conversationId]?.hasMore == true, session.threads[conversationId]?.loaded == true {
                        ProgressView()
                            .padding()
                            .onAppear { Task { await session.loadOlder(conversationId) } }
                    } else {
                        EncryptionNote(group: conversation?.isGroup == true)
                    }
                    ForEach(rows) { row in
                        if let day = row.day {
                            Text(day)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(.thinMaterial, in: Capsule())
                                .padding(.vertical, 8)
                        }
                        if let conversation {
                            MessageRow(
                                row: row, conversation: conversation, quoted: row.message.replyTo.flatMap { id in messages.first { $0.id == id } },
                                onReply: { replyingTo = row.message },
                                onReport: { reporting = row.message },
                                onOpenPhoto: { index in viewing = .init(message: row.message, index: index) },
                                onJump: { id in withAnimation { proxy.scrollTo(id, anchor: .center) } }
                            )
                            .id(row.message.id)
                        }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                        .onAppear { atBottom = true }
                        .onDisappear { atBottom = false }
                }
                .padding(.horizontal, 8)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.chatBackground)
            .overlay(alignment: .bottomTrailing) {
                if !atBottom {
                    Button {
                        withAnimation(.snappy) { proxy.scrollTo("bottom", anchor: .bottom) }
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 38, height: 38)
                            .background(.regularMaterial, in: Circle())
                            .overlay(alignment: .topTrailing) {
                                if let unread = conversation?.unread, unread > 0 {
                                    Text("\(unread)").font(.caption2.weight(.bold)).foregroundStyle(.white)
                                        .padding(.horizontal, 5).padding(.vertical, 1)
                                        .background(Color.accentColor, in: Capsule())
                                        .offset(x: 4, y: -6)
                                }
                            }
                    }
                    .padding(12)
                    .transition(.scale.combined(with: .opacity))
                    .accessibilityLabel("Ir al final")
                }
            }
            .animation(.snappy(duration: 0.2), value: atBottom)
            .onChange(of: messages.last?.id) { _, _ in
                // A message of mine, or one arriving while at the end, keeps the end in view.
                if atBottom || messages.last?.senderId == session.me {
                    withAnimation(.snappy(duration: 0.25)) { proxy.scrollTo("bottom", anchor: .bottom) }
                }
                if atBottom { session.markRead(conversationId) }
            }
            .onChange(of: atBottom) { _, now in
                if now { session.markRead(conversationId) }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let conversation {
                if conversation.canSend {
                    Composer(conversationId: conversationId, draft: $draft, replyingTo: $replyingTo)
                } else {
                    Text("Ya no puedes escribir en este chat.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(.bar)
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                if let conversation {
                    Button { showingInfo = true } label: { ChatTitle(conversation: conversation) }
                        .buttonStyle(.plain)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if let conversation {
                    Button { showingInfo = true } label: { ConversationAvatar(conversation: conversation, size: 34) }
                        .accessibilityLabel("Información del chat")
                }
            }
        }
        .toolbar(.hidden, for: .tabBar)
        .sheet(isPresented: $showingInfo) {
            if let conversation {
                if let peer = conversation.peer(of: session.me) {
                    ContactProfileView(user: peer.user, conversationId: conversationId)
                } else if conversation.isGroup {
                    GroupInfoView(conversationId: conversationId)
                }
            }
        }
        .sheet(item: $reporting) { message in
            ReportSheet(target: .message(id: message.id, conversationId: conversationId, text: message.text ?? message.preview), blockUserId: conversation?.isGroup == true ? nil : message.senderId)
        }
        .fullScreenCover(item: $viewing) { selection in
            PhotoViewer(selection: selection)
        }
        .task(id: conversationId) {
            session.activeConversationId = conversationId
            draft = UserDefaults.standard.string(forKey: "draft.\(conversationId)") ?? ""
            await session.loadThread(conversationId)
            session.markRead(conversationId)
            // Asking again every 100 s keeps "online" coming for the other person.
            while !Task.isCancelled {
                await session.watchPresence(in: conversationId)
                try? await Task.sleep(for: .seconds(100))
            }
        }
        .onDisappear {
            if session.activeConversationId == conversationId { session.activeConversationId = nil }
            let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                UserDefaults.standard.removeObject(forKey: "draft.\(conversationId)")
            } else {
                UserDefaults.standard.set(text, forKey: "draft.\(conversationId)")
            }
            VoicePlayer.shared.stop()
        }
        .onChange(of: conversation == nil) { _, gone in
            if gone { dismiss() }
        }
    }
}

/// Name and state under it: typing, online, last seen or how many members.
struct ChatTitle: View {
    let conversation: Conversation
    @Environment(AppSession.self) private var session

    private var status: (text: String, lively: Bool)? {
        let typists = session.typists(in: conversation.id)
        if !typists.isEmpty {
            if conversation.isGroup, let name = conversation.member(typists[0])?.user.name { return ("\(name) está escribiendo…", true) }
            return ("escribiendo…", true)
        }
        if conversation.isGroup { return ("\(conversation.members.count) miembros", false) }
        guard let peer = conversation.peer(of: session.me) else { return nil }
        let presence = session.presence[peer.id]
        let text = TimeText.lastSeen(online: presence?.online ?? false, at: presence?.lastSeenAt ?? peer.user.lastSeenAt)
        return text.map { ($0, presence?.online ?? false) }
    }

    var body: some View {
        VStack(spacing: 1) {
            Text(conversation.name(for: session.me)).font(.headline).lineLimit(1)
            if let status {
                Text(status.text)
                    .font(.caption)
                    .foregroundStyle(status.lively ? Color.accentColor : .secondary)
                    .lineLimit(1)
                    .contentTransition(.opacity)
            }
        }
        .animation(.default, value: status?.text)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Abre la información del chat")
    }
}

struct EncryptionNote: View {
    let group: Bool

    var body: some View {
        Label(
            group ? "Los mensajes de este grupo están cifrados de extremo a extremo. Solo sus miembros pueden leerlos."
                : "Los mensajes de este chat están cifrados de extremo a extremo. Solo ustedes dos pueden leerlos.",
            systemImage: "lock.fill"
        )
        .font(.caption)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
    }
}

/// A message with what the list needs to know to draw it next to its neighbours.
struct ChatRowModel: Identifiable {
    var message: ChatMessage
    /// Set on the first message of each day.
    var day: String?
    var mine: Bool
    /// First of a run by the same person: gets the name in a group.
    var startsRun: Bool
    /// Last of a run: gets the tail and, in a group, the picture.
    var endsRun: Bool

    var id: String { message.id }

    static func build(_ messages: [ChatMessage], me: String, calendar: Calendar = .current) -> [ChatRowModel] {
        var rows: [ChatRowModel] = []
        rows.reserveCapacity(messages.count)
        for (index, message) in messages.enumerated() {
            let previous = index > 0 ? messages[index - 1] : nil
            let next = index + 1 < messages.count ? messages[index + 1] : nil
            let newDay = previous.map { !calendar.isDate($0.createdAt, inSameDayAs: message.createdAt) } ?? true
            let joinsPrevious = !newDay && previous?.senderId == message.senderId && message.createdAt.timeIntervalSince(previous?.createdAt ?? .distantPast) < 300
            let joinsNext = next.map { $0.senderId == message.senderId && calendar.isDate($0.createdAt, inSameDayAs: message.createdAt) && $0.createdAt.timeIntervalSince(message.createdAt) < 300 } ?? false
            rows.append(ChatRowModel(message: message, day: newDay ? TimeText.day(message.createdAt, calendar: calendar) : nil, mine: message.senderId == me, startsRun: !joinsPrevious, endsRun: !joinsNext))
        }
        return rows
    }
}
