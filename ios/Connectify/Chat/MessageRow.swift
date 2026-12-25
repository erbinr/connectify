import ConnectifyCore
import SwiftUI

struct MessageRow: View {
    static let quickReactions = ["❤️", "👍", "😂", "😮", "😢", "🙏"]

    let row: ChatRowModel
    let conversation: Conversation
    let quoted: ChatMessage?
    let onReply: () -> Void
    let onReport: () -> Void
    let onOpenPhoto: (Int) -> Void
    let onJump: (String) -> Void
    @Environment(AppSession.self) private var session
    @State private var drag: CGFloat = 0

    private var message: ChatMessage { row.message }
    private var sender: User? { conversation.member(message.senderId)?.user ?? session.user(message.senderId) }
    private var showsSender: Bool { conversation.isGroup && !row.mine }
    private var sent: Bool { message.delivery == .sent }

    var body: some View {
        HStack(alignment: .bottom, spacing: 6) {
            if row.mine { Spacer(minLength: 48) }
            if showsSender {
                if row.endsRun, let sender {
                    Avatar(sender, size: 30)
                } else {
                    Color.clear.frame(width: 30, height: 1)
                }
            }
            VStack(alignment: row.mine ? .trailing : .leading, spacing: 2) {
                bubble
                    .contextMenu { menu }
                if !message.reactions.isEmpty { reactions }
                if case .failed(let reason) = message.delivery {
                    HStack(spacing: 10) {
                        Text(reason).foregroundStyle(.red)
                        Button("Reintentar") { session.retry(message.clientId) }
                        Button("Descartar", role: .destructive) { session.discard(message.clientId) }
                    }
                    .font(.caption)
                }
            }
            if !row.mine { Spacer(minLength: 48) }
        }
        .padding(.top, row.startsRun ? 8 : 2)
        .offset(x: drag)
        .overlay(alignment: .leading) {
            if drag > 8 {
                Image(systemName: "arrowshape.turn.up.left.fill")
                    .foregroundStyle(.secondary)
                    .opacity(Double(min(1, drag / 56)))
                    .padding(.leading, 4)
            }
        }
        .gesture(swipeToReply)
        .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity), removal: .opacity))
    }

    // MARK: Bubble

    private var bubble: some View {
        VStack(alignment: .leading, spacing: 4) {
            if showsSender, row.startsRun, let sender {
                Text(sender.name)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.color(for: sender))
            }
            if let quoted { quote(quoted) }
            content
        }
        .padding(.horizontal, isPhotoOnly ? 3 : 11)
        .padding(.vertical, isPhotoOnly ? 3 : 7)
        .background(row.mine ? Theme.outgoingBubble : Theme.incomingBubble)
        .clipShape(BubbleShape(mine: row.mine, tail: row.endsRun))
        .opacity(sent ? 1 : 0.75)
        .task(id: message.ephemeral && !row.mine && sent && !message.isGone) {
            // A disappearing message stays ten seconds on screen once it is seen.
            guard message.ephemeral, !row.mine, sent, !message.isGone else { return }
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled { await session.expire(message) }
        }
    }

    private var isPhotoOnly: Bool {
        if case .photos(_, let caption) = message.body { return (caption ?? "").isEmpty && quoted == nil && !(showsSender && row.startsRun) }
        return false
    }

    @ViewBuilder private var content: some View {
        switch message.body {
        case .text(let text):
            textWithMeta(text)
        case .photos(let items, let caption):
            PhotoGrid(items: items, onOpen: onOpenPhoto)
                .overlay(alignment: .bottomTrailing) {
                    if (caption ?? "").isEmpty { meta.padding(.horizontal, 7).padding(.vertical, 3).background(.black.opacity(0.45), in: Capsule()).environment(\.colorScheme, .dark).padding(6) }
                }
            if let caption, !caption.isEmpty { textWithMeta(caption) }
        case .voice(let item):
            HStack(alignment: .bottom, spacing: 8) {
                VoiceBubble(item: item, tint: .accentColor)
                meta
            }
        case .unsent:
            placeholder("Mensaje eliminado", icon: "nosign")
        case .expired:
            placeholder("Mensaje visto", icon: "eye.slash")
        case .locked:
            placeholder("No se puede abrir en este teléfono", icon: "lock")
        }
    }

    /// The text with the time tucked at the end of its last line.
    private func textWithMeta(_ text: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .lastTextBaseline, spacing: 8) {
                Text(linked(text)).fixedSize(horizontal: false, vertical: true)
                meta
            }
            VStack(alignment: .trailing, spacing: 2) {
                Text(linked(text)).frame(maxWidth: .infinity, alignment: .leading)
                meta
            }
        }
        .tint(row.mine ? .primary : .accentColor)
    }

    private func linked(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return result }
        for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let url = match.url, let range = Range(match.range, in: text),
                  let lower = AttributedString.Index(range.lowerBound, within: result), let upper = AttributedString.Index(range.upperBound, within: result) else { continue }
            result[lower..<upper].link = url
            result[lower..<upper].underlineStyle = .single
        }
        return result
    }

    private func placeholder(_ text: String, icon: String) -> some View {
        HStack(spacing: 8) {
            Label(text, systemImage: icon).font(.subheadline.italic()).foregroundStyle(.secondary)
            meta
        }
    }

    private var meta: some View {
        HStack(spacing: 3) {
            if message.ephemeral, !message.isGone {
                Image(systemName: "timer").accessibilityLabel("Desaparece al verse")
            }
            Text(TimeText.clock(message.createdAt))
            if row.mine, !message.isGone { Ticks(message: message, conversation: conversation) }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .fixedSize()
    }

    private func quote(_ quoted: ChatMessage) -> some View {
        Button { onJump(quoted.id) } label: {
            HStack(spacing: 8) {
                Capsule().fill(Color.accentColor).frame(width: 3)
                VStack(alignment: .leading, spacing: 1) {
                    Text(quoted.senderId == session.me ? "Tú" : (session.user(quoted.senderId)?.name ?? ""))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    Text(quoted.preview).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(.plain)
    }

    private var reactions: some View {
        let groups = Dictionary(grouping: message.reactions, by: \.emoji).sorted { $0.value.count == $1.value.count ? $0.key < $1.key : $0.value.count > $1.value.count }
        return HStack(spacing: 4) {
            ForEach(groups, id: \.key) { emoji, people in
                let mine = people.contains { $0.userId == session.me }
                Button {
                    Task { await session.react(mine ? nil : emoji, to: message) }
                } label: {
                    HStack(spacing: 3) {
                        Text(emoji)
                        if people.count > 1 { Text("\(people.count)").font(.caption2.weight(.semibold)) }
                    }
                    .font(.footnote)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(mine ? Color.accentColor.opacity(0.22) : Color(.tertiarySystemFill), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(emoji), \(people.count)")
            }
        }
        .transition(.scale.combined(with: .opacity))
    }

    // MARK: Actions

    @ViewBuilder private var menu: some View {
        if sent, !message.isGone, message.body != .locked {
            ControlGroup {
                ForEach(Self.quickReactions, id: \.self) { emoji in
                    Button(emoji) {
                        let mine = message.reactions.contains { $0.userId == session.me && $0.emoji == emoji }
                        Task { await session.react(mine ? nil : emoji, to: message) }
                    }
                }
            }
            .controlGroupStyle(.compactMenu)
            if conversation.canSend {
                Button { onReply() } label: { Label("Responder", systemImage: "arrowshape.turn.up.left") }
            }
            if let text = message.text, !text.isEmpty {
                Button { UIPasteboard.general.string = text } label: { Label("Copiar", systemImage: "doc.on.doc") }
            }
        }
        if sent {
            if row.mine, !message.isGone {
                Button(role: .destructive) { Task { await session.unsend(message) } } label: { Label("Eliminar para todos", systemImage: "trash") }
            }
            Button(role: .destructive) { Task { await session.hide(message) } } label: { Label("Eliminar para mí", systemImage: "trash.slash") }
            if !row.mine, !message.isGone {
                Button(role: .destructive) { onReport() } label: { Label("Denunciar", systemImage: "exclamationmark.bubble") }
            }
        }
    }

    private var swipeToReply: some Gesture {
        DragGesture(minimumDistance: 24, coordinateSpace: .local)
            .onChanged { value in
                guard sent, conversation.canSend, !message.isGone, value.translation.width > 0, abs(value.translation.height) < 30 else { return }
                drag = min(72, value.translation.width * 0.6)
            }
            .onEnded { _ in
                if drag > 48 {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    onReply()
                }
                withAnimation(.snappy(duration: 0.2)) { drag = 0 }
            }
    }
}

/// Rounded on every corner, except a tighter one where the tail of a run would be.
struct BubbleShape: Shape {
    let mine: Bool
    let tail: Bool

    func path(in rect: CGRect) -> Path {
        let big: CGFloat = 18
        let small: CGFloat = tail ? 5 : 18
        let radii = RectangleCornerRadii(
            topLeading: big, bottomLeading: mine ? big : small, bottomTrailing: mine ? small : big, topTrailing: big
        )
        return UnevenRoundedRectangle(cornerRadii: radii, style: .continuous).path(in: rect)
    }
}

/// One photo large; several in a grid of two columns.
struct PhotoGrid: View {
    let items: [Payload.Media]
    let onOpen: (Int) -> Void

    var body: some View {
        if items.count == 1, let item = items.first {
            let ratio = CGFloat(item.width ?? 4) / CGFloat(max(item.height ?? 3, 1))
            let width: CGFloat = 250
            let height = min(340, max(140, width / max(ratio, 0.1)))
            cell(item, index: 0).frame(width: width, height: height).clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        } else {
            let columns = [GridItem(.fixed(124), spacing: 2), GridItem(.fixed(124), spacing: 2)]
            LazyVGrid(columns: columns, spacing: 2) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    cell(item, index: index).frame(width: 124, height: 124).clipped()
                }
            }
            .frame(width: 250)
            .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        }
    }

    private func cell(_ item: Payload.Media, index: Int) -> some View {
        Button { onOpen(index) } label: {
            Color.clear.overlay(MediaImage(item: item)).clipped().contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Foto \(index + 1)")
    }
}
