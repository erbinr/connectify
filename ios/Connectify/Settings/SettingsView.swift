import ConnectifyCore
import PhotosUI
import SwiftUI

/// The third tab: the profile itself, with every setting one tap away.
struct SettingsView: View {
    @Environment(AppSession.self) private var session
    @Environment(AppLock.self) private var lock
    @State private var showingPin = false
    @State private var confirmingSignOut = false

    var body: some View {
        NavigationStack {
            List {
                if let account = session.account {
                    Section {
                        ProfileHeader(color: Theme.color(for: account.user), name: account.user.name, detail: account.user.handle, status: account.user.bio.isEmpty ? nil : account.user.bio) {
                            Avatar(account.user, size: 104)
                        }
                    }
                    Section {
                        NavigationLink { EditProfileView() } label: { Label("Editar perfil", systemImage: "pencil") }
                        NavigationLink { AppearanceSettingsView() } label: { Label("Color de tu perfil", systemImage: "paintpalette") }
                    }
                    Section {
                        Button { showingPin = true } label: {
                            HStack {
                                Label("Mi PIN", systemImage: "number")
                                Spacer()
                                PinTiles(pin: account.pin ?? "", height: 28).fixedSize()
                            }
                        }
                        .tint(.primary)
                    } footer: {
                        Text("Compártelo para que te añadan a sus contactos.")
                    }
                    if session.canSuggestPasskey {
                        Section {
                            NavigationLink { AccountSettingsView() } label: { Label("Entrar con Face ID: añade una passkey", systemImage: "person.badge.key") }
                        } footer: {
                            Text("Sin contraseña y sin depender de Apple o Google para entrar.")
                        }
                    }
                    Section {
                        NavigationLink { PrivacySettingsView() } label: { Label("Privacidad y seguridad", systemImage: "lock") }
                        NavigationLink { NotificationSettingsView() } label: { Label("Notificaciones", systemImage: "bell") }
                    }
                    Section {
                        Link(destination: AppConfig.supportURL) { Label("Ayuda y contacto", systemImage: "questionmark.circle") }
                        Link(destination: AppConfig.termsURL) { Label("Normas de uso", systemImage: "doc.text") }
                        Link(destination: AppConfig.privacyURL) { Label("Política de privacidad", systemImage: "hand.raised") }
                    }
                    Section {
                        NavigationLink { AccountSettingsView() } label: { Label("Cuenta", systemImage: "person.crop.circle") }
                        Button("Cerrar sesión", role: .destructive) { confirmingSignOut = true }
                    } footer: {
                        Text("Connectify \(AppConfig.version)")
                            .frame(maxWidth: .infinity)
                            .padding(.top, 12)
                    }
                }
            }
            .listSectionSpacing(18)
            .contentMargins(.top, 8, for: .scrollContent)
            .navigationTitle("Ajustes")
            .navigationBarTitleDisplayMode(.inline)
            .refreshable { await session.refreshAccount() }
            .sheet(isPresented: $showingPin) { MyPinView() }
            .confirmationDialog("¿Cerrar sesión en este iPhone?", isPresented: $confirmingSignOut, titleVisibility: .visible) {
                Button("Cerrar sesión", role: .destructive) { Task { await session.signOut() } }
                Button("Cancelar", role: .cancel) {}
            } message: {
                Text("Tu clave de cifrado se queda en el llavero para cuando vuelvas a entrar.")
            }
        }
    }
}

struct EditProfileView: View {
    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var displayName = ""
    @State private var username = ""
    @State private var typedUsername = ""
    @State private var bio = ""
    @State private var picked: PhotosPickerItem?
    @State private var uploading = false
    @State private var loaded = false

    private var changed: Bool {
        guard let user = session.account?.user else { return false }
        return newName(user) != nil || username != user.username || bio.trimmingCharacters(in: .whitespacesAndNewlines) != user.bio
    }

    /// Nil when it is the same. An empty field shows the username, so it is not a change by itself.
    private func newName(_ user: User) -> String? {
        let typed = displayName.trimmingCharacters(in: .whitespaces)
        let shown = user.displayName == user.username ? "" : user.displayName
        return typed == shown ? nil : typed
    }

    var body: some View {
        Form {
            if let account = session.account {
                Section {
                    VStack(spacing: 10) {
                        Avatar(account.user, size: 104)
                            .overlay { if uploading { ProgressView().controlSize(.large) } }
                        HStack(spacing: 18) {
                            PhotosPicker(selection: $picked, matching: .images) { Text("Cambiar foto") }
                            if account.user.avatarId != nil {
                                Button("Quitar", role: .destructive) {
                                    Task { await session.attempt { try await session.setAvatar(nil) } }
                                }
                            }
                        }
                        .font(.subheadline)
                        .buttonStyle(.borderless)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }
                Section("Nombre") {
                    TextField("Nombre", text: $displayName).textContentType(.name)
                }
                Section {
                    HStack(spacing: 2) {
                        Text("@").foregroundStyle(.secondary)
                        TextField("usuario", text: $typedUsername)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .cleaned($typedUsername, into: $username, Rules.cleanUsername)
                    }
                } header: {
                    Text("Usuario")
                } footer: {
                    Text("Letras minúsculas, números y guion bajo, de 3 a 20.")
                }
                Section {
                    TextField("Algo sobre ti", text: $bio, axis: .vertical)
                        .lineLimit(2...5)
                        .onChange(of: bio) { _, value in
                            if value.count > 160 { bio = String(value.prefix(160)) }
                        }
                } header: {
                    Text("Bio")
                } footer: {
                    Text("\(bio.count)/160")
                }
                if let birth = account.birthDate, let date = Rules.date(fromDay: birth) {
                    Section {
                        LabeledContent("Fecha de nacimiento", value: date.formatted(date: .long, time: .omitted))
                    } footer: {
                        Text("No se muestra a nadie. Para corregirla, escríbenos desde Ayuda y contacto.")
                    }
                }
            }
        }
        .navigationTitle("Perfil")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                BusyButton {
                    guard let user = session.account?.user else { return }
                    let patch = APIClient.ProfilePatch(
                        username: username != user.username ? username : nil,
                        displayName: newName(user),
                        bio: bio != user.bio ? bio.trimmingCharacters(in: .whitespacesAndNewlines) : nil
                    )
                    if patch.username == nil {
                        // Only the username can be taken: the rest shows at once and is sent on the way out.
                        dismiss()
                        await session.attempt { try await session.updateProfile(patch) }
                    } else if await session.attempt({ try await session.updateProfile(patch) }) {
                        dismiss()
                    }
                } label: { Text("Guardar") }
                .disabled(!changed || !Rules.isUsername(username))
            }
        }
        .onAppear {
            guard !loaded, let user = session.account?.user else { return }
            loaded = true
            displayName = user.displayName == user.username ? "" : user.displayName
            username = user.username
            bio = user.bio
        }
        .onChange(of: picked) { _, item in
            guard let item else { return }
            uploading = true
            Task {
                defer {
                    uploading = false
                    picked = nil
                }
                guard let data = try? await item.loadTransferable(type: Data.self), let jpeg = await Task.detached(priority: .userInitiated, operation: { ImageTools.avatar(data) }).value else {
                    session.notice = "No se pudo leer esa foto."
                    return
                }
                await session.attempt { try await session.setAvatar(jpeg) }
            }
        }
    }
}

struct PrivacySettingsView: View {
    @Environment(AppSession.self) private var session
    @Environment(AppLock.self) private var lock

    var body: some View {
        Form {
            Section {
                Toggle("Mostrar mi última conexión", isOn: Binding(
                    get: { session.account?.showLastSeen ?? true },
                    set: { on in Task { await session.attempt { try await session.updateProfile(.init(showLastSeen: on)) } } }
                ))
            } footer: {
                Text("Si lo apagas, tus contactos no ven cuándo te conectaste por última vez.")
            }
            Section {
                NavigationLink { BlockedUsersView() } label: { Text("Personas bloqueadas") }
            }
            if lock.available {
                Section {
                    Toggle("Bloquear la app", isOn: Binding(get: { lock.enabled }, set: { on in Task { await lock.set(on) } }))
                } footer: {
                    Text("Pide Face ID, Touch ID o el código del iPhone al volver después de un minuto, y oculta los chats en el selector de apps.")
                }
            }
            Section("Cifrado") {
                Label("Tus mensajes, fotos y notas de voz se cifran en este iPhone y solo se abren en el de la otra persona. Connectify no puede leerlos.", systemImage: "lock.shield")
                    .font(.footnote)
                Label("La clave se guarda en el llavero. Con el llavero de iCloud activado, llega sola a tu próximo iPhone.", systemImage: "key.icloud")
                    .font(.footnote)
            }
        }
        .navigationTitle("Privacidad y seguridad")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct BlockedUsersView: View {
    @Environment(AppSession.self) private var session
    @State private var blocked: [BlockedUser] = []
    @State private var loaded = false

    var body: some View {
        List {
            ForEach(blocked) { person in
                HStack {
                    VStack(alignment: .leading) {
                        Text(person.displayName).font(.body.weight(.medium))
                        Text("@\(person.username)").font(.footnote).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Desbloquear") {
                        // Gone from the list at once; back if the server refuses.
                        let before = blocked
                        withAnimation { blocked.removeAll { $0.id == person.id } }
                        Task {
                            if !(await session.attempt { try await session.api.unblock(person.id) }) { blocked = before }
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        .overlay {
            if loaded, blocked.isEmpty {
                ContentUnavailableView("No has bloqueado a nadie", systemImage: "hand.raised", description: Text("Puedes bloquear a alguien desde su perfil."))
            }
        }
        .navigationTitle("Personas bloqueadas")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if let list = try? await session.api.blocked() { blocked = list }
            loaded = true
        }
    }
}

struct NotificationSettingsView: View {
    @State private var status: UNAuthorizationStatus = .notDetermined
    @Environment(AppSession.self) private var session

    var body: some View {
        Form {
            Section {
                LabeledContent("Notificaciones", value: status == .authorized || status == .provisional ? "Activadas" : "Desactivadas")
                Button(status == .notDetermined ? "Activar notificaciones" : "Abrir los ajustes del iPhone") {
                    if status == .notDetermined {
                        Task {
                            await Push.shared.enable(for: session)
                            status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
                        }
                    } else if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            } footer: {
                Text("Para silenciar un chat concreto, desliza sobre él en la lista. El servidor no puede leer tus mensajes, así que tampoco los pone en el aviso.")
            }
        }
        .navigationTitle("Notificaciones")
        .navigationBarTitleDisplayMode(.inline)
        .task { status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus }
    }
}

struct AppearanceSettingsView: View {
    @Environment(AppSession.self) private var session

    var body: some View {
        Form {
            if let user = session.account?.user {
                Section { ProfileHeader(color: Theme.color(for: user), name: user.name, detail: user.handle) { Avatar(user, size: 88) } }
            }
            Section {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 16) {
                    ForEach(Theme.palette, id: \.self) { hex in
                        let selected = session.account?.user.accentColor == hex
                        Button {
                            Task { await session.attempt { try await session.updateProfile(.init(accentColor: hex)) } }
                        } label: {
                            Circle()
                                .fill(Theme.color(hex: hex) ?? .accentColor)
                                .frame(width: 48, height: 48)
                                .overlay { if selected { Image(systemName: "checkmark").font(.headline).foregroundStyle(.white).transition(.scale.combined(with: .opacity)) } }
                                .animation(.snappy(duration: 0.2), value: selected)
                        }
                        .buttonStyle(PressStyle(scale: 0.85))
                        .accessibilityLabel(zip(Theme.palette, Theme.paletteNames).first { $0.0 == hex }?.1 ?? hex)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .padding(.vertical, 8)
            } footer: {
                Text("Es el color de tu nombre en los grupos y de tus iniciales cuando no tienes foto.")
            }
        }
        .navigationTitle("Color de tu perfil")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct AccountSettingsView: View {
    @Environment(AppSession.self) private var session
    @State private var confirming = false
    @State private var typed = ""
    @State private var passkeyAuth = PasskeyAuth()
    @State private var passkeys: [APIClient.Passkey] = []
    @State private var addingPasskey = false

    private func loadPasskeys() async {
        guard session.account?.providers.contains("passkey") == true else {
            passkeys = []
            return
        }
        if let fresh = try? await session.api.passkeys() { passkeys = fresh }
    }

    var body: some View {
        Form {
            if let account = session.account {
                Section("Entras con") {
                    ForEach(account.providers.filter { $0 != "passkey" }, id: \.self) { provider in
                        Label(provider == "apple" ? "Apple" : "Google", systemImage: provider == "apple" ? "apple.logo" : "g.circle")
                    }
                    ForEach(passkeys) { passkey in
                        VStack(alignment: .leading, spacing: 2) {
                            Label("Passkey", systemImage: "person.badge.key")
                            Text([passkey.deviceName, "creada el \(passkey.createdAt.formatted(date: .abbreviated, time: .omitted))"].compactMap { $0 }.joined(separator: ", "))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .swipeActions {
                            // The server refuses to take off the only way left to sign in.
                            Button("Quitar", role: .destructive) {
                                Task {
                                    await session.removePasskey(passkey.id)
                                    await loadPasskeys()
                                }
                            }
                        }
                    }
                }
                if session.config?.passkeyDomain != nil, passkeys.count < 10 {
                    Section {
                        Button {
                            addingPasskey = true
                            Task {
                                await session.addPasskey(with: passkeyAuth)
                                await loadPasskeys()
                                addingPasskey = false
                            }
                        } label: {
                            HStack {
                                Label(passkeys.isEmpty ? "Añadir una passkey" : "Añadir otra passkey", systemImage: "plus")
                                Spacer()
                                if addingPasskey { ProgressView() }
                            }
                        }
                        .disabled(addingPasskey)
                    } footer: {
                        Text("Con una passkey entras con Face ID, sin contraseña. Se guarda en tu llavero de iCloud y llega sola a tus otros dispositivos de Apple.")
                    }
                }
                Section {
                    Button("Eliminar mi cuenta", role: .destructive) { confirming = true }
                } footer: {
                    Text("Se borran tu perfil, tus contactos, tus mensajes y tus archivos del servidor, y se revoca el acceso de Apple. No se puede deshacer. Si la cuenta tiene denuncias pendientes o confirmadas, puede que no sirva para registrarse de nuevo durante un tiempo.")
                }
            }
        }
        .navigationTitle("Cuenta")
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadPasskeys() }
        .alert("¿Eliminar tu cuenta?", isPresented: $confirming) {
            TextField("Escribe ELIMINAR", text: $typed).textInputAutocapitalization(.characters)
            Button("Eliminar cuenta", role: .destructive) {
                let ok = typed.trimmingCharacters(in: .whitespaces).uppercased() == "ELIMINAR"
                typed = ""
                guard ok else {
                    session.notice = "Escribe ELIMINAR para confirmar."
                    return
                }
                Task { await session.attempt { try await session.deleteAccount() } }
            }
            Button("Cancelar", role: .cancel) { typed = "" }
        } message: {
            Text("Todo lo tuyo se borra del servidor de forma permanente. Escribe ELIMINAR para confirmar.")
        }
    }
}
