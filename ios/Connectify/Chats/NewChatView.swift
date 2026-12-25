import ConnectifyCore
import SwiftUI

/// Pick a contact to write to, or start a group.
struct NewChatView: View {
    let onOpen: (Conversation) -> Void
    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    private var friends: [Friend] {
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return session.contacts.friends }
        return session.contacts.friends.filter { $0.user.name.lowercased().contains(query) || $0.user.username.contains(query) }
    }

    var body: some View {
        NavigationStack {
            List {
                if search.isEmpty {
                    NavigationLink {
                        GroupEditorView { chat in
                            dismiss()
                            onOpen(chat)
                        }
                    } label: {
                        Label("Nuevo grupo", systemImage: "person.3")
                    }
                    .disabled(session.contacts.friends.isEmpty)
                }
                Section(session.contacts.friends.isEmpty ? "" : "Contactos") {
                    ForEach(friends) { friend in
                        Button {
                            Task {
                                await session.attempt {
                                    let chat = try await session.openDirect(with: friend.id)
                                    dismiss()
                                    onOpen(chat)
                                }
                            }
                        } label: {
                            PersonRow(user: friend.user)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .overlay {
                if session.contacts.friends.isEmpty {
                    ContentUnavailableView("Aún no tienes contactos", systemImage: "person.crop.circle.badge.plus", description: Text("Añádelos desde la pestaña Contactos, con su usuario o su PIN."))
                }
            }
            .searchable(text: $search, prompt: "Buscar contactos")
            .navigationTitle("Nuevo chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { dismiss() } }
            }
        }
    }
}

struct PersonRow: View {
    let user: User
    var detail: String?
    @Environment(AppSession.self) private var session

    var body: some View {
        HStack(spacing: 12) {
            Avatar(user, size: 44, online: session.isOnline(user.id))
            VStack(alignment: .leading, spacing: 1) {
                Text(user.name).font(.system(.body, design: .rounded).weight(.semibold)).lineLimit(1)
                Text(detail ?? user.handle).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }
}

/// Name, emoji and members of a new group.
struct GroupEditorView: View {
    let onCreate: (Conversation) -> Void
    @Environment(AppSession.self) private var session
    @State private var title = ""
    @State private var emoji = ""
    @State private var chosen: Set<String> = []

    var body: some View {
        Form {
            Section("Grupo") {
                TextField("Nombre del grupo", text: $title)
                TextField("Emoji (opcional)", text: $emoji)
                    .onChange(of: emoji) { _, value in
                        if value.count > 1 { emoji = String(value.suffix(1)) }
                    }
            }
            Section("Miembros (\(chosen.count))") {
                ForEach(session.contacts.friends) { friend in
                    Button {
                        if chosen.contains(friend.id) { chosen.remove(friend.id) } else if chosen.count < 49 { chosen.insert(friend.id) }
                    } label: {
                        HStack {
                            PersonRow(user: friend.user)
                            Image(systemName: chosen.contains(friend.id) ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .contentTransition(.symbolEffect(.replace))
                                .foregroundStyle(chosen.contains(friend.id) ? Color.accentColor : .secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .navigationTitle("Nuevo grupo")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                BusyButton {
                    await session.attempt {
                        let members = session.contacts.friends.filter { chosen.contains($0.id) }.map(\.user)
                        let chat = try await session.createGroup(title: title.trimmingCharacters(in: .whitespaces), emoji: emoji.isEmpty ? nil : emoji, members: members)
                        onCreate(chat)
                    }
                } label: {
                    Text("Crear")
                }
                .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty || chosen.isEmpty)
            }
        }
    }
}
