import SwiftUI
import UIKit

struct BottomChromeView: View {
    @Binding var selectedTab: AppTab
    let isCompact: Bool
    let showsMiniPlayer: Bool
    let activeCompactTab: AppTab?
    let expandChrome: () -> Void
    let expandPlayer: () -> Void
    let openSearch: () -> Void
    @Namespace private var chromeNamespace
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var chromeMode: ChromeMode {
        if !showsMiniPlayer {
            return .tabsOnly
        }
        return isCompact ? .compact : .expanded
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            switch chromeMode {
            case .tabsOnly:
                tabOnlyChrome
            case .compact:
                compactChrome
            case .expanded:
                expandedChrome
            }
        }
        .animation(chromeAnimation, value: chromeMode)
        .animation(chromeAnimation, value: selectedTab)
    }

    private var expandedChrome: some View {
        VStack(spacing: 9) {
            MiniPlayerView(style: .wide, expand: expandPlayer)
                .matchedGeometryEffect(
                    id: ChromeGeometryID.miniPlayer,
                    in: chromeNamespace,
                    properties: .frame,
                    anchor: .center
                )
                .reportMiniPlayerFrame()

            HStack(spacing: 12) {
                tabBar
                searchButton
            }
        }
        .transition(.opacity.combined(with: .scale(scale: 0.985, anchor: .bottom)))
    }

    private var tabOnlyChrome: some View {
        HStack(spacing: 12) {
            tabBar
            searchButton
        }
        .transition(.opacity.combined(with: .scale(scale: 0.985, anchor: .bottom)))
    }

    private var compactChrome: some View {
        HStack(spacing: 10) {
            compactCurrentTab

            MiniPlayerView(style: .compact, expand: expandPlayer)
                .matchedGeometryEffect(
                    id: ChromeGeometryID.miniPlayer,
                    in: chromeNamespace,
                    properties: .frame,
                    anchor: .center
                )
                .reportMiniPlayerFrame()
                .layoutPriority(1)

            searchButton
        }
        .transition(.opacity.combined(with: .scale(scale: 0.985, anchor: .bottom)))
    }

    private var tabBar: some View {
        GeometryReader { proxy in
            let usesIconsOnly = proxy.size.width < 280 || dynamicTypeSize.isAccessibilitySize
            HStack(spacing: 4) {
                ForEach(AppTab.allCases) { tab in
                    Button {
                        withAnimation(chromeAnimation) {
                            selectedTab = tab
                        }
                    } label: {
                        VStack(spacing: usesIconsOnly ? 0 : 3) {
                            Image(systemName: tab.iconName)
                                .font(.title3.weight(.semibold))
                            if !usesIconsOnly {
                                Text(LocalizedStringKey(tab.title))
                                    .font(.caption2.weight(.semibold))
                                    .lineLimit(1)
                            }
                        }
                        .foregroundStyle(selectedTab == tab ? Color.red : Color.primary)
                        .frame(maxWidth: .infinity, minHeight: 58)
                        .background {
                            if selectedTab == tab {
                                Capsule().fill(Color(.tertiarySystemFill))
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(LocalizedStringKey(tab.title))
                    .accessibilityAddTraits(selectedTab == tab ? .isSelected : [])
                }
            }
            .padding(5)
            .background(.ultraThinMaterial, in: Capsule())
            .shadow(color: .black.opacity(0.10), radius: 16, y: 6)
        }
        // GeometryReader is greedy on both axes. Pinning the height prevents it
        // from expanding the chrome to the full screen during mode transitions.
        .frame(minWidth: 144, maxWidth: .infinity)
        .frame(height: BottomChromeMetrics.tabBarHeight)
        .layoutPriority(1)
    }

    private var compactCurrentTab: some View {
        Button(action: expandChrome) {
            Image(systemName: (activeCompactTab ?? selectedTab).iconName)
                .font(.title2.weight(.bold))
                .foregroundStyle(.red)
                .frame(width: 62, height: 62)
                .background(.ultraThinMaterial, in: Circle())
                .shadow(color: .black.opacity(0.10), radius: 14, y: 6)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("展开底栏")
    }

    private var searchButton: some View {
        Button(action: openSearch) {
            Image(systemName: "magnifyingglass")
                .font(.title.weight(.semibold))
                .foregroundStyle(.primary)
                .frame(width: 62, height: 62)
                .background(.ultraThinMaterial, in: Circle())
                .shadow(color: .black.opacity(0.10), radius: 14, y: 6)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("搜索")
    }

    private var chromeAnimation: Animation {
        .interactiveSpring(response: 0.32, dampingFraction: 0.9, blendDuration: 0.08)
    }
}

enum BottomChromeMetrics {
    static let tabBarHeight: CGFloat = 68
    static let expandedContentInset: CGFloat = 178
    static let compactContentInset: CGFloat = 112
    static let tabsOnlyContentInset: CGFloat = 112
    static let maximumChromeWidth: CGFloat = 760
    static let maximumContentWidth: CGFloat = 720

    static func contentInset(showsMiniPlayer: Bool, isCompact: Bool) -> CGFloat {
        guard showsMiniPlayer else { return tabsOnlyContentInset }
        return isCompact ? compactContentInset : expandedContentInset
    }

    /// Keeps scroll geometry stable while the chrome changes visual modes.
    static func stableScrollContentInset(showsMiniPlayer: Bool) -> CGFloat {
        showsMiniPlayer ? expandedContentInset : tabsOnlyContentInset
    }
}

struct ChromePanDirectionGate {
    static func accepts(velocity: CGPoint) -> Bool {
        let horizontal = abs(velocity.x)
        let vertical = abs(velocity.y)
        return vertical >= 40 && vertical > horizontal * 1.2
    }
}

struct ChromeScrollGeometry {
    static func canScroll(
        contentHeight: CGFloat,
        viewportHeight: CGFloat,
        insetTop: CGFloat,
        insetBottom: CGFloat
    ) -> Bool {
        contentHeight + insetTop + insetBottom > viewportHeight + 1
    }
}

enum ChromeScrollAction: Equatable {
    case none
    case compact
    case expand
}

struct ChromeScrollTracker {
    private var lastOffset: CGFloat?
    private var accumulatedDelta: CGFloat = 0

    mutating func update(offset: CGFloat, isInteractionLocked: Bool, isCompact: Bool) -> ChromeScrollAction {
        if isInteractionLocked {
            lastOffset = offset
            accumulatedDelta = 0
            return .none
        }

        guard let lastOffset else {
            self.lastOffset = offset
            return .none
        }

        let delta = offset - lastOffset
        self.lastOffset = offset
        return update(delta: delta, isInteractionLocked: false, isCompact: isCompact)
    }

    mutating func update(delta: CGFloat, isInteractionLocked: Bool, isCompact: Bool) -> ChromeScrollAction {
        if isInteractionLocked {
            accumulatedDelta = 0
            return .none
        }

        guard abs(delta) >= Self.noiseThreshold else { return .none }
        if accumulatedDelta.sign == delta.sign {
            accumulatedDelta += delta
        } else {
            accumulatedDelta = delta
        }

        if !isCompact, delta <= -Self.fastCompactDelta || accumulatedDelta <= -Self.compactThreshold {
            reset(keepLastOffset: true)
            return .compact
        }

        if isCompact, delta >= Self.fastExpandDelta || accumulatedDelta >= Self.expandThreshold {
            reset(keepLastOffset: true)
            return .expand
        }

        return .none
    }

    mutating func reset(keepLastOffset: Bool = false) {
        if !keepLastOffset {
            lastOffset = nil
        }
        accumulatedDelta = 0
    }

    private static let noiseThreshold: CGFloat = 0.35
    private static let compactThreshold: CGFloat = 18
    private static let fastCompactDelta: CGFloat = 12
    private static let expandThreshold: CGFloat = 24
    private static let fastExpandDelta: CGFloat = 16
}

struct ChromeLinkedPanObserver: UIViewRepresentable {
    let onDelta: (CGFloat) -> Void
    let onEnded: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onDelta: onDelta, onEnded: onEnded)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        context.coordinator.hostView = view
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onDelta = onDelta
        context.coordinator.onEnded = onEnded
        context.coordinator.hostView = uiView

        DispatchQueue.main.async {
            context.coordinator.installIfNeeded(from: uiView)
        }
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.uninstall()
    }

    @MainActor
    final class Coordinator: NSObject {
        var onDelta: (CGFloat) -> Void
        var onEnded: () -> Void
        weak var hostView: UIView?
        private weak var scrollView: UIScrollView?
        private weak var observedPanGesture: UIPanGestureRecognizer?
        private var lastContentOffsetY: CGFloat = 0
        private var lastPanTranslationY: CGFloat = 0
        private var isTrackingVerticalPan = false

        init(onDelta: @escaping (CGFloat) -> Void, onEnded: @escaping () -> Void) {
            self.onDelta = onDelta
            self.onEnded = onEnded
        }

        func installIfNeeded(from view: UIView) {
            guard let hostView,
                  let scrollView = hostView.nearestRelatedScrollView() else {
                return
            }
            guard self.scrollView !== scrollView else { return }
            uninstall()

            let panGesture = scrollView.panGestureRecognizer
            panGesture.addTarget(self, action: #selector(handlePan(_:)))
            self.scrollView = scrollView
            observedPanGesture = panGesture
        }

        func uninstall() {
            observedPanGesture?.removeTarget(self, action: #selector(handlePan(_:)))
            observedPanGesture = nil
            scrollView = nil
            lastContentOffsetY = 0
            lastPanTranslationY = 0
            isTrackingVerticalPan = false
        }

        @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
            switch recognizer.state {
            case .began:
                lastContentOffsetY = scrollView?.contentOffset.y ?? 0
                lastPanTranslationY = recognizer.translation(in: recognizer.view).y
                if let view = recognizer.view {
                    isTrackingVerticalPan = ChromePanDirectionGate.accepts(
                        velocity: recognizer.velocity(in: view)
                    )
                } else {
                    isTrackingVerticalPan = false
                }
            case .changed:
                guard isTrackingVerticalPan, let scrollView else { return }
                let currentOffsetY = scrollView.contentOffset.y
                let currentTranslationY = recognizer.translation(in: recognizer.view).y
                defer {
                    lastContentOffsetY = currentOffsetY
                    lastPanTranslationY = currentTranslationY
                }

                let canScroll = ChromeScrollGeometry.canScroll(
                    contentHeight: scrollView.contentSize.height,
                    viewportHeight: scrollView.bounds.height,
                    insetTop: scrollView.adjustedContentInset.top,
                    insetBottom: scrollView.adjustedContentInset.bottom
                )

                if canScroll {
                    // contentOffset increases while the finger moves upward.
                    onDelta(-(currentOffsetY - lastContentOffsetY))
                } else {
                    // Short folders can still collapse/expand the chrome even
                    // though their content has no vertical travel available.
                    onDelta(currentTranslationY - lastPanTranslationY)
                }
            case .ended, .cancelled, .failed:
                lastContentOffsetY = 0
                lastPanTranslationY = 0
                if isTrackingVerticalPan {
                    onEnded()
                }
                isTrackingVerticalPan = false
            default:
                break
            }
        }
    }
}

private extension UIView {
    func nearestSuperview<T: UIView>(of type: T.Type) -> T? {
        var candidate = superview
        while let view = candidate {
            if let matched = view as? T {
                return matched
            }
            candidate = view.superview
        }
        return nil
    }

    /// A representable used as a scroll view background is commonly a sibling
    /// of SwiftUI's backing UIScrollView rather than its descendant.
    func nearestRelatedScrollView() -> UIScrollView? {
        if let direct = nearestSuperview(of: UIScrollView.self) {
            return direct
        }

        var ancestor = superview
        while let candidate = ancestor {
            if let related = candidate.firstScrollableDescendant(excluding: self) {
                return related
            }
            ancestor = candidate.superview
        }
        return nil
    }

    func firstScrollableDescendant(excluding excludedView: UIView) -> UIScrollView? {
        for child in subviews where child !== excludedView {
            if let scrollView = child as? UIScrollView,
               scrollView.isScrollEnabled,
               !scrollView.isHidden {
                return scrollView
            }
            if let nested = child.firstScrollableDescendant(excluding: excludedView) {
                return nested
            }
        }
        return nil
    }
}

private enum ChromeMode: Equatable {
    case tabsOnly
    case compact
    case expanded
}

private enum ChromeGeometryID {
    static let miniPlayer = "bottomChrome.miniPlayer"
}

struct MiniPlayerFramePreferenceKey: PreferenceKey {
    static let defaultValue: CGRect = .zero

    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.width > 1, next.height > 1 {
            value = next
        }
    }
}

struct ChromeScrollOffsetPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = .zero

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

struct ChromeLinkedScrollOffsetReader: View {
    let coordinateSpaceName: String

    var body: some View {
        GeometryReader { proxy in
            Color.clear
                .preference(
                    key: ChromeScrollOffsetPreferenceKey.self,
                    value: proxy.frame(in: .named(coordinateSpaceName)).minY
                )
        }
        .frame(height: 0)
    }
}

private extension View {
    func reportMiniPlayerFrame() -> some View {
        background {
            GeometryReader { proxy in
                Color.clear
                    .preference(
                        key: MiniPlayerFramePreferenceKey.self,
                        value: proxy.frame(in: .global)
                    )
            }
        }
    }
}
