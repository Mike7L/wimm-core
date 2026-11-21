#if os(iOS)
import SwiftUI

/// Root of the iPhone app: the tabs plus "+" and the record button, which stay
/// on every tab. The recording screen covers everything while it is open.
struct ContentView: View {
    @EnvironmentObject var appState: AppState
    @State private var tab: RootTab = .notes
    @State private var showNewTextNote = false

    var body: some View {
        TabView(selection: $tab) {
            NotesTab()
                .rootBar(tab: $tab, showNewTextNote: $showNewTextNote)
                .tag(RootTab.notes)
            NavigationStack {
                IOSPersonalDocumentView()
            }
            .rootBar(tab: $tab, showNewTextNote: $showNewTextNote)
            .tag(RootTab.document)
        }
        .tint(WimmTheme.graphite)
        .fullScreenCover(isPresented: $appState.showCapture) {
            SketchCaptureView(audioRecorder: appState.audioRecorder)
                .environmentObject(appState)
        }
        .background {
            Color.clear.fullScreenCover(item: $appState.callInterruption) { interruption in
                CallInterruptedView(interruption: interruption)
                    .environmentObject(appState)
            }
        }
        .sheet(isPresented: $showNewTextNote) {
            NewTextNoteView()
                .environmentObject(appState)
        }
    }
}

enum RootTab: Hashable, CaseIterable {
    case notes
    case document
    // `.feed` ("Лента") arrives with build 3, when the Mac publishes the review queue.

    var title: String {
        switch self {
        case .notes: L10n.iOS.Tabs.notes
        case .document: L10n.iOS.Tabs.document
        }
    }

    var systemImage: String {
        switch self {
        case .notes: "list.bullet"
        case .document: "doc.text"
        }
    }
}

private extension View {
    /// Hides the system tab bar and keeps the root bar below the tab's content.
    func rootBar(tab: Binding<RootTab>, showNewTextNote: Binding<Bool>) -> some View {
        toolbar(.hidden, for: .tabBar)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                RootBar(tab: tab, showNewTextNote: showNewTextNote)
            }
    }
}

/// Tabs on the left, "+" and the record button on the right.
struct RootBar: View {
    @EnvironmentObject var appState: AppState
    @Binding var tab: RootTab
    @Binding var showNewTextNote: Bool

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 4) {
                ForEach(RootTab.allCases, id: \.self) { item in
                    Button {
                        tab = item
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: item.systemImage)
                                .font(.system(size: 19, weight: .medium))
                            Text(item.title)
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .frame(width: 84, height: 52)
                        .foregroundStyle(tab == item ? WimmTheme.graphite : WimmTheme.secondaryText)
                        .background(tab == item ? WimmTheme.selectedTab : .clear, in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(tab == item ? .isSelected : [])
                }
            }
            .padding(6)
            .background(WimmTheme.card.opacity(0.92), in: Capsule())
            .overlay(Capsule().strokeBorder(WimmTheme.hairline, lineWidth: 1))
            .shadow(color: .black.opacity(0.10), radius: 12, y: 8)

            Spacer(minLength: 0)

            AddToWimmMenu(includesTextAndPaste: true, onNewTextNote: { showNewTextNote = true }) {
                Image(systemName: "plus")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(WimmTheme.graphite)
                    .frame(width: 52, height: 52)
                    .background(WimmTheme.card, in: Circle())
                    .overlay(Circle().strokeBorder(WimmTheme.hairline, lineWidth: 1))
                    .shadow(color: .black.opacity(0.10), radius: 12, y: 8)
            }

            RecordButton(recorder: appState.audioRecorder) {
                appState.showCapture = true
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }
}

/// Cinnabar circle; a recording still running behind a closed screen shows as a waveform.
struct RecordButton: View {
    @ObservedObject var recorder: ReliableRecorder
    let onTap: () -> Void

    private var isRecording: Bool { recorder.isRecording }

    var body: some View {
        Button(action: onTap) {
            Image(systemName: isRecording ? "waveform" : "mic.fill")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(.white)
                .symbolEffect(.variableColor.iterative, isActive: isRecording)
                .frame(width: 64, height: 64)
                .background(WimmTheme.cinnabar, in: Circle())
                .shadow(color: WimmTheme.cinnabar.opacity(0.35), radius: 12, y: 8)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isRecording ? L10n.iOS.Capture.openRecording : L10n.iOS.Capture.record)
    }
}
#endif
