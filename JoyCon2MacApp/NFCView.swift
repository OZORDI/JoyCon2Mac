import SwiftUI

struct NFCView: View {
    @EnvironmentObject var daemonBridge: DaemonBridge
    @Environment(\.isActivePane) private var isActivePane
    private var isScanning: Bool { daemonBridge.isScanningNFC }
    @State private var selectedTagID: String?

    private var selectedTag: NFCTag? {
        daemonBridge.nfcTags.first { $0.id == selectedTagID } ?? daemonBridge.nfcTags.first
    }

    private var hasReader: Bool {
        daemonBridge.controllers.contains { $0.side == "right" && $0.isConnected }
    }

    var body: some View {
        Group {
            if daemonBridge.nfcTags.isEmpty {
                EmptyState("No NFC Tags",
                           systemImage: "wave.3.right",
                           message: hasReader
                               ? "Scan, then hold a tag or card flat on the right Joy-Con's stick."
                               : "The NFC reader is in the right Joy-Con. Connect it to scan.") {
                    if !isScanning {
                        Button("Scan for Tags") { setScanning(true) }
                            .disabled(!hasReader)
                    }
                }
            } else {
                DetailPage {
                    tagList
                    if let tag = selectedTag {
                        NFCTagDetails(tag: tag)
                            .id(tag.id)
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
                    Text(hasReader ? "Scanning for NFC tags…" : "Waiting for the right Joy-Con…")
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
        Card("Tags") {
            Button("Clear") {
                daemonBridge.nfcTags.removeAll()
            }
        } content: {
            VStack(spacing: 6) {
                ForEach(daemonBridge.nfcTags) { tag in
                    Button {
                        selectedTagID = tag.id
                    } label: {
                        NFCTagRow(tag: tag,
                                  name: daemonBridge.nfcNames[tag.uid],
                                  isSelected: selectedTag?.id == tag.id)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

private extension NFCTag {
    var badge: (title: String, color: Color) {
        switch state {
        case .reading: return ("Reading", .blue)
        case .read: return ("Read", .green)
        case .partial: return ("Partly Read", .orange)
        case .identified: return ("Identified", .secondary)
        case .failed: return ("Not Read", .orange)
        }
    }

    var symbol: String {
        if isAmiibo { return "gamecontroller.fill" }
        return protocolCode == 0x02 ? "tag.fill" : "creditcard.fill"
    }
}

private struct NFCTagRow: View {
    let tag: NFCTag
    let name: String?
    let isSelected: Bool
    @State private var isFresh = false

    private var summary: String {
        tag.records.first?.value ?? tag.formattedUID
    }

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: tag.symbol)
                .font(.title2)
                .foregroundStyle(Color.accentColor)
                .frame(width: 30)

            VStack(alignment: .leading, spacing: 3) {
                Text(name ?? tag.typeName)
                    .font(.headline)
                Text(name == nil ? summary : "\(tag.typeName) · \(summary)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 3) {
                Text(tag.badge.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tag.badge.color)
                Text(tag.lastSeen, style: .time)
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
}

private struct NFCTagDetails: View {
    @EnvironmentObject var daemonBridge: DaemonBridge
    let tag: NFCTag
    @State private var name = ""
    @State private var showsMemory = false

    var body: some View {
        Card(daemonBridge.nfcNames[tag.uid] ?? tag.typeName) {
            Button("Copy UID") { copy(tag.formattedUID) }
        } content: {
            VStack(alignment: .leading, spacing: 8) {
                if !tag.hasRandomUID {
                    HStack {
                        Text("Name")
                            .foregroundStyle(.secondary)
                            .frame(width: 110, alignment: .leading)
                        TextField("Add a name", text: $name)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 260)
                            .onSubmit { daemonBridge.setNFCName(name, for: tag) }
                        if name != daemonBridge.nfcNames[tag.uid] ?? "" {
                            Button("Save") { daemonBridge.setNFCName(name, for: tag) }
                        }
                    }
                }
                DetailRow(label: "Type", value: tag.typeName)
                DetailRow(label: "Standard", value: tag.standard)
                DetailRow(label: "UID", value: tag.formattedUID + (tag.hasRandomUID ? " (changes on every tap)" : ""))
                if let manufacturer = tag.manufacturer {
                    DetailRow(label: "Chip Maker", value: manufacturer)
                }
                if let id = tag.amiiboID, let kind = tag.amiiboKind {
                    DetailRow(label: "Amiibo ID", value: id)
                    DetailRow(label: "Amiibo Kind", value: kind)
                }
                if let capacity = tag.capacity {
                    DetailRow(label: "Capacity", value: "\(capacity) bytes")
                }
                DetailRow(label: "Scans", value: "\(tag.scanCount), last at \(tag.lastSeen.formatted(date: .omitted, time: .standard))")
            }

            status
        }
        .onAppear { name = daemonBridge.nfcNames[tag.uid] ?? "" }

        if !tag.records.isEmpty {
            Card("Contents") {
                VStack(spacing: 6) {
                    ForEach(Array(tag.records.enumerated()), id: \.offset) { _, record in
                        DecodedRecordRow(record: record)
                    }
                }
            }
        }

        if tag.writeBlockedReason == nil {
            NFCWriteCard(tag: tag)
        }

        if !tag.memory.isEmpty {
            Card("Memory") {
                Button("Export…") { export() }
            } content: {
                DisclosureGroup("\(tag.memory.count) bytes in \(tag.memory.count / 4) pages", isExpanded: $showsMemory) {
                    ScrollView([.horizontal, .vertical]) {
                        Text(tag.pageDump)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 260)
                    .well()
                    .padding(.top, 6)
                }
            }
        }
    }

    @ViewBuilder private var status: some View {
        switch tag.state {
        case .reading:
            note("Reading. Hold the tag still on the stick.")
        case .failed, .partial:
            note(tag.message, color: .orange)
        case .identified:
            note("The Joy-Con recognizes this card but cannot read what is on it."
                 + (tag.usualUse.map { " " + $0 } ?? ""))
        case .read:
            if tag.records.isEmpty && !tag.isAmiibo {
                note("There is no link, text or other record on this tag.")
            }
            if tag.isNDEFFormatted, let reason = tag.writeBlockedReason {
                note(reason)
            }
        }
    }

    private func note(_ text: String, color: Color = .secondary) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(tag.typeName) \(tag.uid).bin"
        panel.allowedContentTypes = [.data]
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try tag.memory.write(to: url)
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }
}

private struct NFCWriteCard: View {
    @EnvironmentObject var daemonBridge: DaemonBridge
    let tag: NFCTag
    @State private var isLink = true
    @State private var text = ""
    @State private var isConfirming = false

    private var content: NDEF.Content? {
        if isLink { return NDEF.normalizedLink(text).map { .link($0) } }
        return text.isEmpty ? nil : .text(text)
    }

    private var size: Int { content.map { NDEF.tagData(for: $0).count } ?? 0 }
    private var fits: Bool { size <= tag.capacity ?? 0 }
    private var isWaiting: Bool { daemonBridge.nfcWrite == .waiting(uid: tag.uid) }

    var body: some View {
        Card("Write") {
            Picker("Kind", selection: $isLink) {
                Text("Link").tag(true)
                Text("Text").tag(false)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        } content: {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    TextField(isLink ? "example.com" : "Text to store on the tag", text: $text)
                        .textFieldStyle(.roundedBorder)
                    if isWaiting {
                        Button("Cancel") { daemonBridge.cancelNFCWrite() }
                    } else {
                        Button("Write…") { isConfirming = true }
                            .disabled(content == nil || !fits || !daemonBridge.isScanningNFC)
                    }
                }

                Group {
                    switch daemonBridge.nfcWrite {
                    case .waiting(tag.uid):
                        Text("Hold the tag still on the stick until this finishes.")
                    case .done(tag.uid):
                        Label("Written and checked.", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    case .failed(tag.uid, let message):
                        Text(message).foregroundStyle(.orange)
                    default:
                        if !fits {
                            Text("Too long: \(size) of \(tag.capacity ?? 0) bytes.").foregroundStyle(.orange)
                        } else if !daemonBridge.isScanningNFC {
                            Text("Start a scan to write.")
                        }
                    }
                }
                .font(.callout)

                Text("Experimental: writing has only been tested with a simulated tag. Use one you can afford to lose.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .confirmationDialog("Replace what is on this tag?", isPresented: $isConfirming) {
            Button("Write", role: .destructive) {
                if let content { daemonBridge.writeNFC(content, to: tag) }
            }
        } message: {
            Text("Its current contents will be lost.")
        }
    }
}

private struct DecodedRecordRow: View {
    let record: NFCDecodedRecord

    /// A tag can hold any link, so only ordinary ones get an Open button.
    private var openableURL: URL? {
        guard record.label == "Link", let url = URL(string: record.value),
              ["http", "https", "mailto", "tel"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(record.label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 92, alignment: .leading)

            Text(record.value)
                .textSelection(.enabled)
                .lineLimit(6)

            Spacer()

            if let url = openableURL {
                Button("Open") { NSWorkspace.shared.open(url) }
            }
            Button("Copy") { copy(record.value) }
        }
        .padding(10)
        .well()
    }
}

private func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

struct DetailRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 110, alignment: .leading)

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
