import AppKit
import CmuxTerminal
import CmuxTerminalCore

extension GhosttyNSView {
    func recordDirectAgentHibernationTerminalInput() {
        guard let terminalSurface else { return }
        GhosttyApp.terminalSurfaceRuntimeDependencies
            .hibernationRecorder.recordTerminalInput(
                workspaceId: terminalSurface.tabId,
                panelId: terminalSurface.id
            )
    }

    @IBAction func paste(_ sender: Any?) {
        guard prepareSurfaceForPaste(reason: "paste.missingSurface") else {
            return
        }
        recordDirectAgentHibernationTerminalInput()
        if performBindingAction("paste_from_clipboard") {
            terminalSurface?.didAcceptExplicitInput()
        }
    }

    /// Pastes clipboard text as plain text, stripping any rich formatting.
    @IBAction func pasteAsPlainText(_ sender: Any?) {
        guard prepareSurfaceForPaste(
            reason: "pasteAsPlainText.missingSurface"
        ) else {
            return
        }
        recordDirectAgentHibernationTerminalInput()
        if performBindingAction("paste_from_clipboard") {
            terminalSurface?.didAcceptExplicitInput()
        }
    }

    /// The clipboard's plain text when it spans several lines, the case where
    /// "Paste as One Line" differs from Paste.
    var multiLineClipboardPlainText: String? {
        guard let pasteboard = GhosttyApp.terminalPasteboard.pasteboard(for: GHOSTTY_CLIPBOARD_STANDARD),
              let text = GhosttyApp.terminalPasteboard.fallbackPlainTextContents(from: pasteboard),
              TerminalPasteLineJoin(text).spansMultipleLines else {
            return nil
        }
        return text
    }

    /// Pastes the clipboard's plain text with its line breaks joined into one
    /// line, so a command that was copied with a break at every wrap point
    /// reaches the shell whole. Reads the clipboard off the main thread when
    /// a paste preparation service is available so slow clipboard providers
    /// cannot stall the UI.
    @IBAction func pasteAsOneLine(_ sender: Any?) {
        guard prepareSurfaceForPaste(reason: "pasteAsOneLine.missingSurface"),
              let pasteboard = GhosttyApp.terminalPasteboard.pasteboard(for: GHOSTTY_CLIPBOARD_STANDARD) else {
            return
        }
        recordDirectAgentHibernationTerminalInput()
        if let preparationService = imageTransferPreparation {
            let expectedSurface = terminalSurface
            let expectedGeneration = expectedSurface?.runtimeSurfaceGeneration
            let request = TerminalPasteboardReadRequest(pasteboard: pasteboard)
            Task { @MainActor [weak self, weak expectedSurface] in
                let prepared = await preparationService.prepare(
                    request: request,
                    mode: .plainText
                )
                guard let self,
                      let expectedSurface,
                      self.terminalSurface === expectedSurface,
                      expectedSurface.runtimeSurfaceGeneration == expectedGeneration,
                      case .insertText(let text) = prepared else {
                    return
                }
                let joined = TerminalPasteLineJoin(text).joined
                guard !joined.isEmpty else { return }
                if expectedSurface.sendTextResult(joined) {
                    expectedSurface.didAcceptExplicitInput()
                }
            }
            return
        }
        guard let text = multiLineClipboardPlainText else { return }
        let joined = TerminalPasteLineJoin(text).joined
        guard !joined.isEmpty else { return }
        _ = terminalSurface?.sendTextResult(joined)
    }
}
