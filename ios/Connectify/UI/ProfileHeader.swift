import ConnectifyCore
import SwiftUI

/// The top of a profile or a group: the picture resting on its own colour.
struct ProfileHeader<Picture: View>: View {
    let color: Color
    let name: String
    let detail: String
    var status: String?
    var lively = false
    @ViewBuilder let picture: () -> Picture

    var body: some View {
        VStack(spacing: 3) {
            picture()
                .overlay(Circle().strokeBorder(Color(.systemGroupedBackground), lineWidth: 5).padding(-5))
                .padding(.top, 56)
                .padding(.bottom, 10)
            Text(name)
                .font(.system(.title, design: .rounded).weight(.bold))
                .multilineTextAlignment(.center)
            Text(detail).foregroundStyle(.secondary)
            if let status {
                Text(status)
                    .font(.footnote)
                    .foregroundStyle(lively ? Color.accentColor : .secondary)
                    .contentTransition(.opacity)
            }
        }
        .frame(maxWidth: .infinity)
        .background(alignment: .top) {
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(color)
                .frame(height: 108)
                .animation(.snappy, value: color)
        }
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
    }
}

/// What is done most with somebody, one touch away.
struct QuickAction: View {
    let title: String
    let symbol: String
    var on = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 20, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                    .frame(height: 24)
                Text(title).font(.system(.caption, design: .rounded).weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(on ? .white : .accentColor)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(on ? Theme.brand : Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .animation(.snappy(duration: 0.2), value: on)
        }
        .buttonStyle(PressStyle())
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
