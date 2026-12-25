import ConnectifyCore
import SwiftUI

/// Report a person, a message or a group. Moderation only ever sees what is sent from here.
struct ReportSheet: View {
    let target: ReportTarget
    /// Offered for people: reporting and blocking in one step.
    var blockUserId: String?
    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var reason: ReportReason = .spam
    @State private var details = ""
    @State private var alsoBlock = true

    private var sendsMessage: Bool {
        if case .message = target { return true }
        return false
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
                        ? "Tus chats están cifrados y no podemos leerlos. Al enviar la denuncia, este teléfono nos manda una copia de ese mensaje para poder revisarlo. Revisamos las denuncias en 24 horas."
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
                    BusyButton {
                        guard await session.report(target, reason: reason, details: String(details.prefix(500))) else { return }
                        if let blockUserId, alsoBlock { await session.block(blockUserId) }
                        session.notice = "Denuncia enviada. Gracias por avisar."
                        dismiss()
                    } label: {
                        Text("Enviar")
                    }
                }
            }
        }
        .presentationDetents([.large])
    }
}
