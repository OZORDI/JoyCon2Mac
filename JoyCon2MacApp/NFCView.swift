import SwiftUI

struct NFCView: View {
    @EnvironmentObject var daemonBridge: DaemonBridge
    @Environment(\.isActivePane) private var isActivePane
    private var isScanning: Bool { daemonBridge.isScanningNFC }
    @State private var selectedTagID: String?

    private var selectedTag: NFCTag? {
        guard let selectedTagID else { return daemonBridge.nfcTags.first }
        return daemonBridge.nfcTags.first(where: { $0.id == selectedTagID }) ?? daemonBridge.nfcTags.first
    }
    
    var body: some View {
        Group {
            if daemonBridge.nfcTags.isEmpty {
                EmptyState("No NFC Tags Found",
                           systemImage: "wave.3.right",
                           message: "Hold an NFC tag near the right Joy-Con stick, then scan.") {
                    if !isScanning {
                        Button("Scan for Tags") { setScanning(true) }
                    }
                }
            } else {
                DetailPage {
                    tagList
                    if let tag = selectedTag {
                        tagDetails(tag)
                    }
                }
            }
        }
        // The scanning indicator floats above whatever the pane is showing,
        // so it is a glass capsule; the tag list scrolls underneath it.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isScanning {
                scanningBar
                    .padding(.bottom, 16)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }
        }
        .animation(.smooth(duration: 0.25), value: isScanning)
        .onChange(of: daemonBridge.nfcTags.first?.id) { newValue in
            if selectedTagID == nil {
                selectedTagID = newValue
            }
        }
        .onChange(of: daemonBridge.nfcTags.first?.lastSeen) { _ in
            selectedTagID = daemonBridge.nfcTags.first?.id
        }
        .onChange(of: isActivePane) { active in
            // The pane is kept alive when hidden, so leaving it no longer
            // triggers onDisappear. Stop scanning here instead.
            if !active && isScanning {
                setScanning(false)
            }
        }
        .onDisappear {
            setScanning(false)
        }
    }

    private func setScanning(_ scanning: Bool) {
        daemonBridge.setNFCScanning(scanning)
    }

    private var scanningBar: some View {
        GlassGroup(spacing: 10) {
            HStack(spacing: 10) {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Scanning for NFC tags…")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .floatingGlass()

                Button("Stop") { setScanning(false) }
                    .glassButton()
                    .controlSize(.large)
            }
        }
    }

    private var tagList: some View {
        Card("Detected Tags") {
            Text("\(daemonBridge.nfcTags.count) unique")
                .font(.caption)
                .foregroundStyle(.secondary)
        } content: {
            VStack(spacing: 6) {
                ForEach(daemonBridge.nfcTags) { tag in
                    NFCTagCard(tag: tag, isSelected: selectedTag?.id == tag.id)
                        .onTapGesture {
                            selectedTagID = tag.id
                        }
                }
            }
        }
    }

    private func tagDetails(_ tag: NFCTag) -> some View {
        Card("Tag Details") {
            HStack(spacing: 8) {
                Button("Copy UID") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(tag.uid, forType: .string)
                }
                Button("Export Data") {
                    exportTagData(tag)
                }
            }
        } content: {
            VStack(alignment: .leading, spacing: 8) {
                DetailRow(label: "UID", value: tag.uid)
                DetailRow(label: "Type", value: tag.type)
                DetailRow(label: "Status", value: tag.readMessage)
                DetailRow(label: "Size", value: "\(tag.data.count) bytes")
                DetailRow(label: "Taps", value: "\(tag.scanCount)")
                DetailRow(label: "First Seen", value: formatDate(tag.firstSeen))
                DetailRow(label: "Last Seen", value: formatDate(tag.lastSeen))
            }

            Divider()

            if !tag.decodedRecords.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Decoded Data")
                        .font(.subheadline.weight(.semibold))

                    ForEach(tag.decodedRecords) { record in
                        DecodedRecordRow(record: record)
                    }
                }
            } else if tag.readStatus == 2 {
                Text("The Joy-Con detected this tag, but its Amiibo reader rejected the tag format before exposing memory. Generic NDEF data is not available through this read profile.")
                    .font(.caption)
                    .foregroundColor(.orange)
            } else if tag.readStatus == 0 {
                Text("Waiting for the Joy-Con to finish reading the tag.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("No URL, text, or NDEF record was present in the completed tag memory.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Data (Hex)")
                    .font(.subheadline.weight(.semibold))

                ScrollView(.horizontal) {
                    Text(tag.data.map { String(format: "%02X", $0) }.joined(separator: " "))
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(10)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .well()
            }
        }
    }

    func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .medium
        return formatter.string(from: date)
    }
    
    func exportTagData(_ tag: NFCTag) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "nfc_tag_\(tag.uid).bin"
        panel.allowedContentTypes = [.data]
        
        panel.begin { response in
            if response == .OK, let url = panel.url {
                try? tag.data.write(to: url)
            }
        }
    }
}

struct NFCTagCard: View {
    let tag: NFCTag
    let isSelected: Bool
    @State private var isFresh = false

    private var summaryText: String {
        if tag.readStatus != 1 {
            return tag.readMessage
        }
        if let record = tag.decodedRecords.first(where: { $0.label == "URL" || $0.label == "URI" }) {
            return record.value
        }
        if let record = tag.decodedRecords.first {
            return record.value
        }
        return "\(tag.data.count) bytes"
    }
    
    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: "wave.3.right.circle.fill")
                .font(.title)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Color.accentColor)
            
            VStack(alignment: .leading, spacing: 4) {
                Text(tag.type)
                    .font(.headline)
                
                Text("UID: \(tag.uid)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                
                Text(summaryText)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            
            Spacer()

            VStack(alignment: .trailing, spacing: 4) {
                Text(tag.readStatus == 1 ? "Read" : (tag.readStatus == 0 ? "Reading" : "Unsupported"))
                    .font(.caption2)
                    .fontWeight(.semibold)
                    .foregroundColor(tag.readStatus == 1 ? .green : (tag.readStatus == 0 ? .blue : .orange))

                Text("\(tag.scanCount)x")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundColor(tag.scanCount > 1 ? .blue : .secondary)

                Text(shortTime(tag.lastSeen))
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .background((isSelected || isFresh)
                        ? Color.accentColor.opacity(isFresh ? 0.24 : 0.14)
                        : Color.primary.opacity(0.04),
                    in: RoundedRectangle(cornerRadius: Layout.wellRadius, style: .continuous))
        .animation(.easeOut(duration: 0.18), value: isFresh)
        .animation(.easeOut(duration: 0.18), value: isSelected)
        .onChange(of: tag.scanCount) { _ in
            isFresh = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) {
                isFresh = false
            }
        }
    }

    private func shortTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.timeStyle = .medium
        formatter.dateStyle = .none
        return formatter.string(from: date)
    }
}

struct DecodedRecordRow: View {
    let record: NFCDecodedRecord

    private var openableURL: URL? {
        guard record.label == "URL" || record.label == "URI" else { return nil }
        if record.value.lowercased().hasPrefix("www.") {
            return URL(string: "https://\(record.value)")
        }
        return URL(string: record.value)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(record.label)
                .font(.caption)
                .foregroundColor(.secondary)
                .frame(width: 92, alignment: .leading)

            Text(record.value)
                .font(.body)
                .textSelection(.enabled)
                .lineLimit(3)

            Spacer()

            if let url = openableURL {
                Button("Open") {
                    NSWorkspace.shared.open(url)
                }
            }

            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(record.value, forType: .string)
            }
        }
        .padding(10)
        .well()
    }
}

struct DetailRow: View {
    let label: String
    let value: String
    
    var body: some View {
        HStack {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 90, alignment: .leading)
            
            Text(value)
                .monospacedDigit()
                .textSelection(.enabled)
            
            Spacer()
        }
    }
}

#Preview {
    NFCView()
        .environmentObject(DaemonBridge.shared)
        .frame(width: 800, height: 600)
}
