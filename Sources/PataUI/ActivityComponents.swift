import SwiftUI
import AppKit
import PataCore

// MARK: - Activity Vault Path & File Reference Helpers

public enum ActivityFileHelper {
    // Matches [label](url) where url may contain spaces (with optional "title")
    public static let mdFileLinkRegex = try! NSRegularExpression(
        pattern: #"(?<!\!)\[([^\]]+)\]\(([^)\n]+?)(?:\s+"[^"]*")?\)"#
    )

    // Matches ![alt](url) where url may contain spaces (with optional "title")
    public static let mdImageRegex = try! NSRegularExpression(
        pattern: #"!\[([^\]]*)\]\(([^)\n]+?)(?:\s+"[^"]*")?\)"#
    )

    public static func resolveVaultFilePath(_ rel: String, vault: Vault?) -> String? {
        guard let v = vault else { return nil }
        let trimmed = rel.trimmingCharacters(in: .whitespacesAndNewlines)
        let clean = trimmed.removingPercentEncoding ?? trimmed
        var candidates: [String] = []

        if clean.hasPrefix("/") {
            candidates.append(clean)
        } else if clean.hasPrefix("../files/") {
            candidates.append((v.rootPath as NSString).appendingPathComponent(String(clean.dropFirst(3))))
        } else if clean.hasPrefix("files/") {
            candidates.append((v.rootPath as NSString).appendingPathComponent(clean))
        } else {
            candidates.append((v.rootPath as NSString).appendingPathComponent("files/\(clean)"))
            candidates.append((v.rootPath as NSString).appendingPathComponent(clean))
        }

        for c in candidates {
            if FileManager.default.fileExists(atPath: c) {
                return c
            }
        }
        return nil
    }

    public static func extractReferencedFiles(from text: String) -> [String] {
        var files: [String] = []
        let ns = text as NSString
        let fullRange = NSRange(location: 0, length: ns.length)

        for regex in [mdFileLinkRegex, mdImageRegex] {
            for match in regex.matches(in: text, range: fullRange) where match.numberOfRanges >= 3 {
                let url = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !url.isEmpty && !files.contains(url) {
                    files.append(url)
                }
            }
        }
        return files
    }

    public static func resolveNoteRefs(body: String, preferredRefs: [String: String], vault: Vault) -> [String: String] {
        let keys = Links.textRefKeys(body: body)
        var finalRefs: [String: String] = [:]
        let allNotes = vault.index.listNotes().reduce(into: [String: Note]()) { $0[$1.id] = $1 }

        for key in keys {
            if let id = preferredRefs[key], allNotes[id] != nil {
                finalRefs[key] = id
            } else if let resolved = Links.resolveTextRef(name: key, noteRefs: [:], notes: allNotes) {
                finalRefs[key] = resolved
            }
        }
        return finalRefs
    }
}

// MARK: - Activity Content Block

public enum ActivityContentBlock: Identifiable, Equatable {
    case text(String)
    case image(alt: String, path: String)

    public var id: String {
        switch self {
        case .text(let str): return "t-\(str.hashValue)"
        case .image(let alt, let path): return "img-\(alt)-\(path)"
        }
    }
}

// MARK: - Activity Content Parser

public struct ActivityContentParser {
    public static func parseBlocks(from raw: String) -> [ActivityContentBlock] {
        if raw.isEmpty { return [] }

        var rawBlocks: [ActivityContentBlock] = []
        let nsText = raw as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)

        let matches = ActivityFileHelper.mdImageRegex.matches(in: raw, options: [], range: fullRange)
        var lastLocation = 0

        for match in matches {
            let matchRange = match.range
            if matchRange.location > lastLocation {
                let textPart = nsText.substring(with: NSRange(location: lastLocation, length: matchRange.location - lastLocation))
                if !textPart.isEmpty {
                    rawBlocks.append(.text(textPart))
                }
            }

            let alt = match.range(at: 1).location != NSNotFound ? nsText.substring(with: match.range(at: 1)) : ""
            let path = match.range(at: 2).location != NSNotFound
                ? nsText.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
            rawBlocks.append(.image(alt: alt, path: path))

            lastLocation = matchRange.location + matchRange.length
        }

        if lastLocation < nsText.length {
            let textPart = nsText.substring(with: NSRange(location: lastLocation, length: nsText.length - lastLocation))
            if !textPart.isEmpty {
                rawBlocks.append(.text(textPart))
            }
        }

        if rawBlocks.isEmpty {
            return [.text(raw)]
        }

        // Trim separator newlines adjacent to image blocks so VStack spacing looks crisp without blank line gaps
        var normalized: [ActivityContentBlock] = []
        for (idx, block) in rawBlocks.enumerated() {
            switch block {
            case .image:
                normalized.append(block)
            case .text(var str):
                let prevIsImage = idx > 0 && { if case .image = rawBlocks[idx - 1] { return true }; return false }()
                let nextIsImage = idx + 1 < rawBlocks.count && { if case .image = rawBlocks[idx + 1] { return true }; return false }()
                if prevIsImage {
                    while str.hasPrefix("\r\n") || str.hasPrefix("\n") {
                        if str.hasPrefix("\r\n") { str.removeFirst(2) } else { str.removeFirst(1) }
                    }
                }
                if nextIsImage {
                    while str.hasSuffix("\r\n") || str.hasSuffix("\n") {
                        if str.hasSuffix("\r\n") { str.removeLast(2) } else { str.removeLast(1) }
                    }
                }
                if !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    normalized.append(.text(str))
                }
            }
        }

        return normalized.isEmpty ? rawBlocks : normalized
    }
}

// MARK: - Activity Image View

public struct ActivityImageView: View {
    let alt: String
    let path: String
    @ObservedObject var state: AppState

    @State private var isHovered: Bool = false
    @State private var cachedImage: NSImage? = nil
    @State private var cachedPath: String? = nil

    public init(alt: String, path: String, state: AppState) {
        self.alt = alt
        self.path = path
        self.state = state
    }

    private var resolvedPath: String? {
        ActivityFileHelper.resolveVaultFilePath(path, vault: state.vault)
    }

    private func reloadImageIfNeeded() {
        let full = resolvedPath
        if full != cachedPath || (full != nil && cachedImage == nil) {
            cachedPath = full
            cachedImage = full.flatMap { NSImage(contentsOfFile: $0) }
        }
    }

    public var body: some View {
        let full = resolvedPath
        let img = (full == cachedPath ? cachedImage : nil) ?? full.flatMap { NSImage(contentsOfFile: $0) }

        Group {
            if let full, let img {
                let aspect = img.size.height > 0 ? max(0.1, img.size.width / img.size.height) : 1.0
                let maxThumbHeight: CGFloat = 180
                let idealThumbWidth = maxThumbHeight * aspect

                VStack(alignment: .leading, spacing: 3) {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(aspect, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(isHovered ? state.effectiveAccentColor.opacity(0.6) : Color.primary.opacity(0.12), lineWidth: 1)
                        )
                        .frame(maxWidth: idealThumbWidth, maxHeight: maxThumbHeight, alignment: .leading)
                        .contentShape(Rectangle())
                        .onHover { h in isHovered = h }
                        .onTapGesture {
                            NSWorkspace.shared.open(URL(fileURLWithPath: full))
                        }
                        .help("点击在默认应用中打开图片")
                        .contextMenu {
                            Button("打开图片") {
                                NSWorkspace.shared.open(URL(fileURLWithPath: full))
                            }
                            Button("在 Finder 中显示") {
                                if let v = state.vault {
                                    NSWorkspace.shared.selectFile(full, inFileViewerRootedAtPath: v.rootPath)
                                }
                            }
                            Button("拷贝图片") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.writeObjects([img])
                            }
                        }

                    if !alt.isEmpty && alt != (path as NSString).lastPathComponent && alt != ((path.removingPercentEncoding ?? path) as NSString).lastPathComponent {
                        Text(alt)
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 3)
            } else {
                // Missing image placeholder card
                HStack(spacing: 6) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    Text(alt.isEmpty ? (path as NSString).lastPathComponent : alt)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    Text("(图片未找到)")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary.opacity(0.8))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.03)))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.primary.opacity(0.1), lineWidth: 1))
                .padding(.vertical, 2)
            }
        }
        .onAppear { reloadImageIfNeeded() }
        .onChange(of: path) { reloadImageIfNeeded() }
    }
}

// MARK: - Activity Text Formatter

public enum ActivityTextFormatter {
    private static let wikilinkRegex = try! NSRegularExpression(pattern: #"\\?\[\[([^\[\]\n]+)\]\]"#)

    /// Converts raw activity text into an `AttributedString`, stripping `[[ ]]` brackets around
    /// unescaped wiki-links and resolving vault file links while preserving literal filenames
    /// and surrounding inline Markdown formatting.
    public static func buildAttributedString(from text: String, vault: Vault?) -> AttributedString {
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)

        enum LinkMatchKind {
            case escapedWikilink(title: String)
            case wikilink(title: String)
            case fileLink(label: String, cleanPath: String)
        }

        var collected: [(range: NSRange, kind: LinkMatchKind)] = []

        for match in wikilinkRegex.matches(in: text, options: [], range: fullRange) {
            let fullStr = nsText.substring(with: match.range(at: 0))
            let title = nsText.substring(with: match.range(at: 1))
            let kind: LinkMatchKind = fullStr.hasPrefix("\\")
                ? .escapedWikilink(title: title)
                : .wikilink(title: title)
            collected.append((match.range(at: 0), kind))
        }

        for match in ActivityFileHelper.mdFileLinkRegex.matches(in: text, options: [], range: fullRange) {
            let label = nsText.substring(with: match.range(at: 1))
            let urlStr = nsText.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanURL = urlStr.removingPercentEncoding ?? urlStr
            if cleanURL.hasPrefix("files/") || cleanURL.hasPrefix("../files/") {
                collected.append((match.range(at: 0), .fileLink(label: label, cleanPath: cleanURL)))
            }
        }

        collected.sort { $0.range.location < $1.range.location }

        var sentinel = "PATALINKTOKEN"
        while text.contains(sentinel) {
            sentinel += "X"
        }

        var cachedFileNames: Set<String>?
        var rewritten = ""
        var replacements: [(token: String, displayText: String, url: URL?)] = []
        var lastIndex = 0

        for (idx, item) in collected.enumerated() {
            guard item.range.location >= lastIndex else { continue }
            if item.range.location > lastIndex {
                rewritten += nsText.substring(with: NSRange(location: lastIndex, length: item.range.location - lastIndex))
            }

            let token = "\(sentinel)\(idx)Z"
            switch item.kind {
            case .escapedWikilink(let title):
                replacements.append((token, "[[\(title)]]", nil))
            case .wikilink(let title):
                let isFile: Bool
                if let vault {
                    if vault.index.getFileResource(relativePath: "files/\(title)") != nil {
                        isFile = true
                    } else {
                        if cachedFileNames == nil {
                            cachedFileNames = Set(vault.index.listFiles().map(\.name))
                        }
                        isFile = cachedFileNames?.contains(title) ?? false
                    }
                } else {
                    isFile = false
                }
                let targetURL = isFile
                    ? internalURL(host: "file", queryKey: "path", value: title)
                    : internalURL(host: "note", queryKey: "name", value: title)
                replacements.append((token, title, URL(string: targetURL)))
            case .fileLink(let label, let cleanPath):
                let targetURL = internalURL(host: "file", queryKey: "path", value: cleanPath)
                replacements.append((token, label, URL(string: targetURL)))
            }

            rewritten += token
            lastIndex = item.range.location + item.range.length
        }

        if lastIndex < nsText.length {
            rewritten += nsText.substring(with: NSRange(location: lastIndex, length: nsText.length - lastIndex))
        }

        var attributed = inlineMarkdownAttributedString(from: rewritten)
        for item in replacements {
            let plain = String(attributed.characters)
            if let strRange = plain.range(of: item.token),
               let lower = AttributedString.Index(strRange.lowerBound, within: attributed),
               let upper = AttributedString.Index(strRange.upperBound, within: attributed) {
                let attrRange = lower..<upper
                var chunk = AttributedString(item.displayText)
                chunk.inlinePresentationIntent = attributed[attrRange].inlinePresentationIntent
                chunk.link = item.url
                attributed.replaceSubrange(attrRange, with: chunk)
            }
        }

        return attributed
    }

    /// Builds a styled `NSAttributedString` for read-only display in `ActivityLinkNSTextView`.
    public static func buildNSAttributedString(
        from text: String,
        vault: Vault?,
        baseFont: NSFont = .systemFont(ofSize: 14),
        textColor: NSColor = .labelColor,
        linkColor: NSColor
    ) -> NSAttributedString {
        let attributed = buildAttributedString(from: text, vault: vault)
        let mutable = NSMutableAttributedString()

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        paragraph.lineBreakMode = .byWordWrapping

        for run in attributed.runs {
            let chunk = String(attributed[run.range].characters)
            guard !chunk.isEmpty else { continue }

            var font = baseFont
            if let intent = run.inlinePresentationIntent {
                if intent.contains(.code) {
                    font = NSFont.monospacedSystemFont(ofSize: max(11, baseFont.pointSize - 1), weight: .regular)
                } else {
                    if intent.contains(.stronglyEmphasized) {
                        font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
                    }
                    if intent.contains(.emphasized) {
                        font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
                    }
                }
            }

            var attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .paragraphStyle: paragraph
            ]

            if let intent = run.inlinePresentationIntent, intent.contains(.strikethrough) {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }

            if let url = run.link {
                attrs[.link] = url
                attrs[.foregroundColor] = linkColor
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                attrs[.underlineColor] = linkColor.withAlphaComponent(0.55)
            } else {
                attrs[.foregroundColor] = textColor
            }

            mutable.append(NSAttributedString(string: chunk, attributes: attrs))
        }

        return mutable
    }

    static func resolveSRGB(_ color: NSColor, isDark: Bool) -> NSColor {
        let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        var resolved = color
        if let appearance {
            appearance.performAsCurrentDrawingAppearance {
                resolved = color.usingColorSpace(.sRGB) ?? color
            }
        } else {
            resolved = color.usingColorSpace(.sRGB) ?? color
        }
        return resolved
    }

    /// Resolves normal and hover link colors for the active appearance.
    static func resolvedLinkColors(baseAccent: NSColor, isDark: Bool) -> (normal: NSColor, hover: NSColor) {
        let resolved = resolveSRGB(baseAccent, isDark: isDark)

        let hover: NSColor
        if isDark {
            hover = resolved.blended(withFraction: 0.22, of: .white) ?? resolved
        } else {
            hover = resolved.blended(withFraction: 0.28, of: .black) ?? resolved
        }
        return (resolved, hover)
    }

    private static func inlineMarkdownAttributedString(from segment: String) -> AttributedString {
        if let attr = try? AttributedString(
            markdown: segment,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return attr
        }
        return AttributedString(segment)
    }

    private static func internalURL(host: String, queryKey: String, value: String) -> String {
        var comps = URLComponents()
        comps.scheme = "pata"
        comps.host = host
        comps.queryItems = [URLQueryItem(name: queryKey, value: value)]
        return comps.string ?? "pata://\(host)"
    }
}

// MARK: - Activity Text View

public struct ActivityTextView: View {
    @Environment(\.colorScheme) private var colorScheme
    public let text: String
    @ObservedObject public var state: AppState
    public let noteRefs: [String: String]

    public init(text: String, state: AppState, noteRefs: [String: String] = [:]) {
        self.text = text
        self.state = state
        self.noteRefs = noteRefs
    }

    private var contentBlocks: [ActivityContentBlock] {
        ActivityContentParser.parseBlocks(from: text)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(contentBlocks) { block in
                switch block {
                case .text(let str):
                    ActivityLinkTextRepresentable(
                        text: str,
                        vault: state.vault,
                        customAccentColor: state.customAccentColor,
                        colorScheme: colorScheme,
                        onOpenURL: handleURL
                    )
                case .image(let alt, let path):
                    ActivityImageView(alt: alt, path: path, state: state)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @discardableResult
    private func handleURL(_ url: URL) -> Bool {
        if url.scheme == "pata", url.host == "note" {
            let targetName = extractTargetParam(from: url, queryKey: "name")
            if let targetId = noteDestination(named: targetName) {
                state.navigateToNote(noteId: targetId)
            }
            return true
        } else if url.scheme == "pata", url.host == "file" {
            let targetPath = extractTargetParam(from: url, queryKey: "path")
            openFile(targetPath)
            return true
        } else if url.scheme == "http" || url.scheme == "https" {
            NSWorkspace.shared.open(url)
            return true
        }
        return false
    }

    private func extractTargetParam(from url: URL, queryKey: String) -> String {
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let val = comps.queryItems?.first(where: { $0.name == queryKey })?.value {
            return val
        }
        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return path.removingPercentEncoding ?? path
    }

    func noteDestination(named name: String) -> String? {
        guard let vault = state.vault else { return nil }
        let notes = vault.index.listNotes().reduce(into: [String: Note]()) { $0[$1.id] = $1 }
        return Links.resolveTextRef(name: name, noteRefs: noteRefs, notes: notes)
    }

    private func openFile(_ relativeOrFileName: String) {
        if let full = ActivityFileHelper.resolveVaultFilePath(relativeOrFileName, vault: state.vault) {
            NSWorkspace.shared.open(URL(fileURLWithPath: full))
        }
    }
}

// MARK: - AppKit Link Text View (Underline + Pointing Hand + Hover Highlight)

@MainActor
struct ActivityLinkTextRepresentable: NSViewRepresentable {
    let text: String
    let vault: Vault?
    let customAccentColor: Color?
    let colorScheme: ColorScheme
    let onOpenURL: (URL) -> Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(onOpenURL: onOpenURL)
    }

    func makeNSView(context: Context) -> ActivityLinkNSTextView {
        let tv = ActivityLinkNSTextView()
        tv.delegate = context.coordinator
        applyContent(to: tv)
        return tv
    }

    func updateNSView(_ nsView: ActivityLinkNSTextView, context: Context) {
        context.coordinator.onOpenURL = onOpenURL
        applyContent(to: nsView)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ActivityLinkNSTextView, context: Context) -> CGSize? {
        return nsView.measureSize(forProposedWidth: proposal.width)
    }

    private func applyContent(to textView: ActivityLinkNSTextView) {
        let isDark = colorScheme == .dark
        let baseAccent = customAccentColor.map { NSColor($0) } ?? NSColor.controlAccentColor
        let colors = ActivityTextFormatter.resolvedLinkColors(baseAccent: baseAccent, isDark: isDark)
        let resolvedLabel = ActivityTextFormatter.resolveSRGB(.labelColor, isDark: isDark)

        let nsAttr = ActivityTextFormatter.buildNSAttributedString(
            from: text,
            vault: vault,
            baseFont: .systemFont(ofSize: 14),
            textColor: resolvedLabel,
            linkColor: colors.normal
        )
        textView.updateContent(nsAttr, hoverColor: colors.hover)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var onOpenURL: (URL) -> Bool

        init(onOpenURL: @escaping (URL) -> Bool) {
            self.onOpenURL = onOpenURL
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            let url: URL?
            if let u = link as? URL {
                url = u
            } else if let nsUrl = link as? NSURL {
                url = nsUrl as URL
            } else if let str = link as? String {
                url = URL(string: str)
            } else {
                url = nil
            }
            guard let url else { return false }
            return onOpenURL(url)
        }

        func textView(_ textView: NSTextView, willDisplayToolTip tooltip: String, forCharacterAt charIndex: Int) -> String? {
            // Suppress default URL tooltips (e.g. pata://note?name=...) on hover
            return nil
        }
    }
}

final class ActivityLinkNSTextView: NSTextView {
    private var hoverTrackingArea: NSTrackingArea?
    private var hoveredLinkRange: NSRange?
    private var hoverLinkColor: NSColor = .controlAccentColor

    override init(frame frameRect: NSRect, textContainer: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: textContainer)
        setup()
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        isEditable = false
        isSelectable = true
        isRichText = true
        importsGraphics = false
        drawsBackground = false
        focusRingType = .none
        allowsUndo = false
        usesFindBar = false
        textContainerInset = .zero
        textContainer?.lineFragmentPadding = 0
        textContainer?.widthTracksTextView = false
        isHorizontallyResizable = false
        isVerticallyResizable = false
        // Empty linkTextAttributes lets our per-run underline/color & hover temporary attributes take full effect
        linkTextAttributes = [:]
    }

    func updateContent(_ attributed: NSAttributedString, hoverColor: NSColor) {
        self.hoverLinkColor = hoverColor
        if let storage = textStorage, storage.isEqual(to: attributed) {
            return
        }
        clearHoverHighlight()
        textStorage?.setAttributedString(attributed)
        if bounds.width > 0 {
            textContainer?.containerSize = NSSize(width: bounds.width, height: .greatestFiniteMagnitude)
        }
        invalidateIntrinsicContentSize()
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }

    func measureSize(forProposedWidth proposedWidth: CGFloat?) -> CGSize {
        guard let layoutManager, let textContainer else {
            return CGSize(width: proposedWidth ?? 200, height: 18)
        }

        let previousSize = textContainer.containerSize
        let isConstrained: Bool
        let targetWidth: CGFloat

        if let w = proposedWidth, w.isFinite {
            if w <= 0 {
                return CGSize(width: 0, height: 18)
            }
            targetWidth = w
            isConstrained = true
        } else {
            targetWidth = .greatestFiniteMagnitude
            isConstrained = false
        }

        textContainer.containerSize = NSSize(width: targetWidth, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)

        if bounds.width > 0 {
            textContainer.containerSize = NSSize(width: bounds.width, height: .greatestFiniteMagnitude)
        } else {
            textContainer.containerSize = previousSize
        }

        let measuredWidth = isConstrained ? targetWidth : max(1, ceil(used.width))
        let measuredHeight = max(18, ceil(used.height))
        return CGSize(width: measuredWidth, height: measuredHeight)
    }

    override func layout() {
        super.layout()
        if let textContainer, bounds.width > 0, abs(textContainer.containerSize.width - bounds.width) > 0.5 {
            textContainer.containerSize = NSSize(width: bounds.width, height: .greatestFiniteMagnitude)
            window?.invalidateCursorRects(for: self)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard let storage = textStorage,
              let layoutManager,
              let textContainer,
              storage.length > 0 else { return }

        layoutManager.ensureLayout(for: textContainer)
        let fullRange = NSRange(location: 0, length: storage.length)
        storage.enumerateAttribute(.link, in: fullRange, options: []) { value, range, _ in
            guard value != nil else { return }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            layoutManager.enumerateEnclosingRects(
                forGlyphRange: glyphRange,
                withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                in: textContainer
            ) { rect, _ in
                let adjusted = rect.offsetBy(dx: self.textContainerOrigin.x, dy: self.textContainerOrigin.y)
                self.addCursorRect(adjusted, cursor: .pointingHand)
            }
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let newHovered = linkRange(at: event.locationInWindow)
        if newHovered != hoveredLinkRange {
            clearHoverHighlight()
            if let range = newHovered {
                applyHoverHighlight(for: range)
            }
            hoveredLinkRange = newHovered
        }

        if newHovered != nil {
            NSCursor.pointingHand.set()
        } else {
            super.mouseMoved(with: event)
        }
    }

    override func mouseExited(with event: NSEvent) {
        clearHoverHighlight()
        super.mouseExited(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        if selectedRange().length > 0 {
            return super.menu(for: event)
        }
        return nil
    }

    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }

    private func linkRange(at windowPoint: NSPoint) -> NSRange? {
        guard let layoutManager,
              let textContainer,
              let storage = textStorage,
              storage.length > 0 else { return nil }

        let viewPoint = convert(windowPoint, from: nil)
        guard bounds.contains(viewPoint) else { return nil }

        let containerPoint = NSPoint(
            x: viewPoint.x - textContainerOrigin.x,
            y: viewPoint.y - textContainerOrigin.y
        )

        layoutManager.ensureLayout(for: textContainer)
        var fraction: CGFloat = 0
        let charIndex = layoutManager.characterIndex(
            for: containerPoint,
            in: textContainer,
            fractionOfDistanceBetweenInsertionPoints: &fraction
        )
        guard charIndex < storage.length else { return nil }

        let glyphIndex = layoutManager.glyphIndexForCharacter(at: charIndex)
        let glyphRect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 1), in: textContainer)
        let adjustedRect = glyphRect.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
        guard adjustedRect.contains(viewPoint) else { return nil }

        var effectiveRange = NSRange(location: 0, length: 0)
        if storage.attribute(.link, at: charIndex, effectiveRange: &effectiveRange) != nil {
            return effectiveRange
        }
        return nil
    }

    private func applyHoverHighlight(for range: NSRange) {
        guard let layoutManager, let storage = textStorage else { return }
        guard range.location != NSNotFound, range.location + range.length <= storage.length else { return }
        layoutManager.addTemporaryAttributes([
            .foregroundColor: hoverLinkColor,
            .underlineColor: hoverLinkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue
        ], forCharacterRange: range)
    }

    private func clearHoverHighlight() {
        defer { hoveredLinkRange = nil }
        guard let layoutManager, let storage = textStorage, let old = hoveredLinkRange else { return }
        let safeRange = NSIntersectionRange(old, NSRange(location: 0, length: storage.length))
        guard safeRange.length > 0 else { return }
        layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: safeRange)
        layoutManager.removeTemporaryAttribute(.underlineColor, forCharacterRange: safeRange)
        layoutManager.removeTemporaryAttribute(.underlineStyle, forCharacterRange: safeRange)
    }
}

// MARK: - Color Extension

extension Color {
    public static var emeraldColor: Color {
        Color(red: 4/255, green: 120/255, blue: 87/255)
    }
    public static var stoneBadgeBg: Color {
        Color(nsColor: .separatorColor).opacity(0.3)
    }
    public static var stoneSelectedBg: Color {
        Color(nsColor: .selectedContentBackgroundColor).opacity(0.2)
    }
    public static var stoneTagBg: Color {
        Color(red: 4/255, green: 120/255, blue: 87/255).opacity(0.1)
    }
    public static var roseBadgeText: Color {
        Color(red: 225/255, green: 29/255, blue: 72/255)
    }
    public static var roseBadgeBg: Color {
        Color(red: 225/255, green: 29/255, blue: 72/255).opacity(0.12)
    }
    public static var amberBadgeText: Color {
        Color(red: 217/255, green: 119/255, blue: 6/255)
    }
    public static var amberBadgeBg: Color {
        Color(red: 217/255, green: 119/255, blue: 6/255).opacity(0.12)
    }
}
