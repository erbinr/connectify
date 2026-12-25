import ConnectifyCore
import SwiftUI

/// A person: who they are and what can be done with them.
struct ContactProfileView: View {
    let user: User
    /// Set when opened from a chat, so "message" just closes the sheet.
    let conversationId: String?
    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var reporting = false
    @State private var confirmingBlock = false
    @State private var confirmingRemove = false

    private var current: User { session.user(user.id) ?? user }
    private var friend: Friend? { session.friend(user.id) }
    private var chat: Conversation? {
        conversationId.flatMap(session.conversation) ?? session.conversations.first { $0.kind == .direct && $0.member(user.id) != nil }
    }
    private var incoming: Bool { session.contacts.incoming.contains { $0.id == user.id } }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(spacing: 8) {
                        Avatar(current, size: 104, online: session.isOnline(current.id))
                        Text(current.name).font(.title2.weight(.bold))
                        Text(current.handle).foregroundStyle(.secondary)
                        if let seen = TimeText.lastSeen(online: session.isOnline(current.id), at: session.presence[current.id]?.lastSeenAt ?? current.lastSeenAt) {
                            Text(seen).font(.footnote).foregroundStyle(session.isOnline(current.id) ? Color.accentColor : .secondary)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }
                if !current.bio.isEmpty {
                    Section("Información") { Text(current.bio) }
                }
                if session.keyChanges[current.id] != nil {
                    Section {
                        Label("Su clave de cifrado cambió hace poco. Suele pasar al estrenar teléfono. Si te extraña, confírmalo por otro medio.", systemImage: "key.viewfinder")
                            .font(.footnote)
                    }
                }
                if incoming {
                    Section {
                        Button("Aceptar solicitud") { Task { await session.respond(to: current.id, accept: true) } }
                        Button("Rechazar", role: .destructive) {
                            Task { await session.respond(to: current.id, accept: false) }
                            dismiss()
                        }
                    }
                }
                if let friend {
                    Section {
                        Button {
                            if conversationId != nil {
                                dismiss()
                            } else {
                                Task {
                                    await session.attempt {
                                        let opened = try await session.openDirect(with: current.id)
                                        session.conversationToOpen = opened.id
                                        dismiss()
                                    }
                                }
                            }
                        } label: { Label("Enviar mensaje", systemImage: "bubble.left") }
                        Toggle(isOn: Binding(get: { friend.favorite }, set: { on in Task { await session.setFavorite(current.id, on) } })) {
                            Label("Favorito", systemImage: "star")
                        }
                        if let chat {
                            Toggle(isOn: Binding(get: { chat.isMuted() }, set: { on in Task { await session.setMute(chat.id, on ? .forever : .off) } })) {
                                Label("Silenciar", systemImage: "bell.slash")
                            }
                        }
                    }
                }
                Section {
                    if friend != nil {
                        Button(role: .destructive) { confirmingRemove = true } label: { Label("Eliminar contacto", systemImage: "person.badge.minus") }
                    }
                    Button(role: .destructive) { confirmingBlock = true } label: { Label("Bloquear", systemImage: "hand.raised") }
                    Button(role: .destructive) { reporting = true } label: { Label("Denunciar", systemImage: "exclamationmark.bubble") }
                } footer: {
                    Text("Al bloquear, no podrá escribirte ni volver a enviarte solicitudes. No se le avisa.")
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cerrar") { dismiss() } } }
            .sheet(isPresented: $reporting) { ReportSheet(target: .user(id: current.id), blockUserId: current.id) }
            .confirmationDialog("¿Bloquear a \(current.name)?", isPresented: $confirmingBlock, titleVisibility: .visible) {
                Button("Bloquear", role: .destructive) {
                    Task {
                        if await session.block(current.id) { session.notice = "\(current.name) está bloqueado." }
                    }
                    dismiss()
                }
                Button("Cancelar", role: .cancel) {}
            } message: {
                Text("Dejará de ser tu contacto. Puedes desbloquearlo en Ajustes, Privacidad.")
            }
            .confirmationDialog("¿Eliminar a \(current.name) de tus contactos?", isPresented: $confirmingRemove, titleVisibility: .visible) {
                Button("Eliminar contacto", role: .destructive) {
                    Task { await session.removeContact(current.id) }
                    dismiss()
                }
                Button("Cancelar", role: .cancel) {}
            }
        }
    }
}

/// A group: its name, its members and what each one can do.
struct GroupInfoView: View {
    let conversationId: String
    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var emoji = ""
    @State private var adding = false
    @State private var reporting = false
    @State private var confirmingLeave = false
    @State private var profile: User?

    private var chat: Conversation? { session.conversation(conversationId) }
    private var iAmOwner: Bool { chat?.member(session.me)?.isOwner == true }

    var body: some View {
        NavigationStack {
            List {
                if let chat {
                    Section {
                        VStack(spacing: 8) {
                            Avatar(group: chat.title ?? "Grupo", emoji: chat.avatarEmoji, id: chat.id, size: 96)
                            Text(chat.title ?? "Grupo").font(.title2.weight(.bold))
                            Text("\(chat.members.count) miembros").foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
                    }
                    if iAmOwner {
                        Section("Nombre y emoji") {
                            TextField("Nombre del grupo", text: $title)
                            TextField("Emoji", text: $emoji)
                                .onChange(of: emoji) { _, value in
                                    if value.count > 1 { emoji = String(value.suffix(1)) }
                                }
                            BusyButton {
                                await session.attempt { try await session.renameGroup(chat.id, title: title.trimmingCharacters(in: .whitespaces), emoji: emoji.isEmpty ? nil : emoji) }
                            } label: { Text("Guardar") }
                            .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty || (title == chat.title && emoji == (chat.avatarEmoji ?? "")))
                        }
                    }
                    Section {
                        Toggle(isOn: Binding(get: { chat.isMuted() }, set: { on in Task { await session.setMute(chat.id, on ? .forever : .off) } })) {
                            Label("Silenciar", systemImage: "bell.slash")
                        }
                    }
                    Section("Miembros") {
                        if chat.members.count < 50 {
                            Button { adding = true } label: { Label("Añadir miembros", systemImage: "person.badge.plus") }
                        }
                        ForEach(chat.members) { member in
                            Button {
                                if member.id != session.me { profile = member.user }
                            } label: {
                                PersonRow(user: member.user, detail: member.id == session.me ? "Tú" : (member.isOwner ? "Creó el grupo" : nil))
                            }
                            .buttonStyle(.plain)
                            .swipeActions {
                                if iAmOwner, member.id != session.me {
                                    Button("Expulsar", role: .destructive) {
                                        Task { await session.attempt { try await session.removeMember(member.id, from: chat.id) } }
                                    }
                                }
                            }
                        }
                    }
                    Section {
                        Button(role: .destructive) { reporting = true } label: { Label("Denunciar grupo", systemImage: "exclamationmark.bubble") }
                        Button(role: .destructive) { confirmingLeave = true } label: { Label("Salir del grupo", systemImage: "rectangle.portrait.and.arrow.right") }
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cerrar") { dismiss() } } }
            .onAppear {
                title = chat?.title ?? ""
                emoji = chat?.avatarEmoji ?? ""
            }
            .sheet(isPresented: $adding) { AddMembersView(conversationId: conversationId) }
            .sheet(isPresented: $reporting) { ReportSheet(target: .group(conversationId: conversationId)) }
            .sheet(item: $profile) { ContactProfileView(user: $0, conversationId: nil) }
            .confirmationDialog("¿Salir de este grupo?", isPresented: $confirmingLeave, titleVisibility: .visible) {
                Button("Salir del grupo", role: .destructive) {
                    Task { await session.attempt { try await session.leaveGroup(conversationId) } }
                    dismiss()
                }
                Button("Cancelar", role: .cancel) {}
            } message: {
                Text("Dejarás de recibir sus mensajes. Los nuevos se cifran con una clave que ya no tendrás.")
            }
        }
    }
}

struct AddMembersView: View {
    let conversationId: String
    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: Set<String> = []

    private var candidates: [Friend] {
        let chat = session.conversation(conversationId)
        return session.contacts.friends.filter { chat?.member($0.id) == nil }
    }

    var body: some View {
        NavigationStack {
            List(candidates) { friend in
                Button {
                    if chosen.contains(friend.id) { chosen.remove(friend.id) } else { chosen.insert(friend.id) }
                } label: {
                    HStack {
                        PersonRow(user: friend.user)
                        Image(systemName: chosen.contains(friend.id) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(chosen.contains(friend.id) ? Color.accentColor : .secondary)
                    }
                }
                .buttonStyle(.plain)
            }
            .overlay {
                if candidates.isEmpty { ContentUnavailableView("Todos tus contactos ya están en el grupo", systemImage: "person.3") }
            }
            .navigationTitle("Añadir miembros")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    BusyButton {
                        let users = candidates.filter { chosen.contains($0.id) }.map(\.user)
                        if await session.attempt({ try await session.addMembers(users, to: conversationId) }) { dismiss() }
                    } label: { Text("Añadir") }
                    .disabled(chosen.isEmpty)
                }
            }
        }
    }
}
