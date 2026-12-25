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
            .frame(minWidth: height * 0.62, maxWidth: height * 0.84)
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
    @State private var typed = ""

    var body: some View {
        PinTiles(pin: pin, cursor: focused.wrappedValue ? pin.count : nil)
            .accessibilityHidden(true)
            .overlay {
                TextField("", text: $typed)
                    .accessibilityLabel("PIN de tu contacto")
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                    .focused(focused)
                    .foregroundStyle(.clear)
                    .tint(.clear)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .cleaned($typed, into: $pin, Rules.cleanPin)
            }
            .onTapGesture { focused.wrappedValue = true }
    }
}

extension View {
    /// Gives out what is typed already clean, and tidies the field itself only when the typing pauses.
    /// Rewriting a field on every key loses the letters that come in the meantime.
    func cleaned(_ typed: Binding<String>, into value: Binding<String>, _ clean: @escaping (String) -> String) -> some View {
        onChange(of: typed.wrappedValue) { _, text in
            let result = clean(text)
            if result != value.wrappedValue { value.wrappedValue = result }
        }
        .onChange(of: value.wrappedValue, initial: true) { _, result in
            if clean(typed.wrappedValue) != result { typed.wrappedValue = result }
        }
        .task(id: typed.wrappedValue) {
            try? await Task.sleep(for: .milliseconds(400))
            let result = clean(typed.wrappedValue)
            if !Task.isCancelled, result != typed.wrappedValue { typed.wrappedValue = result }
        }
    }
}
