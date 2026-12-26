import ConnectifyCore
import SwiftUI

struct MessageRow: View, Equatable {
    static let quickReactions = ["❤️", "👍", "😂", "😮", "😢", "🙏"]

    let row: ChatRowModel
    let actions: MessageActions
    @Environment(AppSession.self) private var session
    @State private var drag: CGFloat = 0
    @State private var armed = false

    nonisolated static func == (a: MessageRow, b: MessageRow) -> Bool { a.row == b.row }

    private var message: ChatMessage { row.message }
    private var sent: Bool { message.delivery == .sent }
    private var ink: Color { row.mine ? .white : .primary }
    private var softInk: Color { row.mine ? .white.opacity(0.75) : .secondary }

    var body: some View {
        VStack(spacing: 0) {
            if let day = row.day {
                Text(day)
                    .font(.system(.caption, design: .rounded).weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.top, 18)
                    .padding(.bottom, 6)
            }
            line
        }
    }

    private var line: some View {
        HStack(alignment: .bottom, spacing: 6) {
            if row.mine { Spacer(minLength: 52) }
            if let sender = row.sender {
                if row.endsRun {
                    Avatar(sender, size: 30)
                } else {
                    Color.clear.frame(width: 30, height: 1)
                }
            }
            VStack(alignment: row.mine ? .trailing : .leading, spacing: 0) {
                bubble
                    .contentShape(.contextMenuPreview, BubbleShape(mine: row.mine, tail: row.endsRun))
                    .contextMenu { menu }
                if !message.reactions.isEmpty { reactions }
                if case .failed(let reason) = message.delivery { failure(reason) }
            }
            if !row.mine { Spacer(minLength: 52) }
        }
        .padding(.top, row.startsRun ? 9 : 2)
        .offset(x: drag)
        .background(alignment: .leading) {
            Image(systemName: "arrowshape.turn.up.left.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(armed ? Color.accentColor : .secondary)
                .scaleEffect(armed ? 1.15 : 0.5 + min(0.5, drag / 100))
                .opacity(Double(min(1, drag / 40)))
                .padding(.leading, 6)
        }
        .simultaneousGesture(swipeToReply)
        .transition(.asymmetric(
            insertion: .scale(scale: 0.7, anchor: row.mine ? .bottomTrailing : .bottomLeading).combined(with: .opacity),
            removal: .scale(scale: 0.8).combined(with: .opacity)
        ))
    }

    // MARK: Bubble

    private var bubble: some View {
        VStack(alignment: .leading, spacing: 4) {
            if row.startsRun, let sender = row.sender {
                Text(sender.name)
                    .font(.system(.footnote, design: .rounded).weight(.bold))
                    .foregroundStyle(Theme.color(for: sender))
            }
            if let quote = row.quote { quoted(quote) }
            content
        }
        .foregroundStyle(ink)
        .padding(.horizontal, isPhotoOnly ? 3 : 12)
        .padding(.vertical, isPhotoOnly ? 3 : 8)
        .background(row.mine ? Theme.outgoingBubble : Theme.incomingBubble)
        .clipShape(BubbleShape(mine: row.mine, tail: row.endsRun))
        .task(id: message.ephemeral && !row.mine && sent && !message.isGone) {
            // A disappearing message stays ten seconds on screen once it is seen.
            guard message.ephemeral, !row.mine, sent, !message.isGone else { return }
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled { await session.expire(message) }
        }
    }

    private var isPhotoOnly: Bool {
        if case .photos(_, let caption) = message.body { return (caption ?? "").isEmpty && row.quote == nil && !(row.sender != nil && row.startsRun) }
        return false
    }

    @ViewBuilder private var content: some View {
        switch message.body {
        case .text(let text):
            if MessageText.isOnlyEmoji(text) {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(text).font(.system(size: 44))
                    meta
                }
            } else {
                textWithMeta(text)
            }
        case .photos(let items, let caption):
            PhotoGrid(items: items) { actions.openPhoto(message, $0) }
                .overlay(alignment: .bottomTrailing) {
                    if (caption ?? "").isEmpty {
                        meta(.white).padding(.horizontal, 8).padding(.vertical, 4).background(.black.opacity(0.45), in: Capsule()).padding(7)
                    }
                }
            if let caption, !caption.isEmpty { textWithMeta(caption) }
        case .voice(let item):
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .bottom, spacing: 8) {
                    VoiceBubble(item: item, tint: row.mine ? .white : .accentColor, icon: row.mine ? Theme.outgoingBubble : .white)
                    meta
                }
                TranscriptLine(item: item)
            }
            // Covers the notes that arrived while the app was closed.
            .task(id: item.id) {
                if !row.mine { Transcripts.shared.consider(item, in: row.message.conversationId, session: session) }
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
        let shown = Text(MessageText.linked(text))
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .lastTextBaseline, spacing: 8) {
                shown
                meta
            }
            VStack(alignment: .trailing, spacing: 2) {
                shown.frame(maxWidth: .infinity, alignment: .leading)
                meta
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .tint(row.mine ? .white : .accentColor)
    }

    private func placeholder(_ text: String, icon: String) -> some View {
        HStack(spacing: 8) {
            Label(text, systemImage: icon).font(.subheadline.italic()).foregroundStyle(softInk)
            meta
        }
    }

    private var meta: some View { meta(softInk) }

    private func meta(_ color: Color) -> some View {
        HStack(spacing: 3) {
            if message.ephemeral, !message.isGone {
                Image(systemName: "timer").accessibilityLabel("Desaparece al verse")
            }
            if message.editedAt != nil, !message.isGone { Text("editado") }
            Text(TimeText.clock(message.createdAt))
            if row.mine, !message.isGone { Ticks(receipt: row.receipt, color: color, readColor: .white) }
        }
        .font(.caption2)
        .foregroundStyle(color)
        .fixedSize()
    }

    private func quoted(_ quote: ChatRowModel.Quote) -> some View {
        Button { actions.jump(quote.rowId) } label: {
            HStack(spacing: 8) {
                Capsule().fill(row.mine ? Color.white : .accentColor).frame(width: 3)
                VStack(alignment: .leading, spacing: 1) {
                    Text(quote.name)
                        .font(.system(.caption, design: .rounded).weight(.bold))
                        .foregroundStyle(row.mine ? Color.white : .accentColor)
                    Text(quote.preview).font(.caption).foregroundStyle(softInk).lineLimit(1)
                }
            }
            .padding(.trailing, 4)
            .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(PressStyle())
    }

    /// Resting on the edge of the bubble they belong to.
    private var reactions: some View {
        let groups = Dictionary(grouping: message.reactions, by: \.emoji).sorted { $0.value.count == $1.value.count ? $0.key < $1.key : $0.value.count > $1.value.count }
        return HStack(spacing: 4) {
            ForEach(groups, id: \.key) { emoji, people in
                let mine = people.contains { $0.userId == row.me }
                Button {
                    react(mine ? nil : emoji)
                } label: {
                    HStack(spacing: 3) {
                        Text(emoji)
                        if people.count > 1 { Text("\(people.count)").font(.caption2.weight(.bold)).contentTransition(.numericText()) }
                    }
                    .font(.subheadline)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(mine ? Theme.pinkSurface : Theme.incomingBubble, in: Capsule())
                    .overlay(Capsule().strokeBorder(Theme.chatBackground, lineWidth: 2))
                }
                .buttonStyle(PressStyle(scale: 0.85))
                .transition(.scale(scale: 0.2).combined(with: .opacity))
                .accessibilityLabel("\(emoji), \(people.count)")
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, -7)
        .transition(.scale(scale: 0.2, anchor: row.mine ? .topTrailing : .topLeading).combined(with: .opacity))
    }

    private func failure(_ reason: String) -> some View {
        VStack(alignment: .trailing, spacing: 4) {
            Label(reason, systemImage: "exclamationmark.circle.fill").foregroundStyle(.red)
            HStack(spacing: 16) {
                Button("Descartar", role: .destructive) { withAnimation(.snappy(duration: 0.22)) { session.discard(message.clientId) } }
                Button("Reintentar") { session.retry(message.clientId) }.fontWeight(.semibold)
            }
        }
        .font(.caption)
        .padding(.top, 4)
    }

    // MARK: Actions

    private func react(_ emoji: String?) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        Task { await session.react(emoji, to: message) }
    }

    @ViewBuilder private var menu: some View {
        if sent, !message.isGone, message.body != .locked {
            ControlGroup {
                ForEach(Self.quickReactions, id: \.self) { emoji in
                    Button(emoji) {
                        let mine = message.reactions.contains { $0.userId == row.me && $0.emoji == emoji }
                        react(mine ? nil : emoji)
                    }
                }
            }
            .controlGroupStyle(.palette)
            // A palette stays open by itself after a tap.
            .menuActionDismissBehavior(.enabled)
            if row.canReply {
                Button { actions.reply(message) } label: { Label("Responder", systemImage: "arrowshape.turn.up.left") }
            }
            if let text = message.text, !text.isEmpty {
                Button { UIPasteboard.general.string = text } label: { Label("Copiar", systemImage: "doc.on.doc") }
            }
            // Only my own text, in a 1 to 1 chat, during its first fifteen minutes.
            if session.canEdit(message) {
                Button { actions.edit(message) } label: { Label("Editar", systemImage: "pencil") }
            }
        }
        if message.delivery == .sending {
            Button(role: .destructive) { withAnimation(.snappy(duration: 0.22)) { session.discard(message.clientId) } } label: { Label("No enviar", systemImage: "xmark.circle") }
        }
        if sent {
            if row.mine, !message.isGone {
                Button(role: .destructive) { Task { await session.unsend(message) } } label: { Label("Eliminar para todos", systemImage: "trash") }
            }
            Button(role: .destructive) { Task { await session.hide(message) } } label: { Label("Eliminar para mí", systemImage: "trash.slash") }
            if !row.mine, !message.isGone {
                Button(role: .destructive) { actions.report(message) } label: { Label("Denunciar", systemImage: "exclamationmark.bubble") }
            }
        }
    }

    /// Alongside the scroll, never instead of it: it only wakes up when the finger goes sideways.
    private var swipeToReply: some Gesture {
        DragGesture(minimumDistance: 20, coordinateSpace: .global)
            .onChanged { value in
                guard sent, row.canReply, !message.isGone else { return }
                if drag == 0, value.translation.width < abs(value.translation.height) * 2 { return }
                drag = max(0, min(76, (value.translation.width - 20) * 0.7))
                let now = drag > 46
                if now != armed {
                    if now { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
                    withAnimation(.snappy(duration: 0.15)) { armed = now }
                }
            }
            .onEnded { _ in
                if armed { actions.reply(message) }
                armed = false
                withAnimation(.snappy(duration: 0.25)) { drag = 0 }
            }
    }
}

/// How a text is shown. Looking for links in the same text again and again is wasted scrolling time.
@MainActor
enum MessageText {
    private final class Box { let value: AttributedString; init(_ value: AttributedString) { self.value = value } }
    private static let cache = NSCache<NSString, Box>()
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    static func linked(_ text: String) -> AttributedString {
        // Every link has a dot or a colon.
        guard text.contains(where: { $0 == "." || $0 == ":" }) else { return AttributedString(text) }
        if let ready = cache.object(forKey: text as NSString) { return ready.value }
        var result = AttributedString(text)
        for match in detector?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? [] {
            guard let url = match.url, let range = Range(match.range, in: text),
                  let lower = AttributedString.Index(range.lowerBound, within: result), let upper = AttributedString.Index(range.upperBound, within: result) else { continue }
            result[lower..<upper].link = url
            result[lower..<upper].underlineStyle = .single
        }
        cache.setObject(Box(result), forKey: text as NSString)
        return result
    }

    static func isOnlyEmoji(_ text: String) -> Bool {
        (1...3).contains(text.count) && text.allSatisfy { character in
            guard let first = character.unicodeScalars.first else { return false }
            return first.properties.isEmojiPresentation || (first.properties.isEmoji && character.unicodeScalars.count > 1 && !first.isASCII)
        }
    }
}

/// Rounded on every corner, except a tighter one where the tail of a run would be.
struct BubbleShape: Shape {
    let mine: Bool
    let tail: Bool

    func path(in rect: CGRect) -> Path {
        let big: CGFloat = 20
        let small: CGFloat = tail ? 5 : 20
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
        // By place and not by id: the id changes once the photo is uploaded, and the picture must not blink.
        if items.count == 1, let item = items.first {
            let ratio = CGFloat(item.width ?? 4) / CGFloat(max(item.height ?? 3, 1))
            let width: CGFloat = 256
            let height = min(340, max(140, width / max(ratio, 0.1)))
            cell(item, index: 0).frame(width: width, height: height).clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
        } else {
            Grid(horizontalSpacing: 2, verticalSpacing: 2) {
                ForEach(0..<(items.count + 1) / 2, id: \.self) { line in
                    GridRow {
                        let left = line * 2
                        if left + 1 < items.count {
                            cell(items[left], index: left).frame(width: 127, height: 127)
                            cell(items[left + 1], index: left + 1).frame(width: 127, height: 127)
                        } else {
                            cell(items[left], index: left).frame(width: 256, height: 127).gridCellColumns(2)
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
        }
    }

    private func cell(_ item: Payload.Media, index: Int) -> some View {
        Button { onOpen(index) } label: {
            Color.clear.overlay(MediaImage(item: item)).clipped().contentShape(Rectangle())
        }
        .buttonStyle(PressStyle(scale: 0.98))
        .accessibilityLabel("Foto \(index + 1)")
    }
}
