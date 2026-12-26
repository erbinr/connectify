import SwiftUI

struct RootView: View {
    @Environment(AppSession.self) private var session
    @Environment(AppLock.self) private var lock
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        @Bindable var session = session
        ZStack {
            switch session.phase {
            case .loading:
                SlowProgress()
            case .signedOut:
                SignInView()
            case .onboarding:
                OnboardingView()
            case .keyMissing:
                KeyMissingView()
            case .suspended:
                SuspendedView()
            case .ready:
                MainTabs()
            }
            if session.phase == .ready, lock.enabled {
                if lock.locked {
                    LockScreen()
                } else if scenePhase != .active {
                    // Hides the chats in the app switcher.
                    Color(.systemBackground).ignoresSafeArea()
                }
            }
        }
        .overlay(alignment: .bottom) {
            if session.phase == .ready, let undoable = session.undoable {
                UndoBar(undoable: undoable)
                    .padding(.bottom, 84)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.3), value: session.phase)
        .notice($session.notice)
    }
}

/// What was just done to a message, and five seconds to take it back. Until they pass, nothing
/// has left the phone.
private struct UndoBar: View {
    let undoable: Undoable
    @Environment(AppSession.self) private var session
    @State private var left: CGFloat = 1

    var body: some View {
        HStack(spacing: 14) {
            Text(undoable.label).font(.system(.subheadline, design: .rounded).weight(.semibold))
            Button("Deshacer") {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                Task { await session.undoLast() }
            }
            .font(.system(.subheadline, design: .rounded).weight(.bold))
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(alignment: .bottomLeading) {
            // The time that is left, running out.
            GeometryReader { area in
                Capsule().fill(Color.accentColor.opacity(0.35)).frame(width: area.size.width * left, height: 3)
                    .frame(maxHeight: .infinity, alignment: .bottom)
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 5)
        }
        .floating(in: Capsule())
        .id(undoable.id)
        .onAppear {
            left = 1
            withAnimation(.linear(duration: Undoable.seconds)) { left = 0 }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Deshacer") { Task { await session.undoLast() } }
    }
}

/// Most launches are over before anybody could read a spinner.
private struct SlowProgress: View {
    @State private var shown = false

    var body: some View {
        ProgressView().opacity(shown ? 1 : 0).task {
            try? await Task.sleep(for: .milliseconds(600))
            shown = true
        }
    }
}

struct MainTabs: View {
    enum Tab: Hashable { case contacts, chats, settings }

    @Environment(AppSession.self) private var session
    @State private var tab: Tab = .chats

    var body: some View {
        TabView(selection: $tab) {
            ContactsView()
                .tabItem { Label("Contactos", systemImage: "person.crop.circle") }
                .badge(session.contacts.incoming.count)
                .tag(Tab.contacts)
            ChatsView()
                .tabItem { Label("Chats", systemImage: "bubble.left.and.bubble.right") }
                .badge(session.unreadTotal)
                .tag(Tab.chats)
            SettingsView()
                .tabItem { Label("Ajustes", systemImage: "gearshape") }
                .tag(Tab.settings)
        }
        .onChange(of: session.conversationToOpen) { _, id in
            if id != nil { tab = .chats }
        }
    }
}

/// The account is fine, but this phone does not hold its private key: a new phone without
/// iCloud Keychain, or the app was reinstalled.
struct KeyMissingView: View {
    @Environment(AppSession.self) private var session
    @State private var confirming = false

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "key.slash").font(.system(size: 48)).foregroundStyle(.tint)
            Text("Falta tu clave de cifrado").font(.title2.weight(.bold))
            Text("Tus mensajes están cifrados de extremo a extremo y la clave que los abre no está en este teléfono. Si usas el llavero de iCloud puede tardar un momento en llegar.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Spacer()
            BusyButton {
                await session.retryKey()
            } label: {
                Text("Buscar otra vez").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            Button("Crear una clave nueva") { confirming = true }
                .controlSize(.large)
            Button("Cerrar sesión", role: .destructive) { Task { await session.signOut() } }
                .font(.footnote)
                .padding(.top, 4)
        }
        .padding(24)
        .confirmationDialog("¿Crear una clave nueva?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Crear clave nueva", role: .destructive) {
                Task { await session.attempt { try await session.replaceKey() } }
            }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text("Podrás seguir usando tu cuenta y tus contactos, pero los mensajes anteriores no se podrán leer en este teléfono.")
        }
    }
}

/// Moderation suspended the account. Apple asks that it can still be deleted from the app.
struct SuspendedView: View {
    @Environment(AppSession.self) private var session
    @State private var confirming = false

    private var contact: URL? {
        session.config?.contactEmail.flatMap { URL(string: "mailto:\($0)") }
    }

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "person.crop.circle.badge.xmark").font(.system(size: 48)).foregroundStyle(.tint)
            Text("Tu cuenta está suspendida").font(.title2.weight(.bold))
            Text("La suspendimos por incumplir las [normas de uso](\(AppConfig.termsURL.absoluteString)). Si crees que es un error, escríbenos y lo revisamos.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Spacer()
            if let contact {
                Link(destination: contact) {
                    Text("Escribirnos").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
            Button("Cerrar sesión") { Task { await session.signOut() } }
                .controlSize(.large)
            Button("Eliminar mi cuenta", role: .destructive) { confirming = true }
                .font(.footnote)
                .padding(.top, 4)
        }
        .padding(24)
        .confirmationDialog("¿Eliminar tu cuenta?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Eliminar cuenta", role: .destructive) {
                Task { await session.attempt { try await session.deleteAccount() } }
            }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text("Todo lo tuyo se borra del servidor de forma permanente. Durante 12 meses no podrás crear otra cuenta con el mismo correo ni con la misma forma de entrar.")
        }
    }
}
