import PhotosUI
import SwiftUI
import UIKit

/// A photo ready to send: reduced and drawn again, so nothing the camera wrote (place, device,
/// date) travels with it.
struct PreparedPhoto: Sendable, Identifiable {
    let id = UUID()
    var jpeg: Data
    var width: Int
    var height: Int
    /// Small, for the tray over the keyboard: drawing the full photo there stalls the typing.
    var thumbnail: UIImage?
}

enum ImageTools {
    /// Draws the picture again at most `maxSide` wide or tall and encodes that. Only pixels survive.
    static func prepare(_ data: Data, maxSide: CGFloat = 2048, quality: CGFloat = 0.82) -> PreparedPhoto? {
        guard let image = UIImage(data: data) else { return nil }
        return prepare(image, maxSide: maxSide, quality: quality)
    }

    static func prepare(_ image: UIImage, maxSide: CGFloat = 2048, quality: CGFloat = 0.82) -> PreparedPhoto? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(1, maxSide / max(size.width, size.height))
        let target = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let drawn = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        guard let jpeg = drawn.jpegData(compressionQuality: quality) else { return nil }
        let thumbnail = drawn.preparingThumbnail(of: CGSize(width: 240 * target.width / min(target.width, target.height), height: 240 * target.height / min(target.width, target.height)))
        return PreparedPhoto(jpeg: jpeg, width: Int(target.width), height: Int(target.height), thumbnail: thumbnail)
    }

    /// A square profile photo, small enough for the server's limit.
    static func avatar(_ data: Data) -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        let side = min(image.size.width, image.size.height)
        guard side > 0 else { return nil }
        let target = CGSize(width: 640, height: 640)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let scale = 640 / side
        let drawn = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            let width = image.size.width * scale
            let height = image.size.height * scale
            image.draw(in: CGRect(x: (640 - width) / 2, y: (640 - height) / 2, width: width, height: height))
        }
        return drawn.jpegData(compressionQuality: 0.8)
    }

    static func load(_ items: [PhotosPickerItem]) async -> [PreparedPhoto] {
        var photos: [PreparedPhoto] = []
        for item in items {
            guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
            let prepared = await Task.detached(priority: .userInitiated) { prepare(data) }.value
            if let prepared { photos.append(prepared) }
        }
        return photos
    }
}
