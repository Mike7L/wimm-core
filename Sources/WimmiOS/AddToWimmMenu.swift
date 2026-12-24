#if os(iOS)
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import VisionKit
import WimmDomain
import WimmInfrastructure

/// The "+" menu: take a photo, pick from the library, scan a document, pick a
/// file. The same menu on the notes list and on the recording screen; every
/// added item is its own note. `onAdded` gets the photos and scans it saved, in
/// order, so the recording screen can place them in its feed.
struct AddToWimmMenu<Label: View>: View {
    @EnvironmentObject var appState: AppState
    /// The list's menu also writes a text note and pastes the clipboard.
    var includesTextAndPaste = false
    var onNewTextNote: () -> Void = {}
    var onAlena: (() -> Void)? = nil
    var onAdded: ([URL]) -> Void = { _ in }
    @ViewBuilder var label: () -> Label

    @State private var selectedItems: [PhotosPickerItem] = []
    @State private var showPhotosPicker = false
    @State private var showCamera = false
    @State private var showFileImporter = false
    @State private var showScanner = false
    @State private var scannedPDF: URL?
    @State private var showAlert = false
    @State private var alertMessage = ""

    private var importableTypes: [UTType] {
        var types: [UTType] = [.pdf, .image, .audio, .plainText]
        types.append(contentsOf: ["md", "docx", "doc"].compactMap { UTType(filenameExtension: $0) })
        return types
    }

    var body: some View {
        Menu {
            Button {
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    showCamera = true
                } else {
                    alert(L10n.iOS.Error.cameraUnavailable)
                }
            } label: {
                SwiftUI.Label(L10n.iOS.Capture.takePhoto, systemImage: "camera")
            }
            Button {
                showPhotosPicker = true
            } label: {
                SwiftUI.Label(L10n.iOS.Capture.photosFromLibrary, systemImage: "photo.on.rectangle")
            }
            Button {
                if VNDocumentCameraViewController.isSupported {
                    showScanner = true
                } else {
                    alert(L10n.iOS.Error.cameraUnavailable)
                }
            } label: {
                SwiftUI.Label(L10n.iOS.Capture.scanDocument, systemImage: "doc.viewfinder")
            }
            Button {
                showFileImporter = true
            } label: {
                SwiftUI.Label(L10n.iOS.Capture.file, systemImage: "folder")
            }
            if let onAlena {
                Button(action: onAlena) { SwiftUI.Label("Алёна", systemImage: "waveform") }
                    .disabled(appState.audioRecorder.isRecording)
            }
            if includesTextAndPaste {
                Divider()
                Button(action: onNewTextNote) {
                    SwiftUI.Label(L10n.iOS.NewNote.title, systemImage: "square.and.pencil")
                }
                Button {
                    Task { await paste() }
                } label: {
                    SwiftUI.Label(L10n.iOS.Capture.paste, systemImage: "doc.on.clipboard")
                }
            }
        } label: {
            label()
        }
        .accessibilityLabel(L10n.iOS.Capture.add)
        .photosPicker(isPresented: $showPhotosPicker, selection: $selectedItems, matching: .images)
        .onChange(of: selectedItems) { _, newItems in
            guard !newItems.isEmpty else { return }
            Task {
                var images: [UIImage] = []
                var originals: [MediaOrigin] = []
                for item in newItems {
                    if let data = try? await item.loadTransferable(type: Data.self),
                       let image = UIImage(data: data) {
                        images.append(image)
                        originals.append(MediaOrigin.read(imageData: data))
                    }
                }
                selectedItems.removeAll()
                let unread = images.count < newItems.count ? L10n.iOS.Error.notSaved : nil
                finish(await appState.importImages(images, originals: originals), unread: unread)
            }
        }
        .sheet(isPresented: $showCamera) {
            CameraPicker { image in
                guard let image else { return }
                Task { finish(await appState.importImages([image])) }
            }
        }
        .fullScreenCover(isPresented: $showScanner) {
            DocumentScannerView(scannedPDF: $scannedPDF)
                .ignoresSafeArea()
        }
        .onChange(of: scannedPDF) { _, newURL in
            guard let url = newURL else { return }
            scannedPDF = nil
            Task {
                let result = await appState.importScannedDocument(url)
                if result.problem == nil { UINotificationFeedbackGenerator().notificationOccurred(.success) }
                finish(result)
            }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: importableTypes,
            allowsMultipleSelection: true
        ) { result in
            guard case .success(let urls) = result else { return }
            Task {
                if let problem = await appState.importFiles(urls).problem { alert(problem) }
            }
        }
        .alert(L10n.iOS.Error.unavailable, isPresented: $showAlert) {
            Button(L10n.Common.ok, role: .cancel) {}
        } message: {
            Text(alertMessage)
        }
    }

    private func paste() async {
        switch await appState.importPasteboard() {
        case .imported:
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        case .empty:
            alert(L10n.iOS.Error.clipboardEmpty)
        case .failed(let problem):
            alert(problem)
        }
    }

    private func finish(_ result: AppState.ImportResult, unread: String? = nil) {
        if !result.saved.isEmpty { onAdded(result.saved) }
        if let problem = result.problem ?? unread { alert(problem) }
    }

    private func alert(_ message: String) {
        alertMessage = message
        showAlert = true
    }
}
#endif
