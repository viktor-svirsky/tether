import SwiftUI
import UIKit

extension View {
    /// Keeps a scrolling page readable on wide windows and within one usable pane when folded.
    func paperViewport() -> some View {
        modifier(PaperViewport())
    }
}

private struct PaperViewport: ViewModifier {
    @Environment(\.layoutDirection) private var direction
    @State private var width: CGFloat = 0
    @State private var foldInsets = UIEdgeInsets.zero

    func body(content: Content) -> some View {
        let columnInset = max(0, (width - foldInsets.left - foldInsets.right - 680) / 2)
        let left = foldInsets.left + columnInset
        let right = foldInsets.right + columnInset
        content
            .padding(EdgeInsets(top: foldInsets.top,
                                leading: direction == .leftToRight ? left : right,
                                bottom: foldInsets.bottom,
                                trailing: direction == .leftToRight ? right : left))
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width = $0 }
            .background {
                // Xcode 27.1 added the SDK declaration. Keep the iOS 26 test build compiling.
                #if compiler(>=6.4.1)
                if #available(iOS 27.1, *) {
                    FoldProbe { foldInsets = $0 }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                #endif
            }
            .background { Theme.paper.ignoresSafeArea() }
    }
}

#if compiler(>=6.4.1)
@available(iOS 27.1, *)
private struct FoldProbe: UIViewRepresentable {
    var onChange: (UIEdgeInsets) -> Void

    func makeUIView(context: Context) -> ProbeView { ProbeView() }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.onChange = onChange
    }

    final class ProbeView: UIView {
        var onChange: ((UIEdgeInsets) -> Void)?
        private var reported = UIEdgeInsets.zero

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
            let insets = paneInsets
            guard reported != insets else { return }
            reported = insets
            // UIKit may be laying out during a SwiftUI update.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.reported == insets else { return }
                self.onChange?(insets)
            }
        }

        private var paneInsets: UIEdgeInsets {
            guard let region = reservedRegions(kind: .division).first else { return .zero }
            let fold = region.frame.intersection(bounds)
            guard !fold.isNull else { return .zero }
            if region.frame.height > region.frame.width {
                let left = fold.minX - bounds.minX
                let right = bounds.maxX - fold.maxX
                return left >= right
                    ? UIEdgeInsets(top: 0, left: 0, bottom: 0, right: bounds.maxX - fold.minX)
                    : UIEdgeInsets(top: 0, left: fold.maxX - bounds.minX, bottom: 0, right: 0)
            }
            let top = fold.minY - bounds.minY
            let bottom = bounds.maxY - fold.maxY
            return top > bottom
                ? UIEdgeInsets(top: 0, left: 0, bottom: bounds.maxY - fold.minY, right: 0)
                : UIEdgeInsets(top: fold.maxY - bounds.minY, left: 0, bottom: 0, right: 0)
        }
    }
}
#endif
