#if os(iOS)
import Combine
import SwiftUI

/// Root of the iPhone app: the tabs plus "+" and the record button, which stay
/// on every tab. The recording screen covers everything while it is open.
struct ContentView: View {
    @EnvironmentObject var appState: AppState
    @State private var showNewTextNote = false
    @State private var showAlena = false

    var body: some View {
        TabView(selection: $appState.rootTab) {
            NotesTab()
                .rootBar(tab: $appState.rootTab, showNewTextNote: $showNewTextNote, showAlena: $showAlena)
                .tag(RootTab.notes)
            NavigationStack {
                IOSPersonalDocumentView()
            }
            .rootBar(tab: $appState.rootTab, showNewTextNote: $showNewTextNote, showAlena: $showAlena)
            .tag(RootTab.document)
            NavigationStack {
                FeedView(feed: appState.documentFeed)
            }
            .rootBar(tab: $appState.rootTab, showNewTextNote: $showNewTextNote, showAlena: $showAlena)
            .tag(RootTab.feed)
        }
        .tint(WimmTheme.graphite)
        .fullScreenCover(isPresented: $appState.showCapture) {
            SketchCaptureView(audioRecorder: appState.audioRecorder)
                .environmentObject(appState)
                // The level meter and speech detector run only while this is open.
                .onAppear { appState.audioRecorder.setCaptureScreenVisible(true) }
                .onDisappear { appState.audioRecorder.setCaptureScreenVisible(false) }
        }
        .background {
            Color.clear.fullScreenCover(item: $appState.callInterruption) { interruption in
                CallInterruptedView(interruption: interruption)
                    .environmentObject(appState)
            }
        }
        .task { await appState.documentFeed.reload(refresh: false) }
        .sheet(isPresented: $showAlena) {
            IOSAlenaView().environmentObject(appState)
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
    case feed

    var title: String {
        switch self {
        case .notes: L10n.iOS.Tabs.notes
        case .document: L10n.iOS.Tabs.document
        case .feed: L10n.iOS.Tabs.feed
        }
    }

    var systemImage: String {
        switch self {
        case .notes: "list.bullet"
        case .document: "doc.text"
        case .feed: "tray"
        }
    }
}

private extension View {
    /// Hides the system tab bar and keeps the root bar below the tab's content.
    func rootBar(tab: Binding<RootTab>, showNewTextNote: Binding<Bool>, showAlena: Binding<Bool>) -> some View {
        toolbar(.hidden, for: .tabBar)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                RootBar(tab: tab, showNewTextNote: showNewTextNote, showAlena: showAlena)
            }
    }
}

/// Tabs on the left, "+" and the record button on the right.
struct RootBar: View {
    @EnvironmentObject var appState: AppState
    @Binding var tab: RootTab
    @Binding var showNewTextNote: Bool
    @Binding var showAlena: Bool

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
                                .overlay(alignment: .topTrailing) {
                                    if item == .feed { FeedBadge(feed: appState.documentFeed) }
                                }
                            Text(item.title)
                                .font(.system(size: 10, weight: .semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .frame(width: 60, height: 52)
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

            AddToWimmMenu(includesTextAndPaste: true, onNewTextNote: { showNewTextNote = true }, onAlena: { showAlena = true }) {
                Image(systemName: "plus")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(WimmTheme.graphite)
                    .frame(width: 52, height: 52)
                    .background(WimmTheme.card, in: Circle())
                    .overlay(Circle().strokeBorder(WimmTheme.hairline, lineWidth: 1))
                    .shadow(color: .black.opacity(0.10), radius: 12, y: 8)
            }

            RecordButton(recorder: appState.audioRecorder) {
                if !appState.audioRecorder.isRecording { appState.replyAnchor = nil }
                appState.showCapture = true
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }
}

/// Questions plus unread changes on the "Лента" tab (decision 18).
private struct FeedBadge: View {
    @ObservedObject var feed: DocumentFeedModel

    var body: some View {
        if feed.badgeCount > 0 {
            Text(feed.badgeCount > 99 ? "99+" : "\(feed.badgeCount)")
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .padding(.horizontal, 4)
                .frame(minWidth: 16, minHeight: 16)
                .background(WimmTheme.cobalt, in: Capsule())
                .offset(x: 12, y: -6)
                .accessibilityLabel("\(feed.badgeCount)")
        }
    }
}

/// Cinnabar circle; a recording still running behind a closed screen shows as a waveform.
struct RecordButton: View {
    let recorder: ReliableRecorder
    let onTap: () -> Void
    /// Only `isRecording`: observing the whole recorder redrew the button with
    /// every level and live-text change.
    @State private var isRecording: Bool

    init(recorder: ReliableRecorder, onTap: @escaping () -> Void) {
        self.recorder = recorder
        self.onTap = onTap
        _isRecording = State(initialValue: recorder.isRecording)
    }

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
        .onReceive(recorder.$isRecording.removeDuplicates()) { isRecording = $0 }
    }
}
#endif
