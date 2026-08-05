import CoreGraphics
import Foundation
import SwiftUI

#if os(macOS)
import AppKit
public typealias PlatformImage = NSImage
public typealias PlatformColor = NSColor
#else
import UIKit
public typealias PlatformImage = UIImage
public typealias PlatformColor = UIColor
#endif

extension PlatformColor {
    /// The colour the spoken word is painted with on a PDF page. Used as a
    /// `PDFAnnotation(.highlight)` colour (see `PDFHighlightLayer`), which
    /// PDFKit composites over the page, so it needs an alpha low enough for
    /// the glyphs underneath to stay readable.
    static var hearsayHighlight: PlatformColor {
        #if os(macOS)
        return NSColor.controlAccentColor.withAlphaComponent(0.45)
        #else
        return UIColor.tintColor.withAlphaComponent(0.45)
        #endif
    }
}

extension PlatformImage {
    /// The backing `CGImage`, which is what Vision wants. `UIImage` hands one
    /// over directly; `NSImage` is a container of representations and has to be
    /// asked to produce one.
    var cgImageForRecognition: CGImage? {
        #if os(macOS)
        return cgImage(forProposedRect: nil, context: nil, hints: nil)
        #else
        return cgImage
        #endif
    }
}

extension Image {
    /// Cross-platform initialiser so call sites don't need `#if os(...)`.
    init(platformImage: PlatformImage) {
        #if os(macOS)
        self.init(nsImage: platformImage)
        #else
        self.init(uiImage: platformImage)
        #endif
    }
}

/// Small image helpers used to build book covers (target: a JPEG well under
/// the ~200 KB budget the `Book.coverData` field documents).
enum CoverImage {
    static let maxDimension: CGFloat = 640
    static let compressionQuality: CGFloat = 0.72

    /// Down-scales `image` so its longest side is at most `maxDimension`.
    static func downscaled(_ image: PlatformImage, maxDimension: CGFloat = maxDimension) -> PlatformImage {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return image }
        let longest = max(size.width, size.height)
        guard longest > maxDimension else { return image }
        let scale = maxDimension / longest
        let target = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())

        #if os(macOS)
        let output = NSImage(size: target)
        output.lockFocus()
        image.draw(in: CGRect(origin: .zero, size: target),
                   from: CGRect(origin: .zero, size: size),
                   operation: .copy,
                   fraction: 1.0)
        output.unlockFocus()
        return output
        #else
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        #endif
    }

    static func jpegData(from image: PlatformImage, quality: CGFloat = compressionQuality) -> Data? {
        #if os(macOS)
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .jpeg, properties: [.compressionFactor: quality])
        #else
        return image.jpegData(compressionQuality: quality)
        #endif
    }

    /// Normalises arbitrary image data (e.g. an EPUB cover) into a small JPEG.
    static func normalizedCover(from data: Data) -> Data? {
        guard let image = PlatformImage(data: data) else { return nil }
        return jpegData(from: downscaled(image))
    }

    static func image(from data: Data) -> PlatformImage? {
        PlatformImage(data: data)
    }
}
