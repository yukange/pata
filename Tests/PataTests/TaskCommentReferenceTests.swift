import Testing
import Foundation
import AppKit
import SwiftUI
@testable import PataCore
@testable import PataUI

@Suite("Task Comment Reference & Attachment Tests")
struct TaskCommentReferenceTests {

    @Test("ActivityContentParser correctly parses mixed text and markdown images")
    func testActivityContentParser() {
        let text = """
        已完成原型评审，确认效果如下：
        ![评审截图](../files/review.png)
        详细需求及会议记录见附件：
        [需求说明书.pdf](../files/spec.pdf)
        以及关联笔记 [[项目复盘]]
        """

        let blocks = ActivityContentParser.parseBlocks(from: text)

        #expect(blocks.count == 3)
        if case .text(let t0) = blocks[0] {
            #expect(t0.contains("已完成原型评审"))
        } else {
            Issue.record("Expected first block to be text")
        }

        if case .image(let alt, let path) = blocks[1] {
            #expect(alt == "评审截图")
            #expect(path == "../files/review.png")
        } else {
            Issue.record("Expected second block to be image")
        }

        if case .text(let t2) = blocks[2] {
            #expect(t2.contains("详细需求及会议记录"))
            #expect(t2.contains("[需求说明书.pdf](../files/spec.pdf)"))
            #expect(t2.contains("[[项目复盘]]"))
            #expect(!t2.hasPrefix("\n"))
        } else {
            Issue.record("Expected third block to be text")
        }
    }

    @Test("ActivityContentParser and ActivityFileHelper handle filenames with spaces and trim image-adjacent newlines")
    func testFilenamesWithSpacesAndNewlineTrimming() {
        let text = "截图如下：\n![Screen Shot 2026-12-03.png](../files/Screen Shot 2026-12-03.png)\n补充说明 [My Spec.pdf](../files/My Spec.pdf)"
        let blocks = ActivityContentParser.parseBlocks(from: text)

        #expect(blocks.count == 3)
        #expect(blocks[0] == .text("截图如下："))
        #expect(blocks[1] == .image(alt: "Screen Shot 2026-12-03.png", path: "../files/Screen Shot 2026-12-03.png"))
        #expect(blocks[2] == .text("补充说明 [My Spec.pdf](../files/My Spec.pdf)"))

        let refs = ActivityFileHelper.extractReferencedFiles(from: text)
        #expect(refs == ["../files/My Spec.pdf", "../files/Screen Shot 2026-12-03.png"])

        let formattedImg = CommentAttachmentHelper.formatMarkdownAttachment(
            filename: "Screen Shot 2026-12-03.png",
            relPath: "files/Screen Shot 2026-12-03.png"
        )
        #expect(formattedImg == "![Screen Shot 2026-12-03.png](../files/Screen%20Shot%202026-12-03.png)")

        let formattedPdf = CommentAttachmentHelper.formatMarkdownAttachment(
            filename: "My Spec.pdf",
            relPath: "files/My Spec.pdf"
        )
        #expect(formattedPdf == "[My Spec.pdf](../files/My%20Spec.pdf)")
    }

    @Test("CommentAttachmentHelper identifies image extensions correctly")
    func testImageExtensionIdentification() {
        #expect(CommentAttachmentHelper.isImageFile("photo.png"))
        #expect(CommentAttachmentHelper.isImageFile("photo.JPG"))
        #expect(CommentAttachmentHelper.isImageFile("photo.jpeg"))
        #expect(CommentAttachmentHelper.isImageFile("animated.gif"))
        #expect(CommentAttachmentHelper.isImageFile("vector.svg"))
        #expect(CommentAttachmentHelper.isImageFile("image.webp"))
        #expect(CommentAttachmentHelper.isImageFile("apple.heic"))

        #expect(!CommentAttachmentHelper.isImageFile("document.pdf"))
        #expect(!CommentAttachmentHelper.isImageFile("archive.zip"))
        #expect(!CommentAttachmentHelper.isImageFile("notes.md"))
        #expect(!CommentAttachmentHelper.isImageFile("data.json"))
    }

    @Test("Creating and updating task activity with note_refs, file links and images")
    func testTaskActivityNoteRefsAndFileLinks() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("pata_comment_test_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let vault = try Vault(rootPath: tmpDir.path)

        // 1. Create a note to reference
        let note = try vault.createNote(title: "架构设计", body: "# 架构设计方案")

        // 2. Import an image and a file into vault
        let dummyImageData = "fake_png_data".data(using: .utf8)!
        let imgRelPath = try vault.importFileData(dummyImageData, filename: "arch.png")
        #expect(imgRelPath == "files/arch.png")

        let dummyDocData = "fake_pdf_data".data(using: .utf8)!
        let docRelPath = try vault.importFileData(dummyDocData, filename: "spec.pdf")
        #expect(docRelPath == "files/spec.pdf")

        // 3. Create a task
        let task = try vault.createTask(title: "主任务")

        // 4. Create an activity referencing the note, file and image
        let commentBody = """
        参考笔记 [[架构设计]]，效果图如下：
        ![架构图](../\(imgRelPath))
        附件文档：[需求规范](../\(docRelPath))
        """

        let act = try vault.createActivity(
            taskId: task.id,
            date: "2026-11-10",
            body: commentBody,
            noteRefs: ["架构设计": note.id]
        )

        #expect(act.noteRefs["架构设计"] == note.id)
        #expect(act.body.contains("![架构图](../files/arch.png)"))
        #expect(act.body.contains("[需求规范](../files/spec.pdf)"))

        // Verify loaded from disk via rescan
        try vault.rescan()
        let reloadedTask = vault.index.getTask(task.id)
        #expect(reloadedTask != nil)
        #expect(reloadedTask?.activities.count == 1)
        let reloadedAct = reloadedTask?.activities.first
        #expect(reloadedAct?.noteRefs["架构设计"] == note.id)
        #expect(reloadedAct?.body == commentBody)

        // 5. Update the activity to reference a new note and remove the old note
        let note2 = try vault.createNote(title: "二次评审", body: "评审记录")
        let updatedBody = "最新进展见 [[二次评审]]，旧内容已归档。"
        let updatedAct = try vault.updateActivity(
            id: act.id,
            body: updatedBody,
            noteRefs: ["二次评审": note2.id]
        )

        #expect(updatedAct.noteRefs["二次评审"] == note2.id)
        #expect(updatedAct.noteRefs["架构设计"] == nil)

        try vault.rescan()
        let reloadedTaskAfterUpdate = vault.index.getTask(task.id)
        let actAfterUpdate = reloadedTaskAfterUpdate?.activities.first
        #expect(actAfterUpdate?.noteRefs["二次评审"] == note2.id)
        #expect(actAfterUpdate?.noteRefs["架构设计"] == nil)
    }

    @Test("ActivityTextFormatter strips wikilink brackets, preserves literal filenames, and applies underline styling")
    func testActivityTextFormatterStripsBracketsAndAppliesUnderline() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("pata_formatter_test_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let vault = try Vault(rootPath: tmpDir.path)
        _ = try vault.createNote(title: "架构设计", body: "# 架构")
        _ = try vault.importFileData("pdf".data(using: .utf8)!, filename: "report_v1_final.pdf")
        _ = try vault.importFileData("pdf".data(using: .utf8)!, filename: "spec.pdf")

        let raw = "参考 [[架构设计]] 与 [[report_v1_final.pdf]]，附件 [需求规范](../files/spec.pdf)，字面量 \\[[原文]]"
        let linkColor = NSColor.systemBlue
        let nsAttr = ActivityTextFormatter.buildNSAttributedString(
            from: raw,
            vault: vault,
            baseFont: .systemFont(ofSize: 14),
            textColor: .labelColor,
            linkColor: linkColor
        )

        let rendered = nsAttr.string
        #expect(rendered == "参考 架构设计 与 report_v1_final.pdf，附件 需求规范，字面量 [[原文]]")
        #expect(!rendered.contains("[[架构设计]]"))
        #expect(!rendered.contains("[[report_v1_final.pdf]]"))

        let nsRendered = rendered as NSString
        let noteRange = nsRendered.range(of: "架构设计")
        #expect(noteRange.location != NSNotFound)
        let noteAttrs = nsAttr.attributes(at: noteRange.location, effectiveRange: nil)
        #expect((noteAttrs[.link] as? URL)?.absoluteString == "pata://note?name=%E6%9E%B6%E6%9E%84%E8%AE%BE%E8%AE%A1")
        #expect((noteAttrs[.underlineStyle] as? Int) == NSUnderlineStyle.single.rawValue)
        #expect(noteAttrs[.underlineColor] != nil)
        #expect((noteAttrs[.foregroundColor] as? NSColor) == linkColor)

        let fileWikiRange = nsRendered.range(of: "report_v1_final.pdf")
        #expect(fileWikiRange.location != NSNotFound)
        let fileWikiAttrs = nsAttr.attributes(at: fileWikiRange.location, effectiveRange: nil)
        #expect((fileWikiAttrs[.link] as? URL)?.absoluteString == "pata://file?path=report_v1_final.pdf")
        #expect((fileWikiAttrs[.underlineStyle] as? Int) == NSUnderlineStyle.single.rawValue)

        let mdFileRange = nsRendered.range(of: "需求规范")
        #expect(mdFileRange.location != NSNotFound)
        let mdFileAttrs = nsAttr.attributes(at: mdFileRange.location, effectiveRange: nil)
        #expect((mdFileAttrs[.link] as? URL)?.host == "file")
        #expect((mdFileAttrs[.underlineStyle] as? Int) == NSUnderlineStyle.single.rawValue)

        let escapedRange = nsRendered.range(of: "[[原文]]")
        #expect(escapedRange.location != NSNotFound)
        let escapedAttrs = nsAttr.attributes(at: escapedRange.location, effectiveRange: nil)
        #expect(escapedAttrs[.link] == nil)
        #expect(escapedAttrs[.underlineStyle] == nil)
    }

    @Test("ActivityLinkNSTextView measures layout, disables URL tooltips, and computes distinct hover link colors")
    @MainActor
    func testActivityLinkNSTextViewBehavior() {
        let lightColors = ActivityTextFormatter.resolvedLinkColors(baseAccent: .systemBlue, isDark: false)
        #expect(lightColors.normal != lightColors.hover)

        let darkColors = ActivityTextFormatter.resolvedLinkColors(baseAccent: .systemBlue, isDark: true)
        #expect(darkColors.normal != darkColors.hover)

        let nsAttr = ActivityTextFormatter.buildNSAttributedString(
            from: "打开 [[架构设计]] 查看详细说明，这里是一段比较长的文本用于测试自动换行和高度计算是否准确。",
            vault: nil,
            baseFont: .systemFont(ofSize: 14),
            textColor: .labelColor,
            linkColor: lightColors.normal
        )

        let tv = ActivityLinkNSTextView()
        let coordinator = ActivityLinkTextRepresentable.Coordinator(onOpenURL: { _ in true })
        tv.delegate = coordinator
        tv.updateContent(nsAttr, hoverColor: lightColors.hover)

        #expect(tv.linkTextAttributes?.isEmpty == true)
        #expect(tv.isEditable == false)
        #expect(tv.isSelectable == true)

        let singleLineOrWrapped = tv.measureSize(forProposedWidth: 220)
        #expect(singleLineOrWrapped.width == 220)
        #expect(singleLineOrWrapped.height > 20)

        let wider = tv.measureSize(forProposedWidth: 600)
        #expect(wider.width == 600)
        #expect(wider.height <= singleLineOrWrapped.height)

        let tooltip = coordinator.textView(tv, willDisplayToolTip: "pata://note?name=test", forCharacterAt: 3)
        #expect(tooltip == nil)
    }

    @Test("Composer inserts selected note reference while IME composition is active")
    @MainActor
    func testComposerInsertsReferenceDuringMarkedText() throws {
        final class Model: ObservableObject {
            @Published var text = ""
        }
        struct Harness: View {
            @ObservedObject var model: Model
            let state: AppState
            var body: some View {
                ActivityComposerBox(
                    text: $model.text,
                    placeholder: "记录进展...",
                    fontSize: 12,
                    inputHeight: 52,
                    state: state,
                    onSubmit: { (_: String) in }
                )
                .padding(12)
                .frame(width: 400, height: 100)
            }
        }

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("pata_composer_ime_test_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let bootVault = try Vault(rootPath: tmpDir.path)
        _ = try bootVault.createNote(title: "测试笔记", body: "内容")
        let state = AppState(loadPreferences: false, watchDayRollover: false)
        state.openVault(path: tmpDir.path, persist: false)
        defer { state.vault?.stopWatcher() }

        let model = Model()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 140),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let hosting = NSHostingView(rootView: Harness(model: model, state: state))
        window.contentView = hosting
        window.orderFrontRegardless()
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        window.layoutIfNeeded()
        defer { window.orderOut(nil) }

        func findScroll(_ view: NSView) -> CommentScrollView? {
            if let hit = view as? CommentScrollView { return hit }
            for sub in view.subviews {
                if let hit = findScroll(sub) { return hit }
            }
            return nil
        }
        guard let scroll = findScroll(hosting) else {
            Issue.record("composer scroll view not found")
            return
        }

        let tv = scroll.textView
        window.makeFirstResponder(tv)
        tv.insertTextAtCursor("[[")
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        tv.setMarkedText(
            "ce",
            selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: 2, length: 0)
        )
        #expect(tv.hasMarkedText())

        let returnEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: 36
        )!
        tv.keyDown(with: returnEvent)
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        window.layoutIfNeeded()

        #expect(tv.string == "[[测试笔记]] ")
        #expect(model.text == "[[测试笔记]] ")
        #expect(!tv.hasMarkedText())
    }
}
