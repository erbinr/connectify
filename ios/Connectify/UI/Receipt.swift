import ConnectifyCore
import SwiftUI

/// How far a message of mine got.
enum Receipt: Equatable {
    case sending, failed, sent, delivered, read

    /// `readUpTo` and `deliveredUpTo` are those of the member who is furthest behind.
    init(_ message: ChatMessage, readUpTo: Date?, deliveredUpTo: Date?) {
        switch message.delivery {
        case .sending: self = .sending
        case .failed: self = .failed
        case .sent:
            if let readUpTo, readUpTo >= message.createdAt {
                self = .read
            } else if let deliveredUpTo, deliveredUpTo >= message.createdAt {
                self = .delivered
            } else {
                self = .sent
            }
        }
    }

    init(_ message: ChatMessage, in conversation: Conversation, me: String) {
        let others = conversation.members.filter { $0.id != me }
        self.init(message, readUpTo: others.map { $0.lastReadAt ?? .distantPast }.min(), deliveredUpTo: others.map { $0.lastDeliveredAt ?? .distantPast }.min())
    }
}

/// One tick: the server has it. In a circle: it reached the other phone. Filled: read.
struct Ticks: View {
    let receipt: Receipt
    var color: Color = .secondary
    var readColor: Color = .accentColor

    var body: some View {
        Image(systemName: symbol)
            .foregroundStyle(receipt == .failed ? .red : receipt == .read ? readColor : color)
            .contentTransition(.symbolEffect(.replace))
            .animation(.snappy(duration: 0.25), value: receipt)
            .accessibilityLabel(label)
    }

    private var symbol: String {
        switch receipt {
        case .sending: "clock"
        case .failed: "exclamationmark.circle.fill"
        case .sent: "checkmark"
        case .delivered: "checkmark.circle"
        case .read: "checkmark.circle.fill"
        }
    }

    private var label: String {
        switch receipt {
        case .sending: "Enviando"
        case .failed: "No enviado"
        case .sent: "Enviado"
        case .delivered: "Entregado"
        case .read: "Leído"
        }
    }
}
