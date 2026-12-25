import AuthenticationServices
import ConnectifyCore
import SwiftUI

struct SignInView: View {
    @Environment(AppSession.self) private var session
    @Environment(\.colorScheme) private var colorScheme
    @State private var nonce = Nonce.make()
    @State private var google = GoogleSignIn()
    @State private var busy = false
    @State private var devName = ""

    private var googleClientId: String? {
        session.config?.googleClientIds.first { $0.hasSuffix(".apps.googleusercontent.com") }
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer()
            Image("Logo")
                .resizable()
                .scaledToFit()
                .frame(width: 96, height: 96)
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            Text("Connectify")
                .font(.largeTitle.weight(.bold))
                .padding(.top, 20)
            Text("Chats y llamadas con tus contactos, cifrados de extremo a extremo.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.top, 8)
                .padding(.horizontal, 12)
            Spacer()
            VStack(spacing: 12) {
                SignInWithAppleButton(.continue) { request in
                    request.requestedScopes = [.email]
                    request.nonce = Nonce.sha256(nonce)
                } onCompletion: { result in
                    apple(result)
                }
                .signInWithAppleButtonStyle(colorScheme == .dark ? .white : .black)
                .frame(height: 50)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                if let googleClientId {
                    Button {
                        run {
                            let token = try await google.idToken(clientId: googleClientId)
                            return try await session.api.signInWithGoogle(idToken: token, device: UIDevice.current.name)
                        }
                    } label: {
                        Label("Continuar con Google", systemImage: "g.circle.fill")
                            .font(.system(size: 19, weight: .medium))
                            .frame(maxWidth: .infinity, minHeight: 50)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.roundedRectangle(radius: 12))
                    .tint(.primary)
                }

                if AppConfig.allowsDevelopmentSignIn {
                    HStack {
                        TextField("Cuenta de pruebas", text: $devName)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .textFieldStyle(.roundedBorder)
                        Button("Entrar") {
                            let name = devName.trimmingCharacters(in: .whitespaces)
                            run { try await session.api.signInForDevelopment(subject: name, device: UIDevice.current.name) }
                        }
                        .disabled(devName.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    .padding(.top, 8)
                }
            }
            .disabled(busy)
            .overlay { if busy { ProgressView() } }

            Text("Al continuar aceptas las [normas de uso](\(AppConfig.termsURL.absoluteString)) y la [política de privacidad](\(AppConfig.privacyURL.absoluteString)).")
                .font(.footnote)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.top, 18)
        }
        .padding(24)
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
