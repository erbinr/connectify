import ConnectifyCore
import SwiftUI

struct ChatsView: View {
    @Environment(AppSession.self) private var session
    @State private var path: [String] = []
    @State private var search = ""
    @State private var composing = false
    @State private var toClear: Conversation?

    private var shown: [Conversation] {
        let all = session.visibleConversations
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return all }
        return (all + session.archivedConversations).filter { $0.name(for: session.me).lowercased().contains(query) }
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if search.isEmpty, !session.archivedConversations.isEmpty {
                    NavigationLink {
                        ArchivedChatsView(path: $path)
                    } label: {
                        Label("Chats archivados", systemImage: "archivebox")
                            .badge(session.archivedConversations.filter { $0.unread > 0 }.count)
                    }
                }
                ForEach(shown) { chat in
                    NavigationLink(value: chat.id) {
                        ChatRow(conversation: chat)
                    }
                    .chatSwipes(chat, toClear: $toClear)
                }
            }
            .listStyle(.plain)
            .overlay {
                if session.conversations.isEmpty {
                    ContentUnavailableView {
                        Label("Sin chats todavía", systemImage: "bubble.left.and.bubble.right")
                    } description: {
                        Text("Añade un contacto con su usuario o su PIN y escríbele.")
                    } actions: {
                        Button("Nuevo chat") { composing = true }.buttonStyle(.borderedProminent)
                    }
                } else if shown.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
            }
            .searchable(text: $search, prompt: "Buscar")
            .refreshable { await session.refresh() }
            .navigationTitle(session.connected ? "Chats" : "Conectando…")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { composing = true } label: { Image(systemName: "square.and.pencil") }
                        .accessibilityLabel("Nuevo chat")
                }
            }
            .navigationDestination(for: String.self) { id in
                ChatView(conversationId: id)
            }
            .sheet(isPresented: $composing) {
                NewChatView { chat in path = [chat.id] }
            }
            .clearChatDialog($toClear)
            .onChange(of: session.conversationToOpen, initial: true) { _, id in
                guard let id else { return }
                session.conversationToOpen = nil
                if session.conversation(id) != nil { path = [id] }
            }
        }
    }
}

struct ArchivedChatsView: View {
    @Binding var path: [String]
    @Environment(AppSession.self) private var session
    @State private var toClear: Conversation?

    var body: some View {
        List(session.archivedConversations) { chat in
            Button { path = [chat.id] } label: { ChatRow(conversation: chat) }
                .buttonStyle(.plain)
                .chatSwipes(chat, toClear: $toClear)
        }
        .listStyle(.plain)
        .overlay {
            if session.archivedConversations.isEmpty {
                ContentUnavailableView("Nada archivado", systemImage: "archivebox")
            }
        }
        .navigationTitle("Archivados")
        .clearChatDialog($toClear)
    }
}

private extension View {
    func chatSwipes(_ chat: Conversation, toClear: Binding<Conversation?>) -> some View {
        modifier(ChatSwipes(chat: chat, toClear: toClear))
    }

    func clearChatDialog(_ chat: Binding<Conversation?>) -> some View {
        modifier(ClearChatDialog(chat: chat))
    }
}

private struct ChatSwipes: ViewModifier {
    let chat: Conversation
    @Binding var toClear: Conversation?
    @Environment(AppSession.self) private var session

    func body(content: Content) -> some View {
        content
            .swipeActions(edge: .trailing) {
                Button(role: .destructive) { toClear = chat } label: { Label(chat.isGroup ? "Vaciar" : "Eliminar", systemImage: "trash") }
                Button {
                    Task { await session.setArchived(chat.id, !chat.archived) }
                } label: {
                    Label(chat.archived ? "Desarchivar" : "Archivar", systemImage: "archivebox")
                }
                .tint(.gray)
                Button {
                    Task { await session.setMute(chat.id, chat.isMuted() ? .off : .forever) }
                } label: {
                    Label(chat.isMuted() ? "Activar sonido" : "Silenciar", systemImage: chat.isMuted() ? "bell" : "bell.slash")
                }
                .tint(.orange)
            }
            .swipeActions(edge: .leading) {
                if chat.unread > 0 {
                    Button { session.markRead(chat.id) } label: { Label("Leído", systemImage: "checkmark.message") }
                        .tint(.accentColor)
                }
            }
    }
}

private struct ClearChatDialog: ViewModifier {
    @Binding var chat: Conversation?
    @Environment(AppSession.self) private var session

    func body(content: Content) -> some View {
        content.confirmationDialog(
            chat?.isGroup == true ? "¿Vaciar este grupo para ti?" : "¿Eliminar este chat para ti?",
            isPresented: Binding(get: { chat != nil }, set: { if !$0 { chat = nil } }),
            titleVisibility: .visible
        ) {
            Button(chat?.isGroup == true ? "Vaciar" : "Eliminar", role: .destructive) {
                if let id = chat?.id { Task { await session.clearChat(id) } }
            }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text("Los mensajes se borran solo de tu cuenta. Las otras personas conservan su copia.")
        }
    }
}

struct ChatRow: View {
    let conversation: Conversation
    @Environment(AppSession.self) private var session

    private var preview: ChatMessage? { session.previews[conversation.id] }

    private var subtitle: String {
        let typists = session.typists(in: conversation.id)
        if !typists.isEmpty { return "escribiendo…" }
        if let draft = session.pending.last(where: { $0.conversationId == conversation.id }) {
            return draft.message(senderId: session.me).preview
        }
        guard let preview else { return conversation.isGroup ? "Grupo creado" : "" }
        if conversation.isGroup, !preview.isGone {
            let who = preview.senderId == session.me ? "Tú" : (conversation.member(preview.senderId)?.user.name ?? "")
            return who.isEmpty ? preview.preview : "\(who): \(preview.preview)"
        }
        return preview.preview
    }

    var body: some View {
        HStack(spacing: 12) {
            ConversationAvatar(conversation: conversation)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(conversation.name(for: session.me))
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                    if conversation.isMuted() {
                        Image(systemName: "bell.slash.fill").font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    if let preview, preview.senderId == session.me, !preview.isGone {
                        Ticks(message: preview, conversation: conversation).font(.caption)
                    }
                    Text(TimeText.short(conversation.lastMessageAt))
                        .font(.footnote)
                        .foregroundStyle(conversation.unread > 0 ? Color.accentColor : .secondary)
                }
                HStack(alignment: .top) {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(session.typists(in: conversation.id).isEmpty ? Color.secondary : Color.accentColor)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    if conversation.unread > 0 {
                        Text("\(conversation.unread)")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(conversation.isMuted() ? Color.gray : Color.accentColor, in: Capsule())
                            .accessibilityLabel("\(conversation.unread) sin leer")
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }
}

/// One tick: the server has it. Two: it reached the other phone. Two in colour: read.
struct Ticks: View {
    let message: ChatMessage
    let conversation: Conversation
    @Environment(AppSession.self) private var session

    var body: some View {
        switch message.delivery {
        case .sending:
            Image(systemName: "clock").foregroundStyle(.secondary).accessibilityLabel("Enviando")
        case .failed:
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red).accessibilityLabel("No enviado")
        case .sent:
            let others = conversation.members.filter { $0.id != session.me }
            let read = !others.isEmpty && others.allSatisfy { ($0.lastReadAt ?? .distantPast) >= message.createdAt }
            let delivered = !others.isEmpty && others.allSatisfy { ($0.lastDeliveredAt ?? .distantPast) >= message.createdAt }
            if read {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor).accessibilityLabel("Leído")
            } else if delivered {
                Image(systemName: "checkmark.circle").foregroundStyle(.secondary).accessibilityLabel("Entregado")
            } else {
                Image(systemName: "checkmark").foregroundStyle(.secondary).accessibilityLabel("Enviado")
            }
        }
    }
}
