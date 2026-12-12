import SwiftUI
import LocalAuthentication

struct PrivacyControls: View {
    @EnvironmentObject var settings: AppSettings
    @State private var unavailable = false

    var body: some View {
        Form {
            Section {
                Button("开启全部保护") {
                    settings.privateDisplay = true
                    settings.noHistory = true
                    enableLock()
                }
                Toggle("锁定资料库", isOn: Binding(get: { settings.libraryLock }, set: { enable in
                    if enable { enableLock() } else { settings.libraryLock = false }
                }))
                Toggle("隐藏对外播放信息", isOn: $settings.privateDisplay)
                    .accessibilityIdentifier("privacy.display")
                Toggle("无痕收听", isOn: $settings.noHistory)
                    .accessibilityIdentifier("privacy.history")
            } footer: {
                Text("上锁后需通过系统验证。原文件仍可从系统“文件”访问。隐藏播放信息时停用画中画和朗读。无痕收听不记录进度和睡前位置，手动收藏仍会保存。")
            }
        }
        .navigationTitle("隐私")
        .alert("请先设置设备密码", isPresented: $unavailable) { Button("好", role: .cancel) {} }
    }

    private func enableLock() {
        guard LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
            unavailable = true
            return
        }
        settings.libraryLock = true
    }
}

// The scene-level cover also hides presented sheets and full-screen galleries.
struct LibraryShield: UIViewRepresentable {
    var enabled: Bool
    var phase: ScenePhase

    final class Anchor: UIView {
        var changed: (() -> Void)?
        override func didMoveToWindow() { super.didMoveToWindow(); changed?() }
    }

    @MainActor
    final class Coordinator {
        var cover: UIWindow?
        var enabled = false
        var locked = false
        var phase: ScenePhase = .inactive
        var auth: LAContext?
        var unlockButton = UIButton(type: .system)

        func update(_ scene: UIWindowScene?, enabled: Bool, phase: ScenePhase) {
            if !enabled { locked = false }
            else if !self.enabled || phase == .background { locked = true }
            self.enabled = enabled
            self.phase = phase
            if phase == .background { auth?.invalidate(); auth = nil }
            guard let scene else { return }
            guard locked || phase != .active else {
                cover?.isHidden = true
                return
            }
            if cover?.windowScene !== scene {
                let window = UIWindow(windowScene: scene)
                window.windowLevel = .alert + 1
                let vc = UIViewController()
                vc.view.backgroundColor = .systemBackground
                vc.view.accessibilityViewIsModal = true
                let title = UILabel()
                title.text = "Whisper"
                title.font = .preferredFont(forTextStyle: .title1)
                unlockButton = UIButton(type: .system)
                unlockButton.configuration = .filled()
                unlockButton.setTitle(L10n.string("解锁资料库"), for: .normal)
                unlockButton.addTarget(self, action: #selector(authenticate), for: .touchUpInside)
                let stack = UIStackView(arrangedSubviews: [title, unlockButton])
                stack.axis = .vertical
                stack.alignment = .center
                stack.spacing = 20
                stack.translatesAutoresizingMaskIntoConstraints = false
                vc.view.addSubview(stack)
                NSLayoutConstraint.activate([stack.centerXAnchor.constraint(equalTo: vc.view.centerXAnchor),
                                             stack.centerYAnchor.constraint(equalTo: vc.view.centerYAnchor)])
                window.rootViewController = vc
                cover = window
            }
            unlockButton.isHidden = !locked || phase != .active
            cover?.isHidden = false
        }

        @objc func authenticate() {
            guard auth == nil, phase == .active else { return }
            let context = LAContext()
            auth = context
            Task { @MainActor [weak self] in
                let success = try? await context.evaluatePolicy(.deviceOwnerAuthentication,
                                                               localizedReason: L10n.string("解锁资料库"))
                guard let self, self.auth === context else { return }
                self.auth = nil
                if success == true && self.phase != .background {
                    self.locked = false
                    self.cover?.isHidden = self.phase == .active
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> Anchor {
        let anchor = Anchor()
        let owner = context.coordinator
        anchor.changed = { [weak anchor, weak owner] in
            guard let owner else { return }
            owner.update(anchor?.window?.windowScene, enabled: owner.enabled, phase: owner.phase)
        }
        return anchor
    }
    func updateUIView(_ uiView: Anchor, context: Context) {
        context.coordinator.update(uiView.window?.windowScene, enabled: enabled, phase: phase)
    }
    static func dismantleUIView(_ uiView: Anchor, coordinator: Coordinator) {
        coordinator.auth?.invalidate()
        coordinator.cover?.isHidden = true
        coordinator.cover = nil
    }
}
