import ConnectifyCore
import SwiftUI

struct ChatsView: View {
    @Environment(AppSession.self) private var session
    @State private var path: [String] = []
    @State private var search = ""
    @State private var composing = false
    @State private var adding = false
    @State private var offline = false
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
            .animation(.snappy(duration: 0.3), value: shown.map(\.id))
            .overlay {
                if session.conversations.isEmpty {
                    EmptyChats(hasContacts: !session.contacts.friends.isEmpty) {
                        if session.contacts.friends.isEmpty { adding = true } else { composing = true }
                    }
                } else if shown.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
            }
            .searchable(text: $search, prompt: "Buscar")
            .refreshable { await session.refresh() }
            .navigationTitle(offline ? "Conectando…" : "Chats")
            .task(id: session.connected) {
                // Most drops last less than a blink: only the ones that stay are worth a word.
                if !session.connected { try? await Task.sleep(for: .seconds(2)) }
                if !Task.isCancelled { offline = !session.connected }
            }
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
            .sheet(isPresented: $adding) { AddContactView() }
            .clearChatDialog($toClear)
            .onChange(of: session.conversationToOpen, initial: true) { _, id in
                guard let id else { return }
                session.conversationToOpen = nil
                if session.conversation(id) != nil { path = [id] }
            }
        }
    }
}

/// The first thing a new account sees: what to do next, not what is missing.
private struct EmptyChats: View {
    let hasContacts: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var apart: CGFloat = 1

    var body: some View {
        VStack(spacing: 14) {
            BrandMark(apart: apart, mine: Theme.brand, theirs: Theme.pink)
                .frame(height: 128)
                .opacity(1 - apart)
                .padding(.bottom, 8)
            Text(hasContacts ? "Escribe a alguien" : "Añade a la primera persona")
                .font(.system(.title2, design: .rounded).weight(.bold))
            Text(hasContacts ? "Elige un contacto y empieza el chat." : "Pídele su PIN de 6 caracteres o su usuario. Cuando acepte, ya pueden hablar.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button(hasContacts ? "Nuevo chat" : "Añadir contacto", action: action)
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .padding(.top, 6)
        }
        .padding(.horizontal, 40)
        .onAppear {
            if still { apart = 0 } else { withAnimation(.spring(duration: 0.7, bounce: 0.25)) { apart = 0 } }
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
                        .font(.system(.body, design: .rounded).weight(.semibold))
                        .lineLimit(1)
                    if conversation.isMuted() {
                        Image(systemName: "bell.slash.fill").font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    if let preview, preview.senderId == session.me, !preview.isGone {
                        Ticks(receipt: Receipt(preview, in: conversation, me: session.me)).font(.caption)
                    }
                    Text(TimeText.short(conversation.lastMessageAt))
                        .font(.footnote)
                        .foregroundStyle(conversation.unread > 0 ? Color.accentColor : .secondary)
                }
                HStack(alignment: .top) {
                    if !session.typists(in: conversation.id).isEmpty {
                        TypingDots(color: .accentColor, size: 6).frame(height: 20).transition(.opacity)
                    } else if let draft = session.drafts[conversation.id] {
                        (Text("Borrador: ").foregroundStyle(Color.accentColor) + Text(draft).foregroundStyle(.secondary))
                            .font(.subheadline)
                            .lineLimit(2)
                    } else {
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(conversation.unread > 0 && !conversation.isMuted() ? .primary : .secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 4)
                    if conversation.unread > 0 {
                        Text("\(conversation.unread)")
                            .font(.system(.footnote, design: .rounded).weight(.bold))
                            .foregroundStyle(.white)
                            .contentTransition(.numericText())
                            .padding(.horizontal, 6)
                            .frame(minWidth: 22, minHeight: 22)
                            .background(conversation.isMuted() ? Color.gray : Theme.brand, in: Capsule())
                            .transition(.scale.combined(with: .opacity))
                            .accessibilityLabel("\(conversation.unread) sin leer")
                    }
                }
            }
        }
        .padding(.vertical, 5)
        .animation(.snappy(duration: 0.22), value: conversation.unread)
        .animation(.snappy(duration: 0.22), value: session.typists(in: conversation.id))
    }
}
