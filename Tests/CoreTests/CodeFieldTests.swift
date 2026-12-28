import AppKit
import SwiftUI
import Testing
@testable import TunscaleUI

// Use a private pasteboard so this test never reads or changes the user's clipboard.
@MainActor private final class TestEditor: NSTextView {
    let board = NSPasteboard.withUniqueName()

    override func paste(_ sender: Any?) {
        _ = readSelection(from: board, type: .string)
    }
}

@MainActor struct CodeFieldTests {
    @Test func pasteIntoOTP() async throws {
        _ = NSApplication.shared
        var value = ""
        let binding = Binding<String>(get: { value }, set: { value = $0 })
        let panel = MenuPanel(root: CodeField(code: binding, focusOnShow: true, submit: {}).frame(width: 260))
        let editor = TestEditor()
        editor.isFieldEditor = true
        editor.isEditable = true
        defer {
            panel.dismiss()
            editor.board.releaseGlobally()
        }
        let bounds = try #require(NSScreen.main?.visibleFrame)
        panel.present(at: CGPoint(x: bounds.midX, y: bounds.maxY - 5), within: bounds)
        try await Task.sleep(for: .milliseconds(150))
        let field = try #require(panel.firstResponder as? NSTextView)
        func shortcut(_ key: String, _ code: UInt16) throws -> Bool {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: .command, timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
            return panel.performKeyEquivalent(with: event)
        }
        editor.board.setString("012345", forType: .string)
        try #require(field.readSelection(from: editor.board, type: .string))
        #expect(value == "012345")
        #expect(try shortcut("a", 0))
        #expect(field.selectedRange().length == 6)

        editor.board.clearContents()
        editor.board.setString("000721", forType: .string)
        try #require(field.readSelection(from: editor.board, type: .string))
        #expect(value == "000721")

        // Exercise the panel shortcut with an editor that overrides paste(_:)
        // to use the test pasteboard instead of the system pasteboard.
        panel.contentView?.addSubview(editor)
        try #require(panel.makeFirstResponder(editor))
        try #require(panel.firstResponder === editor)
        #expect(try shortcut("v", 9))
        #expect(editor.string == "000721")
        #expect(try shortcut("ф", 0))
        #expect(try shortcut("м", 9))
        #expect(editor.string == "000721")
    }
}
