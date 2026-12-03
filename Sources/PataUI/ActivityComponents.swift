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

// MARK: - Activity Text View

public struct ActivityTextView: View {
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
                    Text(attributedText(for: str))
                        .font(.system(size: 14))
                        .foregroundColor(.primary)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                case .image(let alt, let path):
                    ActivityImageView(alt: alt, path: path, state: state)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.openURL, OpenURLAction { url in
            if url.scheme == "pata", url.host == "note" {
                let targetName = extractTargetParam(from: url, queryKey: "name")
                if let targetId = noteDestination(named: targetName) {
                    state.navigateToNote(noteId: targetId)
                }
                return .handled
            } else if url.scheme == "pata", url.host == "file" {
                let targetPath = extractTargetParam(from: url, queryKey: "path")
                openFile(targetPath)
                return .handled
            }
            return .systemAction
        })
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

    private func attributedText(for str: String) -> AttributedString {
        let converted = convertLinksToMarkdown(text: str)
        if let attr = try? AttributedString(markdown: converted, options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            return attr
        }
        return AttributedString(str)
    }

    private func convertLinksToMarkdown(text: String) -> String {
        // 1. Convert wikilinks: [[name]]
        var result = convertWikilinks(text: text)

        // 2. Convert standard markdown file links: [label](files/...) or [label](../files/...)
        result = convertFileLinks(text: result)

        return result
    }

    private func internalURL(host: String, queryKey: String, value: String) -> String {
        var comps = URLComponents()
        comps.scheme = "pata"
        comps.host = host
        comps.queryItems = [URLQueryItem(name: queryKey, value: value)]
        return comps.string ?? "pata://\(host)"
    }

    private func convertWikilinks(text: String) -> String {
        let pattern = #"\\?\[\[([^\[\]\n]+)\]\]"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }

        let nsText = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: nsText.length))
        var result = ""
        var lastIndex = 0

        for match in matches {
            let fullRange = match.range(at: 0)
            let titleRange = match.range(at: 1)
            let fullStr = nsText.substring(with: fullRange)

            if fullRange.location > lastIndex {
                result += nsText.substring(with: NSRange(location: lastIndex, length: fullRange.location - lastIndex))
            }

            let title = nsText.substring(with: titleRange)
            if fullStr.hasPrefix("\\") {
                result += "\\[[\(title)\\]]"
            } else if let v = state.vault, v.index.getFileResource(relativePath: "files/\(title)") != nil || v.index.listFiles().contains(where: { $0.name == title }) {
                let targetURL = internalURL(host: "file", queryKey: "path", value: title)
                result += "[\\[[\(title)\\]]](\(targetURL))"
            } else {
                let targetURL = internalURL(host: "note", queryKey: "name", value: title)
                result += "[\\[[\(title)\\]]](\(targetURL))"
            }
            lastIndex = fullRange.location + fullRange.length
        }

        if lastIndex < nsText.length {
            result += nsText.substring(with: NSRange(location: lastIndex, length: nsText.length - lastIndex))
        }

        return result
    }

    private func convertFileLinks(text: String) -> String {
        let nsText = text as NSString
        let matches = ActivityFileHelper.mdFileLinkRegex.matches(in: text, options: [], range: NSRange(location: 0, length: nsText.length))
        var result = ""
        var lastIndex = 0

        for match in matches {
            let fullRange = match.range(at: 0)
            let labelRange = match.range(at: 1)
            let urlRange = match.range(at: 2)

            let label = nsText.substring(with: labelRange)
            let urlStr = nsText.substring(with: urlRange).trimmingCharacters(in: .whitespacesAndNewlines)

            if fullRange.location > lastIndex {
                result += nsText.substring(with: NSRange(location: lastIndex, length: fullRange.location - lastIndex))
            }

            let cleanURL = urlStr.removingPercentEncoding ?? urlStr
            if cleanURL.hasPrefix("files/") || cleanURL.hasPrefix("../files/") {
                let targetURL = internalURL(host: "file", queryKey: "path", value: cleanURL)
                result += "[\(label)](\(targetURL))"
            } else {
                result += nsText.substring(with: fullRange)
            }

            lastIndex = fullRange.location + fullRange.length
        }

        if lastIndex < nsText.length {
            result += nsText.substring(with: NSRange(location: lastIndex, length: nsText.length - lastIndex))
        }

        return result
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
