import ConnectifyCore
import SwiftUI

struct ContactsView: View {
    @Environment(AppSession.self) private var session
    @State private var search = ""
    @State private var adding = false
    @State private var profile: User?
    @State private var showingMyPin = false

    private var friends: [Friend] {
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        let all = session.contacts.friends
        guard !query.isEmpty else { return all }
        return all.filter { $0.user.name.lowercased().contains(query) || $0.user.username.contains(query) }
    }

    var body: some View {
        NavigationStack {
            List {
                if search.isEmpty {
                    Section {
                        Button { showingMyPin = true } label: {
                            VStack(alignment: .leading, spacing: 12) {
                                HStack {
                                    Text("Tu PIN").font(.system(.headline, design: .rounded))
                                    Spacer()
                                    Text("Compartir").font(.subheadline).foregroundStyle(Color.accentColor)
                                }
                                PinTiles(pin: session.account?.pin ?? "", height: 50)
                            }
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Abre tu PIN para compartirlo")
                        Button { adding = true } label: { Label("Añadir contacto", systemImage: "person.badge.plus") }
                    }
                    if !session.contacts.incoming.isEmpty {
                        Section("Quieren añadirte") {
                            ForEach(session.contacts.incoming) { request in
                                HStack {
                                    Button { profile = request.user } label: { PersonRow(user: request.user) }.buttonStyle(.plain)
                                    Button { Task { await session.respond(to: request.id, accept: false) } } label: {
                                        Image(systemName: "xmark").frame(width: 30, height: 30)
                                    }
                                    .buttonStyle(.bordered).buttonBorderShape(.circle).tint(.secondary).fontWeight(.semibold)
                                    .accessibilityLabel("Rechazar a \(request.user.name)")
                                    Button { Task { await session.respond(to: request.id, accept: true) } } label: {
                                        Image(systemName: "checkmark").frame(width: 30, height: 30)
                                    }
                                    .buttonStyle(.borderedProminent).buttonBorderShape(.circle).fontWeight(.bold)
                                    .accessibilityLabel("Aceptar a \(request.user.name)")
                                }
                            }
                        }
                    }
                    if !session.contacts.outgoing.isEmpty {
                        Section("Solicitudes enviadas") {
                            ForEach(session.contacts.outgoing) { request in
                                PersonRow(user: request.user, detail: "Esperando respuesta")
                                    .swipeActions {
                                        Button("Cancelar", role: .destructive) { Task { await session.cancelRequest(to: request.id) } }
                                    }
                            }
                        }
                    }
                }
                let favorites = friends.filter(\.favorite)
                if !favorites.isEmpty, search.isEmpty {
                    Section("Favoritos") { ForEach(favorites) { row($0) } }
                }
                Section(friends.isEmpty ? "" : "Contactos") {
                    ForEach(search.isEmpty ? friends.filter { !$0.favorite } : friends) { row($0) }
                }
            }
            .animation(.snappy(duration: 0.25), value: session.contacts)
            .overlay {
                if session.contacts.friends.isEmpty, session.contacts.incoming.isEmpty, session.contacts.outgoing.isEmpty, !search.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
            }
            .searchable(text: $search, prompt: "Buscar contactos")
            .refreshable { await session.refreshContacts() }
            .navigationTitle("Contactos")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { adding = true } label: { Image(systemName: "plus") }.accessibilityLabel("Añadir contacto")
                }
            }
            .sheet(isPresented: $adding) { AddContactView() }
            .sheet(isPresented: $showingMyPin) { MyPinView() }
            .sheet(item: $profile) { ContactProfileView(user: $0, conversationId: nil) }
        }
    }

    private func row(_ friend: Friend) -> some View {
        Button { profile = friend.user } label: {
            PersonRow(user: friend.user, detail: TimeText.lastSeen(online: session.isOnline(friend.id), at: friend.user.lastSeenAt))
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .leading) {
            Button { Task { await session.setFavorite(friend.id, !friend.favorite) } } label: {
                Label(friend.favorite ? "Quitar" : "Favorito", systemImage: friend.favorite ? "star.slash" : "star")
            }
            .tint(.yellow)
        }
    }
}

/// By username or by the other person's PIN.
struct AddContactView: View {
    enum Mode: String, CaseIterable { case pin = "PIN", username = "Usuario" }

    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var mode: Mode = .pin
    @State private var pin = ""
    @State private var username = ""
    @State private var typedUsername = ""
    @State private var problem: String?
    @FocusState private var focused: Bool

    private var ready: Bool { mode == .pin ? Rules.isPin(pin) : Rules.isUsername(username) }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Añadir por", selection: $mode) {
                    ForEach(Mode.allCases, id: \.self) { Text($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())

                Section {
                    if mode == .pin {
                        PinField(pin: $pin, focused: $focused)
                            .frame(maxWidth: .infinity)
                            .listRowBackground(Color.clear)
                            .listRowInsets(EdgeInsets())
                    } else {
                        HStack(spacing: 2) {
                            Text("@").foregroundStyle(.secondary)
                            TextField("usuario", text: $typedUsername)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .focused($focused)
                                .cleaned($typedUsername, into: $username, Rules.cleanUsername)
                        }
                    }
                } footer: {
                    if let problem {
                        Text(problem).foregroundStyle(.red)
                    } else {
                        Text(mode == .pin ? "Seis caracteres: números y vocales, que salen en color. La otra persona lo ve en su pestaña Contactos." : "Escribe su usuario exacto.")
                    }
                }

                Section {
                    BusyButton {
                        problem = nil
                        do {
                            let result = try await (mode == .pin ? session.addContact(pin: pin) : session.addContact(username: username))
                            let name = result.user?.name ?? "esa persona"
                            session.notice = result.status == "friends" ? "\(name) ya es tu contacto." : "Solicitud enviada a \(name)."
                            dismiss()
                        } catch let error as APIError where error.code == "not_found" {
                            problem = mode == .pin ? "Ningún contacto con ese PIN." : "Nadie con ese usuario."
                        } catch {
                            problem = (error as? APIError)?.message ?? "No se pudo enviar."
                        }
                    } label: {
                        Text("Enviar solicitud").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
                    .disabled(!ready)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }
            }
            .navigationTitle("Añadir contacto")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cerrar") { dismiss() } }
            }
            .onAppear { focused = true }
            .onChange(of: mode) { _, _ in problem = nil }
        }
        .presentationDetents([.medium, .large])
    }
}

/// What to give others so they can add this account.
struct MyPinView: View {
    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var confirming = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                if let account = session.account {
                    Avatar(account.user, size: 72)
                    Text(account.user.handle).font(.system(.title3, design: .rounded).weight(.semibold))
                    PinTiles(pin: account.pin ?? "", height: 58)
                        .contextMenu {
                            Button { UIPasteboard.general.string = account.pin } label: { Label("Copiar PIN", systemImage: "doc.on.doc") }
                        }
                    Text("Quien tenga tu PIN o tu usuario puede enviarte una solicitud. Tú decides si la aceptas.")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 12) {
                        ShareLink(item: "Añádeme en Connectify. Mi usuario es \(account.user.handle) y mi PIN es \(account.pin ?? "").") {
                            Label("Compartir", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        Button { confirming = true } label: { Label("Cambiar PIN", systemImage: "arrow.triangle.2.circlepath").frame(maxWidth: .infinity) }
                            .buttonStyle(.bordered)
                    }
                    .controlSize(.large)
                    .buttonBorderShape(.capsule)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            .navigationTitle("Mi PIN")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cerrar") { dismiss() } } }
            .confirmationDialog("¿Cambiar tu PIN?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Cambiar PIN") {
                    Task { await session.attempt { try await session.regeneratePin() } }
                }
                Button("Cancelar", role: .cancel) {}
            } message: {
                Text("El PIN actual dejará de funcionar. Tus contactos no cambian.")
            }
        }
        .presentationDetents([.medium, .large])
    }
}
