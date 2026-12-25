import ConnectifyCore
import SwiftUI

/// A round picture: the person's photo, or their initials on their colour.
struct Avatar: View {
    enum Subject: Equatable {
        case user(User)
        case group(title: String, emoji: String?, id: String)
    }

    let subject: Subject
    var size: CGFloat = 44
    var online = false
    @Environment(AppSession.self) private var session
    /// With the id it belongs to, so that a reused row never shows somebody else's face.
    @State private var loaded: (id: String, image: UIImage)?

    init(_ user: User, size: CGFloat = 44, online: Bool = false) {
        subject = .user(user)
        self.size = size
        self.online = online
    }

    init(group title: String, emoji: String?, id: String, size: CGFloat = 44) {
        subject = .group(title: title, emoji: emoji, id: id)
        self.size = size
    }

    private var avatarId: String? {
        if case .user(let user) = subject { return user.avatarId }
        return nil
    }

    private var image: UIImage? {
        guard let avatarId else { return nil }
        return Pictures.shared.ready("avatar.\(avatarId)") ?? (loaded?.id == avatarId ? loaded?.image : nil)
    }

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                placeholder
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(alignment: .bottomTrailing) {
            if online {
                Circle()
                    .fill(.green)
                    .frame(width: size * 0.26, height: size * 0.26)
                    .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 2))
            }
        }
        .task(id: avatarId) {
            guard let avatarId, image == nil, let data = await session.avatar(avatarId),
                  let decoded = await Pictures.decode(data, maxPixels: 400) else { return }
            Pictures.shared.keep(decoded, as: "avatar.\(avatarId)")
            loaded = (avatarId, decoded)
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder private var placeholder: some View {
        switch subject {
        case .user(let user):
            Theme.color(for: user).overlay(initials(user.name))
        case .group(let title, let emoji, let id):
            Theme.color(seed: id).overlay {
                if let emoji, !emoji.isEmpty {
                    Text(emoji).font(.system(size: size * 0.5))
                } else {
                    initials(title)
                }
            }
        }
    }

    private func initials(_ name: String) -> some View {
        let words = name.split(separator: " ").prefix(2)
        let letters = words.compactMap(\.first).map(String.init).joined().uppercased()
        return Text(letters.isEmpty ? "?" : letters)
            .font(.system(size: size * 0.4, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
    }
}

/// The picture of a chat: the other person, or the group.
struct ConversationAvatar: View {
    let conversation: Conversation
    var size: CGFloat = 54
    @Environment(AppSession.self) private var session

    var body: some View {
        if let peer = conversation.peer(of: session.me) {
            Avatar(peer.user, size: size, online: session.isOnline(peer.id))
        } else if conversation.isGroup {
            Avatar(group: conversation.title ?? "Grupo", emoji: conversation.avatarEmoji, id: conversation.id, size: size)
        } else {
            Avatar(User(id: conversation.id, username: "", displayName: "?"), size: size)
        }
    }
}
