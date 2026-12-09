import SwiftUI
import AppKit
import UniformTypeIdentifiers
import PataCore

// MARK: - Activity Reference Item for Autocomplete

public enum ActivityReferenceItem: Identifiable, Equatable {
    case note(id: String, title: String, insertKey: String, subtitle: String?)
    case file(path: String, name: String, ext: String, isImage: Bool)

    public var id: String {
        switch self {
        case .note(let id, _, _, _): return "note-\(id)"
        case .file(let path, _, _, _): return "file-\(path)"
        }
    }

    public var title: String {
        switch self {
        case .note(_, let title, _, _): return title
        case .file(_, let name, _, _): return name
        }
    }

    public var subtitle: String? {
        switch self {
        case .note(_, _, _, let sub): return sub
        case .file: return nil
        }
    }

    public var isImage: Bool {
        switch self {
        case .note: return false
        case .file(_, _, _, let isImage): return isImage
        }
    }
}

// MARK: - Comment Attachment Helper

public enum CommentAttachmentHelper {
    public static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "svg", "bmp", "tiff", "heic"
    ]

    public static func isImageFile(_ pathOrName: String) -> Bool {
        let ext = (pathOrName as NSString).pathExtension.lowercased()
        return imageExtensions.contains(ext)
    }

    /// Percent-encodes relative markdown link paths (such as spaces) while preserving `/` and `..`.
    public static func encodeMarkdownPath(_ relPath: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "()")
        return relPath.addingPercentEncoding(withAllowedCharacters: allowed) ?? relPath
    }

    /// Formats a vault-relative path (`files/...`) as an inline Markdown image or link.
    public static func formatMarkdownAttachment(filename: String, relPath: String) -> String {
        let dest = encodeMarkdownPath("../\(relPath)")
        if isImageFile(filename) {
            return "![\(filename)](\(dest))"
        }
        return "[\(filename)](\(dest))"
    }

    /// Handles pasting image data or file URLs from pasteboard into vault `files/`.
    /// Returns the markdown text to insert, or nil if pasteboard contains no files or images.
    public static func handlePasteboard(_ pasteboard: NSPasteboard, vault: Vault) -> String? {
        let fileURLs = extractFileURLs(from: pasteboard)
        if !fileURLs.isEmpty {
            let inserted = importFiles(fileURLs, vault: vault)
            if !inserted.isEmpty {
                return inserted.joined(separator: "\n")
            }
        }

        if let (imgData, ext) = extractImageData(from: pasteboard) {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd_HHmmss"
            let timestamp = formatter.string(from: Date())
            let filename = "image_\(timestamp).\(ext)"

            do {
                let relPath = try vault.importFileData(imgData, filename: filename)
                let importedName = (relPath as NSString).lastPathComponent
                return formatMarkdownAttachment(filename: importedName, relPath: relPath)
            } catch {
                print("Failed to import pasted image: \(error)")
            }
        }

        return nil
    }

    public static func extractFileURLs(from pasteboard: NSPasteboard) -> [URL] {
        var result: [URL] = []
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] {
            for u in urls where u.isFileURL {
                result.append(u)
            }
        }
        if result.isEmpty {
            if let files = pasteboard.propertyList(forType: NSPasteboard.PasteboardType("NSFilenamesPboardType")) as? [String] {
                for f in files {
                    result.append(URL(fileURLWithPath: f))
                }
            }
        }
        return result
    }

    public static func extractImageData(from pasteboard: NSPasteboard) -> (Data, String)? {
        if let types = pasteboard.types, types.contains(.fileURL) || types.contains(NSPasteboard.PasteboardType("NSFilenamesPboardType")) {
            return nil
        }
        if let pngData = pasteboard.data(forType: .png), !pngData.isEmpty {
            return (pngData, "png")
        }
        if let tiffData = pasteboard.data(forType: .tiff), !tiffData.isEmpty {
            if let rep = NSBitmapImageRep(data: tiffData),
               let png = rep.representation(using: .png, properties: [:]) {
                return (png, "png")
            }
            return (tiffData, "tiff")
        }
        return nil
    }

    /// Imports one or more file URLs into vault `files/` and returns markdown text.
    public static func importFiles(_ urls: [URL], vault: Vault) -> [String] {
        var inserted: [String] = []
        for url in urls {
            guard url.isFileURL else { continue }
            do {
                let relPath = try vault.importFile(sourceURL: url)
                let filename = (relPath as NSString).lastPathComponent
                inserted.append(formatMarkdownAttachment(filename: filename, relPath: relPath))
            } catch {
                print("Failed to import file: \(error)")
            }
        }
        return inserted
    }
}

// MARK: - Composer Bridge & Placement

public enum ActivityDropdownPlacement {
    case above
    case below
}

@MainActor
final class CommentComposerBridge: ObservableObject {
    weak var textView: CommentNSTextView?
}

private struct ComposerHeightKey: PreferenceKey {
    nonisolated(unsafe) static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

// MARK: - Unified Activity Composer Box

public struct ActivityComposerBox: View {
    @Environment(\.colorScheme) private var colorScheme
    @Binding var text: String
    @Binding var pendingNoteRefs: [String: String]
    var placeholder: String = "记录进展..."
    var fontSize: CGFloat = 14
    var inputHeight: CGFloat = 52
    var buttonText: String = "发送 ⌘↵"
    var dropdownPlacement: ActivityDropdownPlacement = .above
    @ObservedObject var state: AppState
    var onCancel: (() -> Void)? = nil
    var onSubmit: ((String, [String: String]) -> Void)?

    @StateObject private var bridge = CommentComposerBridge()
    @State private var internalRefs: [String: String] = [:]
    @State private var isShowingSuggestions: Bool = false
    @State private var suggestionQuery: String = ""
    @State private var suggestionTriggerRange: NSRange? = nil
    @State private var selectedSuggestionIndex: Int = 0
    @State private var isDraggingOver: Bool = false
    @State private var isFocused: Bool = false
    @State private var composerHeight: CGFloat = 88

    public init(
        text: Binding<String>,
        pendingNoteRefs: Binding<[String: String]>? = nil,
        placeholder: String = "记录进展...",
        fontSize: CGFloat = 14,
        inputHeight: CGFloat = 52,
        buttonText: String = "发送 ⌘↵",
        dropdownPlacement: ActivityDropdownPlacement = .above,
        state: AppState,
        onCancel: (() -> Void)? = nil,
        onSubmitWithRefs: @escaping (String, [String: String]) -> Void
    ) {
        self._text = text
        self._pendingNoteRefs = pendingNoteRefs ?? Binding.constant([:])
        self.placeholder = placeholder
        self.fontSize = fontSize
        self.inputHeight = inputHeight
        self.buttonText = buttonText
        self.dropdownPlacement = dropdownPlacement
        self.state = state
        self.onCancel = onCancel
        self.onSubmit = onSubmitWithRefs
    }

    public init(
        text: Binding<String>,
        placeholder: String = "记录进展...",
        fontSize: CGFloat = 14,
        inputHeight: CGFloat = 52,
        buttonText: String = "发送 ⌘↵",
        dropdownPlacement: ActivityDropdownPlacement = .above,
        state: AppState,
        onSubmit: @escaping (String) -> Void
    ) {
        self._text = text
        self._pendingNoteRefs = Binding.constant([:])
        self.placeholder = placeholder
        self.fontSize = fontSize
        self.inputHeight = inputHeight
        self.buttonText = buttonText
        self.dropdownPlacement = dropdownPlacement
        self.state = state
        self.onCancel = nil
        self.onSubmit = { body, _ in onSubmit(body) }
    }

    public init(
        text: Binding<String>,
        placeholder: String = "记录进展...",
        fontSize: CGFloat = 14,
        inputHeight: CGFloat = 52,
        buttonText: String = "发送 ⌘↵",
        dropdownPlacement: ActivityDropdownPlacement = .above,
        state: AppState,
        onSubmit: @escaping () -> Void
    ) {
        self._text = text
        self._pendingNoteRefs = Binding.constant([:])
        self.placeholder = placeholder
        self.fontSize = fontSize
        self.inputHeight = inputHeight
        self.buttonText = buttonText
        self.dropdownPlacement = dropdownPlacement
        self.state = state
        self.onCancel = nil
        self.onSubmit = { _, _ in onSubmit() }
    }

    private var isDark: Bool {
        colorScheme == .dark
    }

    private var borderColor: Color {
        if isDraggingOver {
            return state.effectiveAccentColor
        }
        if isFocused {
            return state.effectiveAccentColor.opacity(0.55)
        }
        return isDark ? Color(red: 41/255, green: 37/255, blue: 36/255) : Color(red: 231/255, green: 229/255, blue: 228/255)
    }

    private var filteredSuggestions: [ActivityReferenceItem] {
        guard let v = state.vault else { return [] }
        let clean = suggestionQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let allNotes = v.index.listNotes().filter { !$0.draft }
        var titleCounts: [String: Int] = [:]
        for note in allNotes {
            titleCounts[note.title, default: 0] += 1
        }

        let matchingNotes = allNotes.filter {
            clean.isEmpty || $0.title.lowercased().contains(clean)
        }.sorted {
            $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }.prefix(6).map { note in
            let relPath = v.resolveEntityPath(note)
            let isDuplicate = (titleCounts[note.title] ?? 0) > 1
            let displayPath = relPath.hasPrefix(v.rootPath + "/")
                ? String(relPath.dropFirst(v.rootPath.count + 1))
                : (relPath as NSString).lastPathComponent
            let insertKey = isDuplicate ? "\(note.title) (\(displayPath))" : note.title
            return ActivityReferenceItem.note(
                id: note.id,
                title: note.title,
                insertKey: insertKey,
                subtitle: isDuplicate ? displayPath : nil
            )
        }

        let allFiles = v.index.listFiles()
        let matchingFiles = allFiles.filter {
            clean.isEmpty || $0.name.lowercased().contains(clean)
        }.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }.prefix(6).map {
            ActivityReferenceItem.file(
                path: $0.path,
                name: $0.name,
                ext: $0.ext,
                isImage: CommentAttachmentHelper.isImageFile($0.name)
            )
        }

        return Array(matchingNotes) + Array(matchingFiles)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            CommentTextViewRepresentable(
                text: $text,
                placeholder: placeholder,
                fontSize: fontSize,
                state: state,
                bridge: bridge,
                onWikiLinkTrigger: { query, range in
                    suggestionQuery = query
                    suggestionTriggerRange = range
                    selectedSuggestionIndex = 0
                    isShowingSuggestions = true
                },
                onWikiLinkDismiss: {
                    isShowingSuggestions = false
                },
                onFocusChange: { focused in
                    isFocused = focused
                    if !focused {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                            if !isFocused {
                                isShowingSuggestions = false
                            }
                        }
                    }
                },
                onKeyDownSpecial: { event in
                    handleSpecialKey(event)
                },
                onSubmit: { str in
                    triggerSubmit(str)
                }
            )
            .frame(height: inputHeight)

            HStack(spacing: 6) {
                Button(action: pickAndAttachFiles) {
                    Image(systemName: "paperclip")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("添加文件或图片（也可直接粘贴或拖入）")

                Button(action: insertWikiLinkTrigger) {
                    Text("[[")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundColor(.secondary)
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("引用笔记或文件 ([[)")

                Spacer()

                if let onCancel {
                    Button("取消") {
                        isShowingSuggestions = false
                        onCancel()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                }

                let isEmpty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                Button(action: {
                    let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !clean.isEmpty else { return }
                    triggerSubmit(clean)
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: "paperplane.fill")
                            .font(.system(size: 11))
                        Text(buttonText)
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundColor(isEmpty ? Color.secondary.opacity(0.65) : state.effectiveAccentOnColor)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 5)
                            .fill(isEmpty ? Color.primary.opacity(0.08) : state.effectiveAccentColor)
                    )
                }
                .buttonStyle(.plain)
                .disabled(isEmpty)
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 6)
        }
        .background(
            GeometryReader { geo in
                RoundedRectangle(cornerRadius: 8)
                    .fill(isDraggingOver ? state.effectiveAccentColor.opacity(0.04) : Color.primary.opacity(0.02))
                    .preference(key: ComposerHeightKey.self, value: geo.size.height)
            }
        )
        .onPreferenceChange(ComposerHeightKey.self) { height in
            if height > 0 {
                MainActor.assumeIsolated {
                    composerHeight = height
                }
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(borderColor, lineWidth: isDraggingOver ? 1.5 : 1)
        )
        .overlay(alignment: .center) {
            if isDraggingOver {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.down.doc")
                        .font(.system(size: 12, weight: .medium))
                    Text("松开以添加文件或图片")
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundColor(state.effectiveAccentColor)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(isDark ? Color(red: 28/255, green: 25/255, blue: 23/255).opacity(0.95) : Color.white.opacity(0.95))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(state.effectiveAccentColor.opacity(0.45), lineWidth: 1)
                )
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDraggingOver) { providers in
            handleDropFiles(providers)
        }
        .overlay(alignment: dropdownPlacement == .above ? .bottomLeading : .topLeading) {
            if isShowingSuggestions && !filteredSuggestions.isEmpty {
                let verticalOffset = dropdownPlacement == .above
                    ? -(composerHeight + 6)
                    : (composerHeight + 6)
                ActivitySuggestionDropdown(
                    items: filteredSuggestions,
                    selectedIndex: selectedSuggestionIndex,
                    onSelect: { item in
                        applySuggestion(item)
                    },
                    onDismiss: {
                        isShowingSuggestions = false
                    },
                    state: state
                )
                .fixedSize()
                .compositingGroup()
                .offset(y: verticalOffset)
                .zIndex(200)
            }
        }
        .zIndex(isShowingSuggestions ? 200 : 10)
    }

    // MARK: - Actions & Helpers

    private func triggerSubmit(_ str: String) {
        var currentRefs = pendingNoteRefs
        if currentRefs.isEmpty {
            currentRefs = internalRefs
        }
        onSubmit?(str, currentRefs)
        text = ""
        pendingNoteRefs.removeAll()
        internalRefs.removeAll()
        isShowingSuggestions = false
        suggestionTriggerRange = nil
        suggestionQuery = ""
    }

    private func handleSpecialKey(_ event: NSEvent) -> Bool {
        guard isShowingSuggestions && !filteredSuggestions.isEmpty else { return false }
        switch event.keyCode {
        case 126: // Up Arrow
            selectedSuggestionIndex = max(0, selectedSuggestionIndex - 1)
            return true
        case 125: // Down Arrow
            selectedSuggestionIndex = min(filteredSuggestions.count - 1, selectedSuggestionIndex + 1)
            return true
        case 36, 76, 48: // Return or Tab (without command)
            if !event.modifierFlags.contains(.command) {
                if selectedSuggestionIndex >= 0 && selectedSuggestionIndex < filteredSuggestions.count {
                    applySuggestion(filteredSuggestions[selectedSuggestionIndex])
                    return true
                }
            }
        case 53: // Escape
            isShowingSuggestions = false
            return true
        default:
            break
        }
        return false
    }

    private func pickAndAttachFiles() {
        guard let v = state.vault else { return }
        let panel = NSOpenPanel()
        panel.title = "选择要添加到进展的文件或图片"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true

        if panel.runModal() == .OK, !panel.urls.isEmpty {
            let inserted = CommentAttachmentHelper.importFiles(panel.urls, vault: v)
            if !inserted.isEmpty {
                insertMarkdownAtCursor(inserted.joined(separator: "\n"))
            }
        }
    }

    private func insertWikiLinkTrigger() {
        if let tv = bridge.textView {
            tv.window?.makeFirstResponder(tv)
            tv.insertTextAtCursor("[[")
            tv.checkWikiLinkTrigger()
        } else {
            text += "[["
            suggestionQuery = ""
            suggestionTriggerRange = NSRange(location: max(0, (text as NSString).length - 2), length: 2)
            selectedSuggestionIndex = 0
            isShowingSuggestions = true
        }
    }

    private func insertMarkdownAtCursor(_ markdown: String) {
        if let tv = bridge.textView {
            tv.window?.makeFirstResponder(tv)
            let needsLeadingNewline = !tv.string.isEmpty && !tv.string.hasSuffix("\n") && tv.selectedRange().location == (tv.string as NSString).length
            let toInsert = needsLeadingNewline ? "\n\(markdown)" : markdown
            tv.insertTextAtCursor(toInsert)
        } else {
            if text.isEmpty {
                text = markdown
            } else {
                text += "\n" + markdown
            }
        }
    }

    private func applySuggestion(_ item: ActivityReferenceItem) {
        let replacement: String
        switch item {
        case .note(let id, _, let insertKey, _):
            replacement = "[[\(insertKey)]] "
            pendingNoteRefs[insertKey] = id
            internalRefs[insertKey] = id
        case .file(let path, let name, _, _):
            replacement = CommentAttachmentHelper.formatMarkdownAttachment(filename: name, relPath: path) + " "
        }

        if let tv = bridge.textView, let range = suggestionTriggerRange {
            let nsStr = tv.string as NSString
            var replacementRange = range
            let selectedLocation = tv.selectedRange().location
            if selectedLocation != NSNotFound {
                let triggerEnd = max(NSMaxRange(range), min(selectedLocation, nsStr.length))
                replacementRange = NSRange(location: range.location, length: triggerEnd - range.location)
            }
            if NSMaxRange(replacementRange) <= nsStr.length {
                tv.replaceText(in: replacementRange, with: replacement)
            } else {
                tv.insertTextAtCursor(replacement)
            }
            tv.window?.makeFirstResponder(tv)
        } else if let range = suggestionTriggerRange {
            let nsStr = text as NSString
            if range.location + range.length <= nsStr.length {
                let prefix = nsStr.substring(to: range.location)
                let suffix = nsStr.substring(from: range.location + range.length)
                text = prefix + replacement + suffix
            } else {
                text += replacement
            }
        } else {
            if text.isEmpty || text.hasSuffix(" ") || text.hasSuffix("\n") {
                text += replacement
            } else {
                text += " " + replacement
            }
        }

        isShowingSuggestions = false
        suggestionTriggerRange = nil
        suggestionQuery = ""
    }

    private func handleDropFiles(_ providers: [NSItemProvider]) -> Bool {
        guard let v = state.vault else { return false }
        var handled = false
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    let url: URL?
                    if let fileURL = item as? URL {
                        url = fileURL
                    } else if let data = item as? Data, let fileURL = URL(dataRepresentation: data, relativeTo: nil) {
                        url = fileURL
                    } else {
                        url = nil
                    }

                    guard let fileURL = url else { return }
                    DispatchQueue.main.async {
                        let inserted = CommentAttachmentHelper.importFiles([fileURL], vault: v)
                        if !inserted.isEmpty {
                            insertMarkdownAtCursor(inserted.joined(separator: "\n"))
                        }
                    }
                }
                handled = true
            }
        }
        return handled
    }
}

// MARK: - Activity Suggestion Dropdown

public struct ActivitySuggestionDropdown: View {
    @Environment(\.colorScheme) private var colorScheme
    let items: [ActivityReferenceItem]
    let selectedIndex: Int
    let onSelect: (ActivityReferenceItem) -> Void
    let onDismiss: () -> Void
    @ObservedObject var state: AppState

    @State private var hoveredId: String? = nil

    private var isDark: Bool {
        colorScheme == .dark
    }

    private var cardBg: Color {
        isDark ? Color(red: 28/255, green: 25/255, blue: 23/255) : Color.white
    }

    private var borderColor: Color {
        isDark ? Color(red: 54/255, green: 49/255, blue: 46/255) : Color(red: 220/255, green: 218/255, blue: 215/255)
    }

    private var listHeight: CGFloat {
        let total = items.reduce(CGFloat(4)) { acc, item in
            acc + (item.subtitle != nil ? 40 : 28)
        }
        return min(total, 196)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("选择引用")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
                Spacer()
                Text("↑↓ 选择 · ↵ 插入")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary.opacity(0.8))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 1) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                            let isSelected = idx == selectedIndex
                            let isHovered = hoveredId == item.id
                            Button(action: {
                                onSelect(item)
                            }) {
                                HStack(spacing: 6) {
                                    switch item {
                                    case .note:
                                        Image(systemName: "doc.text")
                                            .font(.system(size: 12))
                                            .foregroundColor(state.effectiveAccentColor)
                                    case .file(_, _, _, let isImage):
                                        Image(systemName: isImage ? "photo" : "doc")
                                            .font(.system(size: 12))
                                            .foregroundColor(isImage ? .green : .blue)
                                    }

                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(item.title)
                                            .font(.system(size: 12))
                                            .foregroundColor(.primary)
                                            .lineLimit(1)
                                        if let sub = item.subtitle {
                                            Text(sub)
                                                .font(.system(size: 10))
                                                .foregroundColor(.secondary.opacity(0.8))
                                                .lineLimit(1)
                                        }
                                    }

                                    Spacer()

                                    switch item {
                                    case .note:
                                        Text("笔记")
                                            .font(.system(size: 10))
                                            .foregroundColor(.secondary)
                                    case .file(_, _, _, let isImage):
                                        Text(isImage ? "图片" : "文件")
                                            .font(.system(size: 10))
                                            .foregroundColor(.secondary)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: 4)
                                        .fill(
                                            isSelected
                                            ? state.effectiveAccentColor.opacity(0.14)
                                            : (isHovered ? Color.primary.opacity(0.05) : Color.clear)
                                        )
                                )
                                .contentShape(Rectangle())
                            }
                            .id(item.id)
                            .buttonStyle(.plain)
                            .onHover { h in
                                hoveredId = h ? item.id : (hoveredId == item.id ? nil : hoveredId)
                            }
                        }
                    }
                }
                .frame(height: listHeight)
                .onChange(of: selectedIndex) { _, newIdx in
                    if newIdx >= 0 && newIdx < items.count {
                        proxy.scrollTo(items[newIdx].id, anchor: .center)
                    }
                }
            }
        }
        .padding(4)
        .frame(width: 300)
        .background(cardBg)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(borderColor, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(isDark ? 0.35 : 0.12), radius: 10, x: 0, y: 4)
    }
}

// MARK: - CommentTextViewRepresentable

@MainActor
struct CommentTextViewRepresentable: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var fontSize: CGFloat
    var state: AppState
    var bridge: CommentComposerBridge?
    var onWikiLinkTrigger: ((String, NSRange) -> Void)?
    var onWikiLinkDismiss: (() -> Void)?
    var onFocusChange: ((Bool) -> Void)?
    var onKeyDownSpecial: ((NSEvent) -> Bool)?
    var onSubmit: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> CommentScrollView {
        let scrollView = CommentScrollView()
        scrollView.textView.state = state
        scrollView.textView.fontSize = fontSize
        scrollView.textView.placeholderText = placeholder
        scrollView.textView.delegate = context.coordinator
        scrollView.textView.onWikiLinkTrigger = context.coordinator.parent.onWikiLinkTrigger
        scrollView.textView.onWikiLinkDismiss = context.coordinator.parent.onWikiLinkDismiss
        scrollView.textView.onFocusChange = context.coordinator.parent.onFocusChange
        scrollView.textView.onKeyDownSpecial = context.coordinator.parent.onKeyDownSpecial
        scrollView.textView.onSubmit = { [weak scrollView] str in
            context.coordinator.parent.text = str
            context.coordinator.parent.onSubmit(str)
            scrollView?.textView.string = ""
        }
        scrollView.textView.string = text
        bridge?.textView = scrollView.textView
        return scrollView
    }

    func updateNSView(_ scrollView: CommentScrollView, context: Context) {
        context.coordinator.parent = self
        bridge?.textView = scrollView.textView
        scrollView.textView.state = state
        scrollView.textView.placeholderText = placeholder
        scrollView.textView.onWikiLinkTrigger = onWikiLinkTrigger
        scrollView.textView.onWikiLinkDismiss = onWikiLinkDismiss
        scrollView.textView.onFocusChange = onFocusChange
        scrollView.textView.onKeyDownSpecial = onKeyDownSpecial

        if scrollView.textView.fontSize != fontSize {
            scrollView.textView.fontSize = fontSize
        }
        if !scrollView.textView.hasMarkedText(), scrollView.textView.string != text {
            scrollView.textView.string = text
            scrollView.textView.needsDisplay = true
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CommentTextViewRepresentable

        init(_ parent: CommentTextViewRepresentable) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? CommentNSTextView else { return }
            guard !tv.hasMarkedText() else { return }
            self.parent.text = tv.string
            tv.checkWikiLinkTrigger()
        }
    }
}

// MARK: - Comment ScrollView

public final class CommentScrollView: NSScrollView {
    public let textView = CommentNSTextView()

    public init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 200, height: 52))
        self.drawsBackground = false
        self.borderType = .noBorder
        self.focusRingType = .none
        self.hasVerticalScroller = true
        self.autohidesScrollers = true
        self.hasHorizontalScroller = false

        textView.autoresizingMask = [.width]
        self.documentView = textView
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func mouseDown(with event: NSEvent) {
        if window?.firstResponder != textView {
            window?.makeFirstResponder(textView)
        }
        super.mouseDown(with: event)
    }
}

// MARK: - Comment NSTextView

public final class CommentNSTextView: NSTextView {
    public var placeholderText: String = "记录进展..."
    public var fontSize: CGFloat = 12 {
        didSet {
            self.font = .systemFont(ofSize: fontSize)
            needsDisplay = true
        }
    }
    public var onSubmit: ((String) -> Void)?
    public var onWikiLinkTrigger: ((String, NSRange) -> Void)?
    public var onWikiLinkDismiss: (() -> Void)?
    public var onFocusChange: ((Bool) -> Void)?
    public var onKeyDownSpecial: ((NSEvent) -> Bool)?
    public weak var state: AppState?

    public override init(frame frameRect: NSRect, textContainer: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: textContainer)
        setup()
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        self.drawsBackground = false
        self.font = .systemFont(ofSize: fontSize)
        self.textColor = .labelColor
        self.focusRingType = .none
        self.isRichText = false
        self.importsGraphics = false
        self.isAutomaticQuoteSubstitutionEnabled = false
        self.isAutomaticDashSubstitutionEnabled = false
        self.textContainerInset = NSSize(width: 8, height: 6)
        self.textContainer?.lineFragmentPadding = 0
        self.textContainer?.widthTracksTextView = true
        self.isHorizontallyResizable = false
        self.isVerticallyResizable = true
    }

    public override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            onFocusChange?(true)
        }
        return ok
    }

    public override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok {
            onFocusChange?(false)
        }
        return ok
    }

    public override func paste(_ sender: Any?) {
        let pboard = NSPasteboard.general
        if let v = state?.vault, let markdown = CommentAttachmentHelper.handlePasteboard(pboard, vault: v) {
            insertTextAtCursor(markdown)
            return
        }
        if let plainText = pboard.string(forType: .string) {
            insertTextAtCursor(plainText)
            return
        }
        super.paste(sender)
    }

    public func insertTextAtCursor(_ string: String) {
        replaceText(in: self.selectedRange(), with: string)
    }

    public func replaceText(in range: NSRange, with string: String) {
        var effectiveRange = range
        if range.length > 0, self.hasMarkedText() {
            let marked = self.markedRange()
            if marked.location != NSNotFound, marked.length > 0 {
                let overlapsMarkedText = NSIntersectionRange(range, marked).length > 0
                let continuesIntoMarkedText = NSMaxRange(range) == marked.location
                if overlapsMarkedText || continuesIntoMarkedText {
                    effectiveRange = NSUnionRange(range, marked)
                    self.unmarkText()
                }
            }
        }

        guard effectiveRange.location != NSNotFound, NSMaxRange(effectiveRange) <= (self.string as NSString).length else {
            return
        }
        if self.shouldChangeText(in: effectiveRange, replacementString: string) {
            if let textStorage = self.textStorage {
                textStorage.replaceCharacters(in: effectiveRange, with: string)
                self.didChangeText()
                let newCursor = effectiveRange.location + (string as NSString).length
                self.setSelectedRange(NSRange(location: newCursor, length: 0))
                self.scrollRangeToVisible(NSRange(location: newCursor, length: 0))
            } else {
                self.insertText(string, replacementRange: effectiveRange)
            }
        }
    }

    public func checkWikiLinkTrigger() {
        let sel = selectedRange()
        let ns = string as NSString
        guard sel.location <= ns.length else {
            onWikiLinkDismiss?()
            return
        }

        let beforeCursor = ns.substring(to: sel.location) as NSString
        let lastNewline = beforeCursor.range(of: "\n", options: .backwards).location
        let lineStart = lastNewline == NSNotFound ? 0 : lastNewline + 1
        let currentLine = beforeCursor.substring(from: lineStart) as NSString

        let openRange = currentLine.range(of: "[[", options: .backwards)
        if openRange.location != NSNotFound {
            let afterOpen = currentLine.substring(from: openRange.location + openRange.length)
            if !afterOpen.contains("]]") {
                let query = afterOpen
                let triggerLoc = lineStart + openRange.location
                let triggerLen = sel.location - triggerLoc
                onWikiLinkTrigger?(query, NSRange(location: triggerLoc, length: triggerLen))
                return
            }
        }
        onWikiLinkDismiss?()
    }

    private func isSubmitEvent(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command) else { return false }
        if event.keyCode == 36 || event.keyCode == 76 {
            return true
        }
        if let chars = event.charactersIgnoringModifiers {
            if chars == "\r" || chars == "\n" || chars == "\u{3}" {
                return true
            }
        }
        return false
    }

    private func triggerSubmit() {
        let clean = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        onSubmit?(clean)
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let win = self.window {
            guard let fr = win.firstResponder as? NSView, fr == self || fr.isDescendant(of: self) else {
                return false
            }
        }

        if isSubmitEvent(event) {
            if hasMarkedText() { return false }
            triggerSubmit()
            return true
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command {
            if let chars = event.charactersIgnoringModifiers?.lowercased() {
                switch chars {
                case "v":
                    paste(nil)
                    return true
                case "c":
                    copy(nil)
                    return true
                case "x":
                    cut(nil)
                    return true
                case "a":
                    selectAll(nil)
                    return true
                case "z":
                    undoManager?.undo()
                    return true
                default:
                    break
                }
            }
        } else if flags == [.command, .shift] {
            if let chars = event.charactersIgnoringModifiers?.lowercased() {
                if chars == "z" {
                    undoManager?.redo()
                    return true
                }
            }
        }

        return super.performKeyEquivalent(with: event)
    }

    public override func keyDown(with event: NSEvent) {
        if let handled = onKeyDownSpecial?(event), handled {
            return
        }
        if isSubmitEvent(event) {
            if hasMarkedText() {
                super.keyDown(with: event)
                return
            }
            triggerSubmit()
            return
        }
        super.keyDown(with: event)
    }

    public override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty && (textStorage?.length ?? 0) == 0 && markedRange().length == 0 {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font ?? NSFont.systemFont(ofSize: fontSize),
                .foregroundColor: NSColor.placeholderTextColor
            ]
            let rect = NSRect(
                x: textContainerInset.width,
                y: textContainerInset.height,
                width: max(0, bounds.width - textContainerInset.width * 2),
                height: max(0, bounds.height - textContainerInset.height * 2)
            )
            (placeholderText as NSString).draw(in: rect, withAttributes: attrs)
        }
    }
}
