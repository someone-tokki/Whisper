import SwiftUI

struct SwipeActionDragState {
    enum Axis {
        case horizontal
        case vertical
    }

    private(set) var offset: CGFloat = 0
    private(set) var axis: Axis?
    private var startOffset: CGFloat = 0

    var isTrackingHorizontally: Bool { axis == .horizontal }

    mutating func update(translation: CGSize, actionWidth: CGFloat) -> Bool {
        if axis == nil {
            let horizontal = abs(translation.width)
            let vertical = abs(translation.height)
            guard max(horizontal, vertical) >= 12 else { return false }
            if horizontal > vertical * 1.25 {
                axis = .horizontal
                startOffset = offset
            } else if vertical > horizontal * 1.1 {
                axis = .vertical
                startOffset = offset
                return false
            } else {
                return false
            }
        }

        guard axis == .horizontal else { return false }
        offset = min(0, max(-actionWidth, startOffset + translation.width))
        return true
    }

    mutating func finish(predictedTranslation: CGSize, actionWidth: CGFloat) -> Bool {
        defer {
            axis = nil
            startOffset = offset
        }
        guard axis == .horizontal else {
            offset = startOffset
            return offset < 0
        }
        let shouldOpen = offset < -actionWidth * 0.42
            || startOffset + predictedTranslation.width < -actionWidth
        offset = shouldOpen ? -actionWidth : 0
        return shouldOpen
    }

    mutating func close() {
        offset = 0
        axis = nil
        startOffset = 0
    }
}

/// A scroll-friendly trailing destructive action for rows hosted in ScrollView.
struct SwipeActionRow<Content: View>: View {
    let id: AnyHashable
    let isEnabled: Bool
    let actionLabel: String
    @Binding var openRowID: AnyHashable?
    let delete: () -> Void
    let onInteractionChanged: (Bool) -> Void
    @ViewBuilder let content: () -> Content

    @GestureState private var gestureActive = false
    @State private var dragState = SwipeActionDragState()
    @State private var isTrackingHorizontalSwipe = false

    private let actionWidth: CGFloat = 88

    var body: some View {
        ZStack(alignment: .trailing) {
            Button(role: .destructive, action: performDelete) {
                Label(LocalizedStringKey(actionLabel), systemImage: "trash")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: actionWidth)
                    .frame(maxHeight: .infinity)
                    .background(Color.red)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(LocalizedStringKey(actionLabel))
            .opacity(dragState.offset < -1 ? 1 : 0)
            .allowsHitTesting(dragState.offset < -1)
            .accessibilityHidden(dragState.offset >= -1)

            foregroundContent
        }
        .clipped()
        .accessibilityAction(named: Text(LocalizedStringKey(actionLabel))) {
            performDelete()
        }
        .onChange(of: gestureActive) { _, active in
            if !active && dragState.axis != nil { close() }
        }
        .onDisappear { endHorizontalSwipeIfNeeded() }
        .onChange(of: isEnabled) { _, enabled in
            guard !enabled else { return }
            close()
        }
        .onChange(of: openRowID) { _, openID in
            guard openID != id else { return }
            close(clearSharedState: false)
        }
    }

    @ViewBuilder
    private var foregroundContent: some View {
        if isEnabled {
            content()
                .offset(x: dragState.offset)
                .simultaneousGesture(swipeGesture)
        } else {
            content()
                .offset(x: dragState.offset)
        }
    }

    private var swipeGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .updating($gestureActive) { _, active, _ in active = true }
            .onChanged { value in
                guard isEnabled else { return }
                let wasTracking = dragState.isTrackingHorizontally
                guard dragState.update(translation: value.translation, actionWidth: actionWidth) else { return }
                if !wasTracking {
                    openRowID = id
                    beginHorizontalSwipeIfNeeded()
                }
            }
            .onEnded { value in
                guard isEnabled else { return }
                defer { endHorizontalSwipeIfNeeded() }
                let opensAction = dragState.finish(
                    predictedTranslation: value.predictedEndTranslation,
                    actionWidth: actionWidth
                )
                withAnimation(.snappy(duration: 0.22)) {
                    openRowID = opensAction ? id : nil
                }
            }
    }

    private func performDelete() {
        guard isEnabled else { return }
        close()
        delete()
    }

    private func close(clearSharedState: Bool = true) {
        withAnimation(.snappy(duration: 0.2)) {
            dragState.close()
            if clearSharedState, openRowID == id {
                openRowID = nil
            }
        }
        endHorizontalSwipeIfNeeded()
    }

    private func beginHorizontalSwipeIfNeeded() {
        guard !isTrackingHorizontalSwipe else { return }
        isTrackingHorizontalSwipe = true
        onInteractionChanged(true)
    }

    private func endHorizontalSwipeIfNeeded() {
        guard isTrackingHorizontalSwipe else { return }
        isTrackingHorizontalSwipe = false
        onInteractionChanged(false)
    }
}
