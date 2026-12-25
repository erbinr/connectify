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
                        Button { adding = true } label: { Label("Añadir contacto", systemImage: "person.badge.plus") }
                        Button { showingMyPin = true } label: { Label("Mi PIN y mi usuario", systemImage: "qrcode") }
                    }
                    if !session.contacts.incoming.isEmpty {
                        Section("Quieren añadirte") {
                            ForEach(session.contacts.incoming) { request in
                                HStack {
                                    Button { profile = request.user } label: { PersonRow(user: request.user) }.buttonStyle(.plain)
                                    Button { Task { await session.respond(to: request.id, accept: false) } } label: {
                                        Image(systemName: "xmark").frame(width: 30, height: 30)
                                    }
                                    .buttonStyle(.bordered).buttonBorderShape(.circle).tint(.secondary)
                                    .accessibilityLabel("Rechazar a \(request.user.name)")
                                    Button { Task { await session.respond(to: request.id, accept: true) } } label: {
                                        Image(systemName: "checkmark").frame(width: 30, height: 30)
                                    }
                                    .buttonStyle(.borderedProminent).buttonBorderShape(.circle)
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
            .navigationBarTitleDisplayMode(.inline)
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
                        TextField("A1E2O3", text: $pin)
                            .font(.system(size: 30, weight: .semibold, design: .monospaced))
                            .multilineTextAlignment(.center)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .focused($focused)
                            .onChange(of: pin) { _, value in
                                let clean = Rules.cleanPin(value)
                                if clean != value { pin = clean }
                            }
                    } else {
                        HStack(spacing: 2) {
                            Text("@").foregroundStyle(.secondary)
                            TextField("usuario", text: $username)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .focused($focused)
                                .onChange(of: username) { _, value in
                                    let clean = Rules.cleanUsername(value)
                                    if clean != value { username = clean }
                                }
                        }
                    }
                } footer: {
                    if let problem {
                        Text(problem).foregroundStyle(.red)
                    } else {
                        Text(mode == .pin ? "El PIN tiene 6 caracteres: números y vocales. Pídeselo a la otra persona; lo encuentra en su pestaña Contactos." : "Escribe su usuario exacto.")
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
                    .disabled(!ready)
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
            VStack(spacing: 18) {
                if let account = session.account {
                    Avatar(account.user, size: 84)
                    Text(account.user.handle).font(.title3.weight(.semibold))
                    Text(account.pin ?? "······")
                        .font(.system(size: 44, weight: .bold, design: .monospaced))
                        .kerning(6)
                        .contentTransition(.numericText())
                        .animation(.snappy, value: account.pin)
                        .textSelection(.enabled)
                        .accessibilityLabel("PIN \(account.pin.map { $0.map(String.init).joined(separator: " ") } ?? "")")
                    Text("Quien tenga tu PIN o tu usuario puede enviarte una solicitud. Tú decides si la aceptas.")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        ShareLink(item: "Añádeme en Connectify. Mi usuario es \(account.user.handle) y mi PIN es \(account.pin ?? "").") {
                            Label("Compartir", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        Button { confirming = true } label: { Label("Cambiar PIN", systemImage: "arrow.triangle.2.circlepath").frame(maxWidth: .infinity) }
                            .buttonStyle(.bordered)
                    }
                    .controlSize(.large)
                }
                Spacer()
            }
            .padding(24)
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
