import SwiftUI
import UIKit

extension View {
    /// Keeps a scrolling page readable on wide windows and within one usable pane when folded.
    /// Apply it outside anything that must stay on the page's side of the fold, like `copiedToast`.
    func paperViewport() -> some View {
        modifier(PaperViewport())
    }

    /// The panes of a Duo folded like a laptop, for a page that fills both, or nil where this view
    /// isn't across such a fold.
    func onFoldPanes(_ action: @escaping (FoldPanes?) -> Void) -> some View {
        background {
            // Xcode 27.1 added the SDK declaration. Keep the iOS 26 test build compiling.
            #if compiler(>=6.4.1)
            if #available(iOS 27.1, *) {
                FoldProbe { action($0.panes) }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            #endif
        }
    }
}

/// A horizontal fold across a view: the height above it, and the fold's own height.
struct FoldPanes: Equatable {
    var top: CGFloat
    var fold: CGFloat
}

extension EnvironmentValues {
    /// The `paperViewport` column's margin on each side, 0 with none. A bar pinned under the page
    /// doesn't scroll, so it pads itself by this.
    @Entry var paperColumnInset: CGFloat = 0
}

private struct PaperViewport: ViewModifier {
    @Environment(\.layoutDirection) private var direction
    /// Compact on an iPhone held sideways, whose layout stays full width: the column is for the Duo's
    /// inner display, which is tall as well as wide.
    @Environment(\.verticalSizeClass) private var height
    /// How far the page is wider than the reading column. Narrow windows never change it.
    @State private var excess: CGFloat = 0
    @State private var foldInsets = UIEdgeInsets.zero

    func body(content: Content) -> some View {
        let columnInset = height == .regular ? max(0, (excess - foldInsets.left - foldInsets.right) / 2) : 0
        content
            // The column insets only what scrolls: a List or ScrollView keeps the whole width, so
            // swiping in the side margins still scrolls it.
            // With no column, nil leaves the usual margins alone.
            .contentMargins(.horizontal, columnInset > 0 ? columnInset : nil, for: .scrollContent)
            .environment(\.paperColumnInset, columnInset)
            // The fold is a hard edge: nothing scrolls across it. `left` and `right` are screen sides.
            .padding(EdgeInsets(top: foldInsets.top,
                                leading: direction == .leftToRight ? foldInsets.left : foldInsets.right,
                                bottom: foldInsets.bottom,
                                trailing: direction == .leftToRight ? foldInsets.right : foldInsets.left))
            .onGeometryChange(for: CGFloat.self, of: { max(0, $0.size.width - 680) }) { excess = $0 }
            .background {
                // Xcode 27.1 added the SDK declaration. Keep the iOS 26 test build compiling.
                #if compiler(>=6.4.1)
                if #available(iOS 27.1, *) {
                    FoldProbe { foldInsets = $0.insets }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                #endif
            }
            .paperBackground(dots: false)
    }
}

#if compiler(>=6.4.1)
@available(iOS 27.1, *)
private struct FoldProbe: UIViewRepresentable {
    struct Fold: Equatable {
        /// What to inset to stay in one pane.
        var insets = UIEdgeInsets.zero
        var panes: FoldPanes?
    }

    var onChange: (Fold) -> Void

    func makeUIView(context: Context) -> ProbeView { ProbeView() }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.onChange = onChange
    }

    final class ProbeView: UIView {
        var onChange: ((Fold) -> Void)?
        private var reported = Fold()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            setNeedsUpdateConstraints()
        }

        override func updateConstraints() {
            // UIKit repeats this pass when a region becomes active without changing the bounds.
            reportInsets()
            super.updateConstraints()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            reportInsets()
        }

        private func reportInsets() {
            let fold = current
            guard reported != fold else { return }
            reported = fold
            // UIKit may be laying out during a SwiftUI update.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.reported == fold else { return }
                self.onChange?(fold)
            }
        }

        private var current: Fold {
            guard let region = reservedRegions(kind: .division).first else { return Fold() }
            let fold = region.frame.intersection(bounds)
            guard !fold.isNull else { return Fold() }
            if region.frame.height > region.frame.width {
                let left = fold.minX - bounds.minX
                let right = bounds.maxX - fold.maxX
                return Fold(insets: left >= right
                    ? UIEdgeInsets(top: 0, left: 0, bottom: 0, right: bounds.maxX - fold.minX)
                    : UIEdgeInsets(top: 0, left: fold.maxX - bounds.minX, bottom: 0, right: 0))
            }
            let top = fold.minY - bounds.minY
            let bottom = bounds.maxY - fold.maxY
            return Fold(insets: top > bottom
                ? UIEdgeInsets(top: 0, left: 0, bottom: bounds.maxY - fold.minY, right: 0)
                : UIEdgeInsets(top: fold.maxY - bounds.minY, left: 0, bottom: 0, right: 0),
                        panes: top > 0 && bottom > 0 ? FoldPanes(top: top, fold: fold.height) : nil)
        }
    }
}
#endif
