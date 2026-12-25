import ConnectifyCore
import ImageIO
import SwiftUI
import UIKit

/// Pictures already decoded, so that scrolling a chat never decodes on the main thread twice.
@MainActor
final class Pictures {
    static let shared = Pictures()
    private let cache = NSCache<NSString, UIImage>()

    private init() {
        cache.totalCostLimit = 96 * 1024 * 1024
    }

    func ready(_ name: String) -> UIImage? {
        cache.object(forKey: name as NSString)
    }

    func keep(_ image: UIImage, as name: String) {
        cache.setObject(image, forKey: name as NSString, cost: Int(image.size.width * image.size.height * image.scale * image.scale * 4))
    }

    /// The same picture under another id, at every size it was decoded.
    func copy(from old: String, to new: String) {
        for size in MediaImage.sizes {
            if let image = ready("\(old)@\(size)") { keep(image, as: "\(new)@\(size)") }
        }
    }

    func forgetAll() {
        cache.removeAllObjects()
    }

    /// Decodes off the main thread, at the size it will be shown.
    nonisolated static func decode(_ data: Data, maxPixels: CGFloat) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            ]
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            return UIImage(cgImage: image)
        }.value
    }
}

/// A photo of a message: opened from the sealed cache or downloaded, then decoded once.
struct MediaImage: View {
    /// In a bubble, and full screen.
    static let sizes = [900, 2400]

    let item: Payload.Media
    var maxPixels = MediaImage.sizes[0]
    @Environment(AppSession.self) private var session
    @State private var image: UIImage?
    @State private var failed = false

    private var name: String { "\(item.id)@\(maxPixels)" }

    var body: some View {
        ZStack {
            if let image = Pictures.shared.ready(name) ?? image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Rectangle().fill(Color(.tertiarySystemFill))
                if failed {
                    Image(systemName: "photo.badge.exclamationmark").foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
            }
        }
        .task(id: item.id) {
            if let ready = Pictures.shared.ready(name) {
                image = ready
                return
            }
            failed = false
            guard let data = await session.file(item), let decoded = await Pictures.decode(data, maxPixels: CGFloat(maxPixels)) else {
                failed = true
                return
            }
            Pictures.shared.keep(decoded, as: name)
            image = decoded
        }
    }
}
