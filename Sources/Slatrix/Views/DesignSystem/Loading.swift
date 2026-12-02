import SwiftUI

/// The one spinner, for a wait long enough to notice. It draws nothing before then, so callers place it in space
/// that is already reserved or in an overlay.
struct DelayedProgress: View {
    var active = true
    var hasContent = false
    /// Offline, the connection notice speaks for the wait instead.
    var offline = false
    /// Logs the whole wait, shown or not.
    var interval: Performance.Name? = nil
    /// True when the caller already waited out the loading delay before inserting this view.
    var immediate = false
    var body: some View {
        AfterLoadingDelay(
            active: active, hasContent: hasContent, offline: offline, interval: interval, immediate: immediate
        ) {
            ProgressView().controlSize(.small)
        }
    }
}

/// Placeholder rows for a list whose shape is known: an avatar block and two bars. They wait like the spinner.
struct SkeletonRows: View {
    var count = 6
    var interval: Performance.Name? = nil
    @Environment(\.metrics) private var m
    @ThemeColors private var colors
    var body: some View {
        AfterLoadingDelay(active: true, hasContent: false, offline: false, interval: interval) {
            let fill = colors.sunken
            VStack(alignment: .leading, spacing: m.sp20) {
                ForEach(0..<count, id: \.self) { index in
                    HStack(alignment: .top, spacing: m.sp12) {
                        Circle().fill(fill).frame(
                            width: m.avatar, height: m.avatar)
                        // Varied widths read as text rather than as a grid.
                        SkeletonBars(widths: [120, [320, 240, 280][index % 3]])
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(m.sp20)
                .accessibilityHidden(true)
        }
    }
}

/// Bars where a few lines of text will be, such as a quote's while its original loads. They wait like the spinner.
struct SkeletonLines: View {
    var widths: [CGFloat] = [120, 240]
    var body: some View {
        AfterLoadingDelay(active: true, hasContent: false, offline: false, interval: nil) {
            SkeletonBars(widths: widths).accessibilityHidden(true)
        }
    }
}

private struct SkeletonBars: View {
    let widths: [CGFloat]
    @Environment(\.metrics) private var m
    @ThemeColors private var colors
    var body: some View {
        VStack(alignment: .leading, spacing: m.sp8) {
            ForEach(widths.indices, id: \.self) { index in
                RoundedRectangle(cornerRadius: m.radiusSmall).fill(colors.sunken)
                    .frame(minWidth: 0, idealWidth: m(widths[index]), maxWidth: m(widths[index])).frame(height: m.sp12)
            }
        }
    }
}

struct AfterLoadingDelay<Content: View>: View {
    let active: Bool
    let hasContent: Bool
    let offline: Bool
    let interval: Performance.Name?
    let immediate: Bool
    @ViewBuilder let content: Content
    @State private var shown: Bool

    init(
        active: Bool, hasContent: Bool, offline: Bool, interval: Performance.Name?, immediate: Bool = false,
        @ViewBuilder content: () -> Content
    ) {
        self.active = active
        self.hasContent = hasContent
        self.offline = offline
        self.interval = interval
        self.immediate = immediate
        self.content = content()
        _shown = State(initialValue: immediate && active && !hasContent && !offline)
    }

    var body: some View {
        ZStack { if shown { content.transition(.opacity) } }
            .animation(Motion.overlay, value: shown)
            .loadingInterval(interval, while: active && !hasContent)
            .task(id: [active && !hasContent, offline, immediate]) {
                guard active, !hasContent else {
                    shown = false
                    return
                }
                if immediate {
                    shown = !offline
                    return
                }
                shown = false
                let start = ContinuousClock.now
                try? await Task.sleep(for: LoadingPresentation.indicatorDelay)
                guard !Task.isCancelled else { return }
                shown = LoadingPresentation.showsIndicator(
                    waited: .now - start, hasContent: hasContent, offline: offline)
            }
    }
}

/// Live status text (such as typing) with a quiet breathing dot and sweeping highlight overlay; static under Reduce Motion.
struct ShimmerText: View {
    let text: String
    @Environment(\.metrics) private var m
    @Environment(\.accessibilityReduceMotion) private var environmentReduced
    @ThemeColors private var colors
    @State private var sweep: CGFloat = -1
    @State private var pulse = false

    private var reduced: Bool { environmentReduced || Motion.isReduced }

    var body: some View {
        HStack(spacing: m(6)) {
            if !reduced {
                Circle()
                    .fill(colors.accent)
                    .frame(width: m(5), height: m(5))
                    .opacity(pulse ? 0.95 : 0.4)
                    .scaleEffect(pulse ? 1 : 0.85)
            }
            // Base text always renders at full WCAG AA contrast; the shimmer only lifts a soft band over it.
            Text(text)
                .font(m.font(.caption))
                .foregroundStyle(colors.textSecondary)
                .overlay {
                    if !reduced {
                        Text(text)
                            .font(m.font(.caption))
                            .foregroundStyle(colors.textPrimary)
                            .mask {
                                GeometryReader { proxy in
                                    let width = max(proxy.size.width, m(60))
                                    LinearGradient(
                                        stops: [
                                            .init(color: .clear, location: 0),
                                            .init(color: .black.opacity(0.85), location: 0.5),
                                            .init(color: .clear, location: 1),
                                        ],
                                        startPoint: .leading, endPoint: .trailing
                                    )
                                    .frame(width: width * 0.65)
                                    .offset(x: sweep * width)
                                }
                            }
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
        }
        .onAppear { syncAnimation() }
        .onChange(of: reduced) { syncAnimation() }
        .onDisappear { stopAnimation() }
    }

    private func syncAnimation() {
        guard !reduced else { return stopAnimation() }
        sweep = -0.7
        pulse = false
        withAnimation(.linear(duration: 2.1).repeatForever(autoreverses: false)) {
            sweep = 1.1
        }
        withAnimation(.easeInOut(duration: 1.5).repeatForever(autoreverses: true)) {
            pulse = true
        }
    }

    private func stopAnimation() {
        var reset = Transaction()
        reset.disablesAnimations = true
        withTransaction(reset) {
            sweep = -0.7
            pulse = false
        }
    }
}
