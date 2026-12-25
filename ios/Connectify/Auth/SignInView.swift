import AuthenticationServices
import ConnectifyCore
import SwiftUI

struct SignInView: View {
    @Environment(AppSession.self) private var session
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var apart: CGFloat = 1
    @State private var nonce = Nonce.make()
    @State private var google = GoogleSignIn()
    @State private var passkeys = PasskeyAuth()
    @State private var choosingPasskey = false
    @State private var busy = false
    @State private var devName = ""

    private var googleClientId: String? {
        session.config?.googleClientIds.first { $0.hasSuffix(".apps.googleusercontent.com") }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            BrandMark(apart: apart)
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Text("Connectify")
                .font(.system(size: 46, weight: .heavy, design: .rounded))
                .minimumScaleFactor(0.7)
                .lineLimit(1)
            Text("Mensajes, fotos y notas de voz con la gente que conoces. Solo los abren ustedes.")
                .font(.title3)
                .foregroundStyle(.white.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
            VStack(spacing: 12) {
                SignInWithAppleButton(.continue) { request in
                    request.requestedScopes = [.email]
                    request.nonce = Nonce.sha256(nonce)
                } onCompletion: { result in
                    apple(result)
                }
                .signInWithAppleButtonStyle(.white)
                .frame(height: 54)
                .clipShape(Capsule())

                if let googleClientId {
                    Button {
                        run {
                            let token = try await google.idToken(clientId: googleClientId)
                            return try await session.api.signInWithGoogle(idToken: token, device: UIDevice.current.name)
                        }
                    } label: {
                        Label("Continuar con Google", systemImage: "g.circle.fill")
                            .font(.system(size: 20, weight: .medium))
                            .frame(maxWidth: .infinity, minHeight: 54)
                            .overlay(Capsule().strokeBorder(.white.opacity(0.6), lineWidth: 1.5))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(PressStyle())
                }

                if session.config?.passkeyDomain != nil {
                    Button {
                        choosingPasskey = true
                    } label: {
                        Label("Continuar con passkey", systemImage: "person.badge.key.fill")
                            .font(.system(size: 20, weight: .medium))
                            .frame(maxWidth: .infinity, minHeight: 54)
                            .overlay(Capsule().strokeBorder(.white.opacity(0.6), lineWidth: 1.5))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(PressStyle())
                    .confirmationDialog("Entra con Face ID, sin contraseña ni correo.", isPresented: $choosingPasskey, titleVisibility: .visible) {
                        Button("Ya tengo una passkey") { enterWithPasskey() }
                        Button("Crear una cuenta con passkey") { createWithPasskey() }
                        Button("Cancelar", role: .cancel) {}
                    }
                    // The dialog takes this color, and white cannot be read on it.
                    .tint(Theme.brand)
                }

                if AppConfig.allowsDevelopmentSignIn {
                    HStack {
                        TextField("Cuenta de pruebas", text: $devName, prompt: Text("Cuenta de pruebas").foregroundStyle(.white.opacity(0.65)))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("Entrar") {
                            let name = devName.trimmingCharacters(in: .whitespaces)
                            run { try await session.api.signInForDevelopment(subject: name, device: UIDevice.current.name) }
                        }
                        .fontWeight(.bold)
                        .disabled(devName.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    .padding(.horizontal, 20)
                    .frame(height: 54)
                    .background(.white.opacity(0.14), in: Capsule())
                }
            }
            .opacity(busy ? 0.4 : 1)
            .disabled(busy)
            .overlay { if busy { ProgressView().tint(.white).controlSize(.large) } }
            .padding(.top, 28)

            Text("Al continuar aceptas las [normas de uso](\(AppConfig.termsURL.absoluteString)) y la [política de privacidad](\(AppConfig.privacyURL.absoluteString)).")
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.8))
                .padding(.top, 16)
        }
        .foregroundStyle(.white)
        .tint(.white)
        .padding(24)
        .background(Theme.brand.ignoresSafeArea())
        .onAppear {
            // The one moment of the app that moves by itself: two bubbles that meet.
            if still { apart = 0 } else { withAnimation(.spring(duration: 0.9, bounce: 0.28).delay(0.15)) { apart = 0 } }
        }
    }

    private func apple(_ result: Result<ASAuthorization, Error>) {
        let used = nonce
        nonce = Nonce.make()
        switch result {
        case .success(let authorization):
            guard let credential = AppleCredential(authorization) else {
                session.notice = "Apple no ha completado el inicio de sesión."
                return
            }
            run {
                try await session.api.signInWithApple(
                    identityToken: credential.identityToken, authorizationCode: credential.authorizationCode, nonce: used, device: UIDevice.current.name
                )
            }
        case .failure(let error):
            if (error as? ASAuthorizationError)?.code != .canceled { session.notice = "Apple no ha completado el inicio de sesión." }
        }
    }

    private func enterWithPasskey() {
        run {
            let challenge = try await session.api.passkeyChallenge(register: false)
            let signed = try await passkeys.sign(challenge)
            return try await session.api.signInWithPasskey(
                challenge: challenge.challenge, credentialId: signed.credentialId, clientDataJSON: signed.clientDataJSON,
                authenticatorData: signed.authenticatorData, signature: signed.signature, device: UIDevice.current.name
            )
        }
    }

    private func createWithPasskey() {
        run {
            let challenge = try await session.api.passkeyChallenge(register: true)
            // The account has no username yet: the date tells this passkey apart in Passwords.
            let name = "Connectify · \(Date().formatted(date: .abbreviated, time: .omitted))"
            let made = try await passkeys.create(for: challenge, name: name)
            return try await session.api.registerWithPasskey(
                challenge: challenge.challenge, clientDataJSON: made.clientDataJSON, attestationObject: made.attestationObject, device: UIDevice.current.name
            )
        }
    }

    private func run(_ work: @escaping () async throws -> APIClient.SignIn) {
        busy = true
        Task {
            defer { busy = false }
            do {
                await session.signedIn(try await work())
            } catch SignInError.cancelled {
            } catch let error as SignInError {
                session.notice = error.errorDescription
            } catch {
                session.show(error)
            }
        }
    }
}
