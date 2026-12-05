import AppKit
import MarkdownRender
@MainActor
extension DocumentWindowController {
    var isSpeakingDocument: Bool { speechCoordinator.isSpeaking }
    private var speechCoordinator: SpeechCoordinator {
        if let speechCoordinatorStorage { return speechCoordinatorStorage }
        let value = SpeechCoordinator()
        value.onWillSpeak = { [weak self, weak value] range in
            guard let self, let value else { return }
            speechCoordinator(value, willSpeak: range)
        }
        value.onDidFinish = { [weak self, weak value] in
            guard let self, let value else { return }
            speechCoordinatorDidFinish(value)
        }
        speechCoordinatorStorage = value
        return value
    }

    func speakSelectionOrDocument() {
        let selected = containerTextView.sourceSelectedRange
        let source = selected.length > 0
            ? selected
            : NSRange(location: 0, length: markdownDocument.storage.length)
        let text = containerTextView.renderedStringForSpeech(sourceRange: source)
        speechSourceRange = source
        if !speechCoordinator.speak(text) { containerTextView.speechHighlight = nil }
    }

    func stopSpeaking() {
        speechCoordinator.stop()
        containerTextView.speechHighlight = nil
    }

    func speechCoordinator(_ coordinator: SpeechCoordinator, willSpeak range: NSRange) {
        guard let source = containerTextView.sourceRangeForSpeechRange(range, within: speechSourceRange) else { return }
        containerTextView.speechHighlight = source
        containerTextView.scroll(toOffset: source.location, position: .visible, animated: false)
    }

    func speechCoordinatorDidFinish(_ coordinator: SpeechCoordinator) {
        containerTextView.speechHighlight = nil
    }
}
