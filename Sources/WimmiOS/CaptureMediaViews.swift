#if os(iOS)
import PDFKit
import SwiftUI
import UIKit
import WimmDocumentUI

/// A photo or a scan's first page as a tile in the recording feed.
struct CaptureMediaThumb: View {
    let media: CaptureFeedMedia
    let size: CGSize

    @State private var image: UIImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(WimmTheme.Capture.surface)
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: media.isDocument ? "doc.text" : "photo")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(WimmTheme.Capture.time)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityHidden(true)
        .task(id: media.url) {
            let pixels = CGSize(width: size.width * UIScreen.main.scale, height: size.height * UIScreen.main.scale)
            let url = media.url
            let isDocument = media.isDocument
            image = await Task.detached(priority: .utility) {
                isDocument
                    ? PDFDocument(url: url)?.page(at: 0)?.thumbnail(of: pixels, for: .mediaBox)
                    : ImageDownsampler.image(at: url, maxPixel: max(pixels.width, pixels.height))
            }.value
        }
    }
}

/// All photos and scans of one feed row.
struct CaptureMediaGroupSheet: View {
    let group: CaptureFeedGroup
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 6)], spacing: 6) {
                    ForEach(group.items) { item in
                        CaptureMediaThumb(media: item, size: CGSize(width: 110, height: 110))
                    }
                }
                .padding(16)
            }
            .background(WimmTheme.Capture.background)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.Common.done) { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
    }
}
#endif
