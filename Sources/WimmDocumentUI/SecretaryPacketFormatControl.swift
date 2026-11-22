import SwiftUI
import WimmSecretary

/// Chooses how a packet is sent to the model (`SecretaryPacketFormat`).
public struct SecretaryPacketFormatControl: View {
    @Binding private var format: SecretaryPacketFormat

    public init(format: Binding<SecretaryPacketFormat>) {
        self._format = format
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Формат пакета").font(.body.weight(.medium))
            Picker("Формат пакета", selection: $format) {
                ForEach(SecretaryPacketFormat.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text(format.hint)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
