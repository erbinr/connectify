import ConnectifyCore
import SwiftUI

/// Report a person, a message or a group. Moderation only ever sees what is sent from here.
struct ReportSheet: View {
    let target: ReportTarget
    /// The photos or the voice note of a reported message.
    var files: [Payload.Media] = []
    /// Offered for people: reporting and blocking in one step.
    var blockUserId: String?
    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var reason: ReportReason = .spam
    @State private var details = ""
    @State private var alsoBlock = true
    @State private var asking = false
    @State private var sending = false

    private var sendsMessage: Bool {
        if case .message = target { return true }
        return false
    }

    private var question: String {
        if !files.isEmpty, !reason.allowsFiles {
            return "Solo enviaremos el texto y el motivo. Por seguridad, la foto o el audio no salen de tu teléfono cuando puede haber un menor. Si hay alguien en peligro, avisa también a la policía."
        }
        return "Nos llegará una copia sin cifrar, solo para analizar la denuncia. La borramos 30 días después de resolverla. Si no la compartes, revisaremos la denuncia sin ver el mensaje."
    }

    private var withoutContent: ReportTarget {
        if case .message(let id, let conversationId, _) = target { return .message(id: id, conversationId: conversationId, text: nil) }
        return target
    }

    private func send(_ target: ReportTarget, files: [Payload.Media] = []) {
        sending = true
        Task {
            defer { sending = false }
            guard await session.report(target, reason: reason, details: String(details.prefix(500)), files: files) else { return }
            if let blockUserId, alsoBlock { await session.block(blockUserId) }
            dismiss()
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Motivo") {
                    Picker("Motivo", selection: $reason) {
                        ForEach(ReportReason.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                Section {
                    TextField("Cuéntanos qué pasó (opcional)", text: $details, axis: .vertical)
                        .lineLimit(3...6)
                } footer: {
                    Text(sendsMessage
                        ? "Tus chats están cifrados y no podemos leerlos. Antes de enviar te preguntaremos si quieres compartir este mensaje con nosotros. Revisamos las denuncias en 24 horas."
                        : "Revisamos las denuncias en 24 horas y retiramos las cuentas que incumplen las normas. La otra persona no sabrá que fuiste tú.")
                }
                if blockUserId != nil {
                    Section {
                        Toggle("Bloquear también a esta persona", isOn: $alsoBlock)
                    }
                }
            }
            .navigationTitle("Denunciar")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if sending {
                        ProgressView()
                    } else {
                        Button("Enviar") {
                            if sendsMessage { asking = true } else { send(target) }
                        }
                    }
                }
            }
            .disabled(sending)
            .interactiveDismissDisabled(sending)
            .alert("¿Compartir este mensaje con nosotros?", isPresented: $asking) {
                Button("Compartir y enviar") { send(target, files: files) }
                Button("Enviar sin el mensaje") { send(withoutContent) }
                Button("Cancelar", role: .cancel) {}
            } message: {
                Text(question)
            }
        }
        .presentationDetents([.large])
    }
}
