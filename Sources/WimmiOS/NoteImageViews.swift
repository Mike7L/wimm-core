#if os(iOS)
import SwiftUI
import UIKit
import ImageIO

/// Decodes images at a bounded pixel size so list rows and detail cards
/// never hold full-resolution HEIC/JPEG bitmaps in memory.
enum ImageDownsampler {
    static func image(at url: URL, maxPixel: CGFloat) -> UIImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else { return nil }
        let thumbnailOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ] as CFDictionary
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

/// Decoded list thumbnails (photos and scan pages), so a row scrolled back
/// into view shows its picture without decoding the file again. The key holds
/// the path, the file's modification date and the pixel size: a rewritten
/// file never meets an old entry. Main actor only; decoding stays detached.
@MainActor
enum NoteThumbnailCache {
    private final class Entry {
        let image: UIImage?
        let pageCount: Int?

        init(image: UIImage?, pageCount: Int?) {
            self.image = image
            self.pageCount = pageCount
        }
    }

    private static let cache: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.countLimit = 400
        cache.totalCostLimit = 48 * 1024 * 1024
        return cache
    }()

    /// Nil when the file is missing: nothing is cached for it.
    static func key(for url: URL, maxPixel: CGFloat) -> String? {
        guard let date = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        else { return nil }
        return "\(url.path)|\(date.timeIntervalSinceReferenceDate)|\(Int(maxPixel.rounded()))"
    }

    static func image(forKey key: String) -> UIImage? {
        cache.object(forKey: key as NSString)?.image
    }

    static func store(_ image: UIImage, forKey key: String) {
        cache.setObject(Entry(image: image, pageCount: nil), forKey: key as NSString, cost: cost(of: image))
    }

    /// A scan's first page and its page count, as the list's scan square shows them.
    static func scanPage(forKey key: String) -> (image: UIImage?, pageCount: Int?)? {
        guard let entry = cache.object(forKey: key as NSString) else { return nil }
        return (entry.image, entry.pageCount)
    }

    static func storeScanPage(_ image: UIImage?, pageCount: Int?, forKey key: String) {
        cache.setObject(Entry(image: image, pageCount: pageCount), forKey: key as NSString,
                        cost: image.map(cost(of:)) ?? 64)
    }

    private static func cost(of image: UIImage) -> Int {
        guard let cgImage = image.cgImage else { return 64 }
        return max(64, cgImage.bytesPerRow * cgImage.height)
    }
}

/// Small async-loaded photo thumbnail used in the journal list.
struct NoteThumbnailView: View {
    let url: URL
    let side: CGFloat

    @State private var image: UIImage?
    /// The file `image` was decoded from: a row that reappears keeps it.
    @State private var loadedURL: URL?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(.tertiarySystemGroupedBackground))
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "photo")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .task(id: url) {
            if image != nil, loadedURL == url { return }
            let target = side * UIScreen.main.scale
            let key = NoteThumbnailCache.key(for: url, maxPixel: target)
            if let key, let cached = NoteThumbnailCache.image(forKey: key) {
                image = cached
                loadedURL = url
                return
            }
            let path = url
            let decoded = await Task.detached(priority: .utility) {
                ImageDownsampler.image(at: path, maxPixel: target)
            }.value
            if let decoded, let key { NoteThumbnailCache.store(decoded, forKey: key) }
            image = decoded
            loadedURL = url
        }
    }
}

/// Fullscreen photo viewer with pinch/double-tap zoom.
struct PhotoViewerScreen: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?

    var body: some View {
        NavigationStack {
            Group {
                if let image {
                    ZoomableImageView(image: image)
                        .ignoresSafeArea()
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L10n.iOS.Capture.done) {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
                ToolbarItem(placement: .topBarLeading) {
                    ShareLink(item: url)
                }
            }
            .toolbarBackground(.black.opacity(0.6), for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
        .task {
            let path = url
            image = await Task.detached(priority: .userInitiated) {
                ImageDownsampler.image(at: path, maxPixel: 2600)
            }.value
        }
    }
}

/// UIScrollView wrapper: SwiftUI still has no built-in pinch-zoom container.
private struct ZoomableImageView: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> UIScrollView {
        let scrollView = UIScrollView()
        scrollView.delegate = context.coordinator
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 5
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.bouncesZoom = true
        scrollView.backgroundColor = .black

        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFit
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.isUserInteractionEnabled = true
        scrollView.addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
            imageView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),
            imageView.centerXAnchor.constraint(equalTo: scrollView.contentLayoutGuide.centerXAnchor),
            imageView.centerYAnchor.constraint(equalTo: scrollView.contentLayoutGuide.centerYAnchor)
        ])
        context.coordinator.imageView = imageView

        let doubleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDoubleTap(_:))
        )
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)
        return scrollView
    }

    func updateUIView(_ uiView: UIScrollView, context: Context) {
        context.coordinator.imageView?.image = image
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            imageView
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let scrollView = gesture.view as? UIScrollView else { return }
            if scrollView.zoomScale > scrollView.minimumZoomScale {
                scrollView.setZoomScale(scrollView.minimumZoomScale, animated: true)
            } else {
                let point = gesture.location(in: imageView)
                let size = scrollView.bounds.size
                let scale: CGFloat = 2.5
                let zoomRect = CGRect(
                    x: point.x - size.width / (2 * scale),
                    y: point.y - size.height / (2 * scale),
                    width: size.width / scale,
                    height: size.height / scale
                )
                scrollView.zoom(to: zoomRect, animated: true)
            }
        }
    }
}
#endif
