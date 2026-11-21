#if os(iOS)
import SwiftUI

/// Screen 3: a call closed the recording. The note is saved; after the call a
/// new note starts unless the user taps "Не начинать".
struct CallInterruptedView: View {
    @EnvironmentObject var appState: AppState
    let interruption: CallInterruption

    private typealias C = WimmTheme.Capture
    private static let callGreen = WimmTheme.rgb(0x7FE0A8)

    var body: some View {
        VStack(spacing: 0) {
            if !interruption.callEnded {
                Label {
                    HStack(spacing: 4) {
                        Text(L10n.iOS.Call.inCall)
                        Text("·")
                        Text(timerInterval: interruption.callStartedAt...Date.distantFuture, countsDown: false)
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    }
                } icon: {
                    Image(systemName: "phone.fill")
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Self.callGreen)
                .padding(.horizontal, 14)
                .frame(height: 36)
                .background(WimmTheme.rgb(0x12321F), in: Capsule())
                .padding(.top, 14)
            }

            noteCard
                .padding(.top, 28)

            VStack(spacing: 10) {
                Image(systemName: "checkmark")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(Self.callGreen)
                    .frame(width: 64, height: 64)
                    .background(C.surface, in: Circle())
                    .overlay(Circle().strokeBorder(C.border, lineWidth: 1))
                Text(L10n.iOS.Call.noteSaved)
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(C.text)
            }
            .padding(.top, 40)

            if !interruption.callEnded {
                restartCard
                    .padding(.top, 20)
            }

            Spacer()

            Button {
                appState.callInterruption = nil
            } label: {
                Text(L10n.iOS.Call.toNotes)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(WimmTheme.rgb(0x111315))
                    .frame(maxWidth: .infinity, minHeight: 56)
                    .background(C.text, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.bottom, 16)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(C.background.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }

    private var noteCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if let startedAt = interruption.startedAt {
                    Text(startedAt.formatted(date: .omitted, time: .shortened))
                        .font(.system(size: 12, design: .monospaced))
                }
                Spacer()
                if let duration = interruption.duration, duration > 0 {
                    Text(Duration.seconds(duration).formatted(.time(pattern: .minuteSecond)))
                        .font(.system(size: 12, design: .monospaced))
                }
            }
            .foregroundStyle(WimmTheme.rgb(0x9AA0A6))
            if !interruption.preview.isEmpty {
                Text(interruption.preview)
                    .font(.system(size: 15))
                    .lineSpacing(3)
                    .lineLimit(3)
                    .truncationMode(.head)
                    .foregroundStyle(C.control)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WimmTheme.rgb(0x16191C), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var restartCard: some View {
        let declines = interruption.declinesRestart
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Circle()
                    .fill(declines ? C.time : WimmTheme.cinnabar)
                    .frame(width: 10, height: 10)
                Text(declines ? L10n.iOS.Call.noNewNote : L10n.iOS.Call.newNoteAfterCall)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(C.text)
            }
            Button {
                appState.callInterruption?.declinesRestart.toggle()
            } label: {
                Text(declines ? L10n.iOS.Call.startAfterAll : L10n.iOS.Call.dontStart)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(C.text)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(C.surface, in: Capsule())
                    .overlay(Capsule().strokeBorder(WimmTheme.rgb(0x3A3F45), lineWidth: 1))
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .background(declines ? WimmTheme.rgb(0x121416) : WimmTheme.rgb(0x16191C),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(C.border, lineWidth: 1))
    }
}
#endif
