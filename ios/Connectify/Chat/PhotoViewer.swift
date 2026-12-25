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
    @State private var zoomed = false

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
            Color.black.opacity(Double(max(0.3, 1 - pull / 400)))
            TabView(selection: $page) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    ZoomablePhoto(item: item, zoomed: $zoomed).tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: items.count > 1 ? .automatic : .never))
            .offset(y: pull)
            .scaleEffect(1 - min(0.2, pull / 1500))
        }
        .ignoresSafeArea()
        .presentationBackground(.clear)
        .simultaneousGesture(
            DragGesture(minimumDistance: 30)
                .onChanged { value in
                    // With the photo enlarged, dragging moves it around instead.
                    if !zoomed, value.translation.height > 0, abs(value.translation.width) < 60 { pull = value.translation.height }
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

/// The whole photo, with the system's own zoom: pinch, double tap, drag around and bounce.
private struct ZoomablePhoto: View {
    let item: Payload.Media
    @Binding var zoomed: Bool
    @Environment(AppSession.self) private var session
    @State private var image: UIImage?
    @State private var failed = false

    private var name: String { "\(item.id)@\(MediaImage.sizes[1])" }

    var body: some View {
        ZStack {
            // What the bubble already had, until the sharp one is ready.
            if let image = image ?? Pictures.shared.ready(name) ?? Pictures.shared.ready("\(item.id)@\(MediaImage.sizes[0])") {
                ZoomScroll(image: image, zoomed: $zoomed)
            } else if failed {
                ContentUnavailableView("No se pudo abrir la foto", systemImage: "photo.badge.exclamationmark").environment(\.colorScheme, .dark)
            } else {
                ProgressView().tint(.white)
            }
        }
        .task(id: item.id) {
            guard Pictures.shared.ready(name) == nil else { return }
            guard let data = await session.file(item), let decoded = await Pictures.decode(data, maxPixels: CGFloat(MediaImage.sizes[1])) else {
                failed = true
                return
            }
            Pictures.shared.keep(decoded, as: name)
            image = decoded
        }
    }
}

private struct ZoomScroll: UIViewRepresentable {
    let image: UIImage
    @Binding var zoomed: Bool

    func makeCoordinator() -> Coordinator { Coordinator(zoomed: $zoomed) }

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = CenteringScrollView()
        scroll.delegate = context.coordinator
        scroll.maximumZoomScale = 5
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.backgroundColor = .clear
        scroll.picture.contentMode = .scaleAspectFit
        scroll.addSubview(scroll.picture)
        let twice = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTap))
        twice.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(twice)
        return scroll
    }

    func updateUIView(_ scroll: UIScrollView, context: Context) {
        guard let scroll = scroll as? CenteringScrollView, scroll.picture.image !== image else { return }
        scroll.picture.image = image
        scroll.setNeedsLayout()
    }

    final class CenteringScrollView: UIScrollView {
        let picture = UIImageView()
        private var laidOut = CGSize.zero

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let size = picture.image?.size, size.width > 0, size.height > 0, bounds.width > 0 else { return }
            if zoomScale == 1 {
                // At rest the picture never leaves the panel to the pages and to the pull that closes.
                isScrollEnabled = false
                let scale = min(bounds.width / size.width, bounds.height / size.height)
                laidOut = CGSize(width: size.width * scale, height: size.height * scale)
                picture.frame.size = laidOut
                contentSize = laidOut
            } else {
                isScrollEnabled = true
            }
            picture.center = CGPoint(x: max(contentSize.width, bounds.width) / 2, y: max(contentSize.height, bounds.height) / 2)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIScrollViewDelegate {
        @Binding var zoomed: Bool

        init(zoomed: Binding<Bool>) { _zoomed = zoomed }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { (scrollView as? CenteringScrollView)?.picture }

        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            zoomed = scale > 1.01
        }

        @objc func doubleTap(_ tap: UITapGestureRecognizer) {
            guard let scroll = tap.view as? CenteringScrollView else { return }
            if scroll.zoomScale > 1 {
                scroll.setZoomScale(1, animated: true)
            } else {
                let point = tap.location(in: scroll.picture)
                let size = CGSize(width: scroll.bounds.width / 2.5, height: scroll.bounds.height / 2.5)
                scroll.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), animated: true)
            }
        }
    }
}
