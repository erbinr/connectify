import ConnectifyCore
import SwiftUI

/// One chat. This view only holds what is around the messages; the list and the field keep their own
/// state, so that writing a letter does not touch the list and a new message does not touch the field.
struct ChatView: View {
    let conversationId: String
    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var replyingTo: ChatMessage?
    @State private var editing: ChatMessage?
    @State private var showingInfo = false
    @State private var reporting: ChatMessage?
    @State private var viewing: PhotoViewer.Selection?

    private var conversation: Conversation? { session.conversation(conversationId) }

    var body: some View {
        MessageList(
            conversationId: conversationId,
            actions: .init(
                reply: { message in
                    withAnimation(.snappy(duration: 0.22)) {
                        editing = nil
                        replyingTo = message
                    }
                },
                edit: { message in
                    withAnimation(.snappy(duration: 0.22)) {
                        replyingTo = nil
                        editing = message
                    }
                },
                report: { reporting = $0 },
                openPhoto: { message, index in viewing = .init(message: message, index: index) }
            )
        )
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let conversation {
                if conversation.canSend {
                    Composer(conversationId: conversationId, replyingTo: $replyingTo, editing: $editing)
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
        .background(Theme.chatBackground.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                if let conversation {
                    Button { showingInfo = true } label: { ChatTitle(conversation: conversation) }
                        .buttonStyle(PressStyle())
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if let conversation {
                    Button { showingInfo = true } label: { ConversationAvatar(conversation: conversation, size: 34) }
                        .buttonStyle(PressStyle())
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
            ReportSheet(target: .message(id: message.id, conversationId: conversationId, text: message.text ?? message.preview), files: message.files, blockUserId: conversation?.isGroup == true ? nil : message.senderId)
        }
        .fullScreenCover(item: $viewing) { selection in
            PhotoViewer(selection: selection)
        }
        .task(id: conversationId) {
            session.activeConversationId = conversationId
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
            VoicePlayer.shared.stop()
        }
        .onChange(of: conversation == nil) { _, gone in
            if gone { dismiss() }
        }
    }
}

/// What a message can ask of the chat around it.
struct MessageActions {
    var reply: (ChatMessage) -> Void
    var edit: (ChatMessage) -> Void = { _ in }
    var report: (ChatMessage) -> Void
    var openPhoto: (ChatMessage, Int) -> Void
    var jump: (String) -> Void = { _ in }
}

private struct MessageList: View {
    static let end = "end"

    let conversationId: String
    let actions: MessageActions
    @Environment(AppSession.self) private var session
    @State private var atBottom = true
    /// The row held in place while the list grows, above or below it.
    @State private var position: String?
    @State private var keeper = ScrollKeeper()

    var body: some View {
        let conversation = session.conversation(conversationId)
        let thread = session.threads[conversationId]
        let rows = conversation.map { ChatRowModel.build(session.messages(in: conversationId), in: $0, me: session.me, person: session.user) } ?? []
        let typist = session.typists(in: conversationId).first
        let early = thread?.hasMore == true && rows.count > 30 ? rows[30].id : nil
        var actions = actions
        actions.jump = { id in withAnimation(.snappy) { position = id } }
        return ScrollView {
            LazyVStack(spacing: 0) {
                if thread?.loaded == true, thread?.hasMore == true {
                    ProgressView()
                        .padding()
                        .task(id: rows.first?.id) {
                            // Stops by itself when a page arrives. Without network, tries again.
                            while !Task.isCancelled {
                                await session.loadOlder(conversationId) { keeper.hold() }
                                try? await Task.sleep(for: .seconds(2))
                            }
                        }
                } else if thread?.loaded == true {
                    EncryptionNote(group: conversation?.isGroup == true)
                }
                ForEach(rows) { row in
                    MessageRow(row: row, actions: actions).equatable()
                        .onAppear {
                            // Asked for well before the top, so older messages come in out of sight.
                            if row.id == early { Task { await session.loadOlder(conversationId) { keeper.hold() } } }
                        }
                }
                if let typist {
                    TypingRow(person: conversation?.isGroup == true ? session.user(typist) : nil)
                }
                Color.clear.frame(height: 8).id(Self.end)
                    .onAppear { atBottom = true }
                    .onDisappear { atBottom = false }
            }
            .scrollTargetLayout()
            .padding(.horizontal, 10)
            .background { ScrollFinder(keeper: keeper) }
            .animation(.snappy(duration: 0.25), value: typist)
        }
        .scrollPosition(id: $position, anchor: .bottom)
        .defaultScrollAnchor(.bottom)
        .scrollDismissesKeyboard(.interactively)
        .overlay(alignment: .bottomTrailing) {
            if !atBottom, !rows.isEmpty { toEnd(unread: conversation?.unread ?? 0) }
        }
        .animation(.snappy(duration: 0.2), value: atBottom)
        .onChange(of: rows.last?.id) { _, _ in
            // A message of mine, or one arriving while at the end, keeps the end in view.
            if atBottom || rows.last?.mine == true {
                withAnimation(.snappy(duration: 0.28)) { position = Self.end }
                session.markRead(conversationId)
            }
        }
        .onChange(of: typist) { _, now in
            if atBottom, now != nil { withAnimation(.snappy(duration: 0.25)) { position = Self.end } }
        }
        .onChange(of: atBottom) { _, now in
            if now { session.markRead(conversationId) }
        }
    }

    private func toEnd(unread: Int) -> some View {
        Button {
            withAnimation(.snappy) { position = Self.end }
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 16, weight: .semibold))
                .frame(width: 44, height: 44)
                .floating(in: Circle())
                .overlay(alignment: .top) {
                    if unread > 0 {
                        Text("\(unread)").font(.caption.weight(.bold)).foregroundStyle(.white)
                            .contentTransition(.numericText())
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(Theme.brand, in: Capsule())
                            .offset(y: -10)
                    }
                }
        }
        .buttonStyle(PressStyle(scale: 0.9))
        .padding(12)
        .transition(.scale(scale: 0.6).combined(with: .opacity))
        .accessibilityLabel("Ir al final")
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
        VStack(spacing: 0) {
            Text(conversation.name(for: session.me)).font(.system(.headline, design: .rounded)).lineLimit(1)
            if let status {
                Text(status.text)
                    .font(.caption)
                    .foregroundStyle(status.lively ? Color.accentColor : .secondary)
                    .lineLimit(1)
                    .contentTransition(.opacity)
            }
        }
        .animation(.snappy(duration: 0.2), value: status?.text)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Abre la información del chat")
    }
}

struct EncryptionNote: View {
    let group: Bool

    var body: some View {
        VStack(spacing: 10) {
            BrandMark(mine: Theme.brand, theirs: Theme.pink).frame(height: 52)
            Text(group ? "Lo que se dice en este grupo queda entre sus miembros. Está cifrado de extremo a extremo."
                : "Lo que digan aquí queda entre los dos. Está cifrado de extremo a extremo.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 44)
        .padding(.vertical, 24)
    }
}

private struct TypingRow: View {
    /// Who, in a group.
    let person: User?

    var body: some View {
        HStack(alignment: .bottom, spacing: 6) {
            if let person { Avatar(person, size: 30) }
            TypingDots()
                .padding(.horizontal, 14)
                .padding(.vertical, 13)
                .background(Theme.incomingBubble, in: BubbleShape(mine: false, tail: true))
            Spacer()
        }
        .padding(.top, 8)
        .transition(.scale(scale: 0.5, anchor: .bottomLeading).combined(with: .opacity))
    }
}

/// A message with all that is needed to draw it. Equal rows are not drawn again, which is what keeps
/// a long chat still while something else in the app changes.
struct ChatRowModel: Identifiable, Equatable {
    struct Quote: Equatable {
        var rowId: String
        var name: String
        var preview: String
    }

    var message: ChatMessage
    /// Set on the first message of each day.
    var day: String?
    var me: String
    /// First of a run by the same person: gets the name in a group.
    var startsRun: Bool
    /// Last of a run: gets the tail and, in a group, the picture.
    var endsRun: Bool
    /// Who wrote it, only where it is shown: a group, somebody else.
    var sender: User?
    var quote: Quote?
    var receipt: Receipt
    var canReply: Bool

    /// The client id is there from the first moment, so the bubble is the same one before and after
    /// the server gives the message its own id.
    var id: String { message.clientId }
    var mine: Bool { message.senderId == me }

    static func build(_ messages: [ChatMessage], in conversation: Conversation, me: String, person: (String) -> User?, calendar: Calendar = .current) -> [ChatRowModel] {
        var byId: [String: ChatMessage] = [:]
        for message in messages where message.replyTo != nil {
            if let id = message.replyTo { byId[id] = message }
        }
        if !byId.isEmpty {
            let wanted = Set(byId.keys)
            byId = [:]
            for message in messages where wanted.contains(message.id) { byId[message.id] = message }
        }
        let people = Dictionary(conversation.members.map { ($0.id, $0.user) }, uniquingKeysWith: { first, _ in first })
        let others = conversation.members.filter { $0.id != me }
        let readUpTo = others.map { $0.lastReadAt ?? .distantPast }.min()
        let deliveredUpTo = others.map { $0.lastDeliveredAt ?? .distantPast }.min()

        // Looking a day up in the calendar is slow; the start and end of the current one are enough.
        var today: DateInterval?
        var rows: [ChatRowModel] = []
        rows.reserveCapacity(messages.count)
        for message in messages {
            var day: String?
            if today.map({ message.createdAt < $0.start || message.createdAt >= $0.end }) ?? true {
                today = calendar.dateInterval(of: .day, for: message.createdAt)
                day = TimeText.day(message.createdAt, calendar: calendar)
            }
            let previous = rows.last?.message
            let joins = day == nil && previous?.senderId == message.senderId && message.createdAt.timeIntervalSince(previous?.createdAt ?? .distantPast) < 300
            if joins { rows[rows.count - 1].endsRun = false }
            let quote = message.replyTo.flatMap { byId[$0] }.map {
                Quote(rowId: $0.clientId, name: $0.senderId == me ? "Tú" : ((people[$0.senderId] ?? person($0.senderId))?.name ?? ""), preview: $0.preview)
            }
            let theirs = conversation.isGroup && message.senderId != me
            rows.append(ChatRowModel(
                message: message, day: day, me: me, startsRun: !joins, endsRun: true,
                sender: theirs ? (people[message.senderId] ?? person(message.senderId) ?? User(id: message.senderId, username: "", displayName: "Cuenta eliminada")) : nil,
                quote: quote, receipt: Receipt(message, readUpTo: readUpTo, deliveredUpTo: deliveredUpTo), canReply: conversation.canSend
            ))
        }
        return rows
    }
}
