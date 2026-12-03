import Testing
import Foundation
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
}
