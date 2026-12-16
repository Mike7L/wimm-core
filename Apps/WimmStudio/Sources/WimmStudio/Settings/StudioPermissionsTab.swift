import AppKit
import ApplicationServices
import AVFoundation
import CoreLocation
import Photos
import Speech
import SwiftUI

private enum PermissionStatus {
    case allowed, limited, notRequested, denied, restricted, needsSettings, unknown

    var title: String {
        switch self {
        case .allowed: "Разрешено"
        case .limited: "Ограниченный доступ"
        case .notRequested: "Не запрошено"
        case .denied: "Запрещено"
        case .restricted: "Ограничено системой"
        case .needsSettings: "Нет доступа"
        case .unknown: "Статус неизвестен"
        }
    }

    var symbol: String {
        switch self {
        case .allowed: "checkmark.circle.fill"
        case .limited, .restricted: "exclamationmark.circle"
        case .notRequested, .needsSettings: "circle"
        case .denied: "xmark.circle"
        case .unknown: "questionmark.circle"
        }
    }

    var color: Color {
        switch self {
        case .allowed: .green
        case .limited, .restricted: .orange
        default: .secondary
        }
    }

    var actionTitle: String? {
        switch self {
        case .allowed, .restricted: nil
        case .notRequested: "Разрешить…"
        default: "Открыть настройки"
        }
    }

    init(_ status: AVAuthorizationStatus) {
        switch status {
        case .authorized: self = .allowed
        case .notDetermined: self = .notRequested
        case .denied: self = .denied
        case .restricted: self = .restricted
        @unknown default: self = .unknown
        }
    }
}

private enum StudioPermission: CaseIterable, Identifiable {
    case microphone, screenCapture, accessibility, camera, photos, location, speech

    var id: Self { self }

    var title: String {
        switch self {
        case .microphone: "Микрофон"
        case .screenCapture: "Запись экрана и звука"
        case .accessibility: "Универсальный доступ"
        case .camera: "Камера"
        case .photos: "Фото"
        case .location: "Службы геолокации"
        case .speech: "Распознавание речи"
        }
    }

    var detail: String {
        switch self {
        case .microphone: "Записывает голосовые заметки."
        case .screenCapture: "Сохраняет снимки экрана и записывает звук Mac, если включена эта функция."
        case .accessibility: "Вставляет текст заметки в активное приложение по твоей команде."
        case .camera: "Показывает тебя в зеркале во время разговора с «Другом»."
        case .photos: "Показывает фотографии для вечернего дневника."
        case .location: "Сохраняет место создания заметки."
        case .speech: "Нужно только для распознавания через Apple Speech."
        }
    }

    var symbol: String {
        switch self {
        case .microphone: "mic"
        case .screenCapture: "record.circle"
        case .accessibility: "accessibility"
        case .camera: "camera"
        case .photos: "photo.on.rectangle"
        case .location: "location"
        case .speech: "waveform"
        }
    }

    private var settingsAnchor: String {
        switch self {
        case .microphone: "Privacy_Microphone"
        case .screenCapture: "Privacy_ScreenCapture"
        case .accessibility: "Privacy_Accessibility"
        case .camera: "Privacy_Camera"
        case .photos: "Privacy_Photos"
        case .location: "Privacy_LocationServices"
        case .speech: "Privacy_SpeechRecognition"
        }
    }

    @MainActor
    func status(location: CLLocationManager) -> PermissionStatus {
        switch self {
        case .microphone: return PermissionStatus(AVCaptureDevice.authorizationStatus(for: .audio))
        case .screenCapture: return CGPreflightScreenCaptureAccess() ? .allowed : .needsSettings
        case .accessibility: return AXIsProcessTrusted() ? .allowed : .needsSettings
        case .camera: return PermissionStatus(AVCaptureDevice.authorizationStatus(for: .video))
        case .photos:
            switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
            case .authorized: return .allowed
            case .limited: return .limited
            case .notDetermined: return .notRequested
            case .denied: return .denied
            case .restricted: return .restricted
            @unknown default: return .unknown
            }
        case .location:
            switch location.authorizationStatus {
            case .authorizedAlways, .authorizedWhenInUse: return .allowed
            case .notDetermined: return .notRequested
            case .denied: return .denied
            case .restricted: return .restricted
            @unknown default: return .unknown
            }
        case .speech:
            switch SFSpeechRecognizer.authorizationStatus() {
            case .authorized: return .allowed
            case .notDetermined: return .notRequested
            case .denied: return .denied
            case .restricted: return .restricted
            @unknown default: return .unknown
            }
        }
    }

    @MainActor
    func request(location: CLLocationManager) async {
        switch self {
        case .microphone: _ = await AVCaptureDevice.requestAccess(for: .audio)
        case .camera: _ = await AVCaptureDevice.requestAccess(for: .video)
        case .photos: _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        case .location: location.requestWhenInUseAuthorization()
        case .speech:
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                SFSpeechRecognizer.requestAuthorization { _ in continuation.resume() }
            }
        case .screenCapture, .accessibility: openSettings()
        }
    }

    @MainActor
    func openSettings() {
        // Register Wimm with macOS on the user's first click so it appears in the list.
        switch self {
        case .screenCapture:
            if CGRequestScreenCaptureAccess() { return }
        case .accessibility:
            let options = ["AXTrustedCheckOptionPrompt": true]
            if AXIsProcessTrustedWithOptions(options as CFDictionary) { return }
        default:
            break
        }
        let pane = "x-apple.systempreferences:com.apple.preference.security"
        if let url = URL(string: "\(pane)?\(settingsAnchor)"), NSWorkspace.shared.open(url) { return }
        if let url = URL(string: pane) { NSWorkspace.shared.open(url) }
    }
}

@MainActor
@Observable
private final class StudioPermissions: NSObject, CLLocationManagerDelegate {
    private let location = CLLocationManager()
    private(set) var statuses: [StudioPermission: PermissionStatus] = [:]
    private(set) var working: StudioPermission?

    override init() {
        super.init()
        location.delegate = self
    }

    func refresh() {
        let current = Dictionary(uniqueKeysWithValues: StudioPermission.allCases.map { ($0, $0.status(location: location)) })
        if current != statuses { statuses = current }
    }

    func activate(_ permission: StudioPermission) async {
        guard working == nil else { return }
        let status = permission.status(location: location)
        guard status.actionTitle != nil else {
            refresh()
            return
        }
        working = permission
        defer { working = nil }
        if status == .notRequested {
            await permission.request(location: location)
        } else {
            permission.openSettings()
        }
        refresh()
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated {
            statuses[.location] = StudioPermission.location.status(location: location)
        }
    }
}

struct StudioPermissionsTab: View {
    @State private var permissions = StudioPermissions()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("Системные разрешения")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                let allowed = permissions.statuses.values.filter { $0 == .allowed }.count
                Text("Выдано разрешений: \(allowed) из \(StudioPermission.allCases.count)")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .padding(.bottom, 4)

                ForEach(StudioPermission.allCases) { permission in
                    permissionRow(permission, status: permissions.statuses[permission] ?? .unknown)
                }

                Text("После изменения доступа к экрану macOS может попросить перезапустить Wimm.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { permissions.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissions.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            permissions.refresh()
        }
    }

    private func permissionRow(_ permission: StudioPermission, status: PermissionStatus) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: permission.symbol)
                .font(.system(size: 17, weight: .medium))
                .frame(width: 34, height: 34)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(permission.title).font(.headline)
                Text(permission.detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)

            VStack(alignment: .trailing, spacing: 6) {
                Label(status.title, systemImage: status.symbol)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(status.color)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(status.color.opacity(0.10), in: Capsule())
                    .fixedSize()
                if let title = status.actionTitle {
                    Button(title) { Task { await permissions.activate(permission) } }
                        .disabled(permissions.working != nil)
                        .accessibilityLabel("\(title) — \(permission.title)")
                }
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(status == .allowed ? Color.green.opacity(0.55) : Color.secondary.opacity(0.22))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// Light mode hosts the same tab without loading the full Settings window.
@MainActor
enum StudioPermissionsWindow {
    private static var window: NSWindow?

    static func show() {
        if window == nil {
            let host = NSHostingController(rootView: StudioPermissionsTab())
            host.sizingOptions = []
            let made = NSWindow(contentViewController: host)
            made.title = "Разрешения Wimm"
            made.styleMask = [.titled, .closable, .resizable]
            made.isReleasedWhenClosed = false
            made.contentMinSize = NSSize(width: 460, height: 350)
            made.setContentSize(NSSize(width: 540, height: 680))
            made.center()
            window = made
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
