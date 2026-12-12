import SwiftUI

// A separate hit target keeps a long press on the title available for file actions.
struct PreviewControl: View {
    @EnvironmentObject private var player: PlayerViewModel
    let url: URL
    var body: some View {
        PreviewTouch(url: url, player: player, active: player.previewURL == url)
            .frame(width: 44, height: 44)
    }
}

private struct PreviewTouch: UIViewRepresentable {
    let url: URL
    let player: PlayerViewModel
    let active: Bool

    @MainActor final class Button: UIButton {
        weak var model: PlayerViewModel?
        var file: URL?
        var ticket: UUID?
        var previewHeld = false

        func finish() {
            if let ticket { model?.endPreview(ticket) }
            ticket = nil
            previewHeld = false
        }

        @objc func press(_ gesture: UILongPressGestureRecognizer) {
            switch gesture.state {
            case .began:
                guard let file else { return }
                previewHeld = true
                ticket = model?.beginPreview(file)
            case .changed:
                if !bounds.insetBy(dx: -10, dy: -10).contains(gesture.location(in: self)) { finish() }
            case .ended, .failed, .cancelled:
                if previewHeld { finish() }
            default: break
            }
        }

        @objc func tap() {
            guard !previewHeld, let file else { return }
            if model?.previewURL == file { finish() }
            else { ticket = model?.beginPreview(file, timed: true) }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { finish() }
        }
    }

    func makeUIView(context: Context) -> Button {
        let button = Button(type: .system)
        let press = UILongPressGestureRecognizer(target: button, action: #selector(Button.press(_:)))
        press.minimumPressDuration = 0.35
        press.allowableMovement = 10
        button.addGestureRecognizer(press)
        button.addTarget(button, action: #selector(Button.tap), for: .touchUpInside)
        button.accessibilityIdentifier = "preview." + url.lastPathComponent
        button.accessibilityHint = L10n.string("长按试听，松手返回。点按试听五秒。")
        return button
    }

    func updateUIView(_ button: Button, context: Context) {
        if button.file != url { button.finish() }
        button.file = url
        button.model = player
        button.setImage(UIImage(systemName: active ? "stop.circle.fill" : "ear"), for: .normal)
        button.accessibilityLabel = L10n.string(active ? "停止试听" : "试听") + " " + MediaLibrary.displayName(for: url)
        button.tintColor = active ? .systemOrange : .secondaryLabel
    }

    static func dismantleUIView(_ uiView: Button, coordinator: ()) { uiView.finish() }
}
