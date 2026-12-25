#if os(iOS)
import SwiftUI

/// Compact inline save status indicator without background for chat messages.
/// Shows saving/saved states with minimal visual footprint.
struct InlineSaveStatusIndicator: View {
    let isSaved: Bool
    let textColor: Color
    
    var body: some View {
        Image(systemName: iconName)
            .font(.system(size: 10))
            .foregroundColor(textColor.opacity(0.6))
            .symbolEffect(.pulse, options: .repeating, isActive: !isSaved)
            .accessibilityLabel(accessibilityLabel)
    }
    
    private var iconName: String {
        isSaved ? "checkmark.icloud.fill" : "icloud.and.arrow.up"
    }
    
    private var accessibilityLabel: String {
        isSaved ? L10n.iOS.SaveStatus.accessibilitySaved : L10n.iOS.SaveStatus.accessibilitySaving
    }
}

#Preview("Inline Indicators") {
    VStack(spacing: 20) {
        HStack {
            Text("Message")
            Spacer()
            InlineSaveStatusIndicator(isSaved: false, textColor: .primary)
            Text("10:30 AM")
                .font(.caption2)
        }
        .padding()
        .background(Color.blue)
        
        HStack {
            Text("Message")
            Spacer()
            InlineSaveStatusIndicator(isSaved: true, textColor: .white)
            Text("10:30 AM")
                .font(.caption2)
                .foregroundColor(.white)
        }
        .padding()
        .background(Color.gray.opacity(0.3))
    }
    .padding()
}
#endif
