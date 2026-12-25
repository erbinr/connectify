import ConnectifyCore
import SwiftUI

/// A PIN, one tile per character. Letters are filled and numbers are not: read aloud or copied by
/// eye, that is what tells O from 0 and I from 1.
struct PinTiles: View {
    let pin: String
    var height: CGFloat = 56
    /// The tile waiting for a character, when typing.
    var cursor: Int?

    var body: some View {
        let characters = Array(pin)
        HStack(spacing: height * 0.13) {
            ForEach(0..<Rules.pinLength, id: \.self) { index in
                tile(index < characters.count ? characters[index] : nil, waiting: cursor == index)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("PIN \(characters.map(String.init).joined(separator: " "))")
    }

    private func tile(_ character: Character?, waiting: Bool) -> some View {
        let letter = character?.isLetter == true
        let shape = RoundedRectangle(cornerRadius: height * 0.28, style: .continuous)
        return Text(character.map(String.init) ?? " ")
            .font(.system(size: height * 0.5, weight: .bold, design: .rounded))
            .foregroundStyle(letter ? .white : .primary)
            .contentTransition(.numericText())
            .frame(maxWidth: height * 0.84)
            .frame(height: height)
            .background(letter ? Theme.brand : Color(.tertiarySystemFill), in: shape)
            .overlay { shape.strokeBorder(Color.accentColor, lineWidth: waiting ? 2 : 0) }
            .animation(.snappy(duration: 0.2), value: character)
            .animation(.snappy(duration: 0.15), value: waiting)
    }
}

/// The same tiles, to type into. The real field is underneath, so paste and VoiceOver work as always.
struct PinField: View {
    @Binding var pin: String
    var focused: FocusState<Bool>.Binding

    var body: some View {
        PinTiles(pin: pin, cursor: focused.wrappedValue ? pin.count : nil)
            .accessibilityHidden(true)
            .overlay {
                TextField("PIN de tu contacto", text: $pin)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                    .focused(focused)
                    .foregroundStyle(.clear)
                    .tint(.clear)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onChange(of: pin) { _, value in
                        let clean = Rules.cleanPin(value)
                        if clean != value { pin = clean }
                    }
            }
            .onTapGesture { focused.wrappedValue = true }
    }
}
