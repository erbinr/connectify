import ConnectifyCore
import Photos
import SwiftUI

/// Photos of one message, full screen. Swipe between them, pinch to zoom, drag down to close.
struct PhotoViewer: View {
    struct Selection: Identifiable {
        var message: ChatMessage
        var index: Int
        var id: String { message.id }
    }

    let selection: Selection
    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var page: Int
    @State private var pull: CGFloat = 0

    init(selection: Selection) {
        self.selection = selection
        _page = State(initialValue: selection.index)
    }

    private var items: [Payload.Media] {
        if case .photos(let items, _) = selection.message.body { return items }
        return []
    }

    var body: some View {
        ZStack {
            Color.black.opacity(Double(max(0.3, 1 - pull / 400))).ignoresSafeArea()
            TabView(selection: $page) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    ZoomablePhoto(item: item).tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: items.count > 1 ? .automatic : .never))
            .offset(y: pull)
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 30)
                .onChanged { value in
                    if value.translation.height > 0, abs(value.translation.width) < 60 { pull = value.translation.height }
                }
                .onEnded { _ in
                    if pull > 120 { dismiss() } else { withAnimation(.snappy) { pull = 0 } }
                }
        )
        .overlay(alignment: .top) {
            HStack {
                Button { dismiss() } label: { Image(systemName: "xmark").font(.headline).padding(10).background(.ultraThinMaterial, in: Circle()) }
                    .accessibilityLabel("Cerrar")
                Spacer()
                if !selection.message.ephemeral, items.indices.contains(page) {
                    Button { Task { await save(items[page]) } } label: { Image(systemName: "square.and.arrow.down").font(.headline).padding(10).background(.ultraThinMaterial, in: Circle()) }
                        .accessibilityLabel("Guardar en Fotos")
                }
            }
            .padding()
            .environment(\.colorScheme, .dark)
        }
        .statusBarHidden()
    }

    private func save(_ item: Payload.Media) async {
        guard let data = await session.file(item) else { return }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            session.notice = "Permite guardar fotos en Ajustes para usar esto."
            return
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
            }
            session.notice = "Guardada en Fotos"
        } catch {
            session.notice = "No se pudo guardar la foto."
        }
    }
}

private struct ZoomablePhoto: View {
    let item: Payload.Media
    @State private var scale: CGFloat = 1
    @State private var settled: CGFloat = 1

    var body: some View {
        Color.clear
            .overlay(MediaImage(item: item, maxPixels: 2400).scaledToFit())
            .scaleEffect(scale)
            .gesture(
                MagnifyGesture()
                    .onChanged { scale = max(1, min(5, settled * $0.magnification)) }
                    .onEnded { _ in settled = scale }
            )
            .onTapGesture(count: 2) {
                withAnimation(.snappy) {
                    scale = scale > 1 ? 1 : 2.5
                    settled = scale
                }
            }
    }
}
