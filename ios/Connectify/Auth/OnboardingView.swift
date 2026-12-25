import ConnectifyCore
import SwiftUI

/// After the first sign-in: username, name and birth date. The encryption key is made here too.
struct OnboardingView: View {
    enum Availability: Equatable {
        case unknown, checking, free
        case taken(String)
    }

    @Environment(AppSession.self) private var session
    @State private var username = ""
    @State private var typedUsername = ""
    @State private var displayName = ""
    @State private var birthDate = Calendar.current.date(byAdding: .year, value: -18, to: Date()) ?? Date()
    @State private var pickedBirthDate = false
    @State private var accepted = false
    @State private var availability: Availability = .unknown

    private var oldEnough: Bool { Rules.age(birth: birthDate) >= Rules.minAge }
    private var canFinish: Bool { availability == .free && pickedBirthDate && oldEnough && accepted }

    /// Why the button is still off, or nil when nothing is missing.
    private var missing: String? {
        if username.isEmpty { return "Falta tu usuario." }
        if !pickedBirthDate { return "Falta tu fecha de nacimiento: toca la fecha y elige la tuya." }
        if !accepted { return "Falta aceptar las normas de uso y la política de privacidad." }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    // The profile takes shape as it is written.
                    ProfileHeader(
                        color: Theme.color(seed: session.me),
                        name: displayName.trimmingCharacters(in: .whitespaces).isEmpty ? (username.isEmpty ? "Tu nombre" : username) : displayName,
                        detail: username.isEmpty ? "@usuario" : "@\(username)"
                    ) {
                        Avatar(User(id: session.me, username: username, displayName: displayName), size: 88)
                    }
                }
                Section {
                    HStack(spacing: 2) {
                        Text("@").foregroundStyle(.secondary)
                        TextField("usuario", text: $typedUsername)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.asciiCapable)
                            .cleaned($typedUsername, into: $username, Rules.cleanUsername)
                        switch availability {
                        case .checking: ProgressView()
                        case .free: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        case .taken: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                        case .unknown: EmptyView()
                        }
                    }
                    TextField("Nombre (opcional)", text: $displayName)
                        .textContentType(.name)
                } header: {
                    Text("Tu usuario")
                } footer: {
                    if case .taken(let reason) = availability {
                        Text(reason).foregroundStyle(.red)
                    } else {
                        Text("Con tu usuario te pueden encontrar y añadir. Letras minúsculas, números y guion bajo, de 3 a 20.")
                    }
                }

                Section {
                    DatePicker("Fecha de nacimiento", selection: $birthDate, in: ...Date(), displayedComponents: .date)
                        .onChange(of: birthDate) { _, _ in pickedBirthDate = true }
                } footer: {
                    if pickedBirthDate, !oldEnough {
                        Text("Necesitas tener al menos \(Rules.minAge) años para usar Connectify.").foregroundStyle(.red)
                    } else {
                        Text("Solo se usa para comprobar la edad mínima. No se muestra a nadie.")
                    }
                }

                Section {
                    Toggle(isOn: $accepted) {
                        Text("Acepto las [normas de uso](\(AppConfig.termsURL.absoluteString)) y la [política de privacidad](\(AppConfig.privacyURL.absoluteString)). No se tolera contenido ofensivo ni el acoso.")
                            .font(.subheadline)
                    }
                }

                Section {
                    BusyButton {
                        await session.attempt {
                            try await session.finishOnboarding(username: username, birthDate: birthDate, displayName: displayName.trimmingCharacters(in: .whitespaces))
                        }
                    } label: {
                        Text("Crear mi perfil").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
                    .disabled(!canFinish)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                } footer: {
                    Text(missing ?? "Tus mensajes se cifran de extremo a extremo. La clave se crea ahora y se guarda en el llavero de este iPhone.")
                        .contentTransition(.opacity)
                        .animation(.snappy, value: missing)
                }
            }
            .navigationTitle("Crea tu perfil")
            .navigationBarTitleDisplayMode(.inline)
            .scrollDismissesKeyboard(.interactively)
            .contentMargins(.top, 8, for: .scrollContent)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Salir") { Task { await session.signOut() } }
                }
            }
            .task(id: username) { await check() }
        }
    }

    private func check() async {
        guard Rules.isUsername(username) else {
            availability = username.isEmpty ? .unknown : .taken("Mínimo 3 caracteres.")
            return
        }
        availability = .checking
        try? await Task.sleep(for: .milliseconds(350))
        guard !Task.isCancelled else { return }
        guard let result = try? await session.api.usernameFree(username), !Task.isCancelled else {
            availability = .unknown
            return
        }
        if result.free {
            availability = .free
        } else {
            availability = .taken(result.reason == "taken" ? "Ese usuario ya está en uso." : "Ese usuario no está permitido.")
        }
    }
}
