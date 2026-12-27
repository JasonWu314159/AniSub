import SwiftUI

/// Renders Japanese text with authentic Ruby Furigana (平假名拼音) aligned directly above each Kanji
/// while keeping every base character locked to the same horizontal baseline and wrapping cleanly across lines.
public struct RubyTextView: View {
    public let segments: [RubySegment]
    public let fontSize: Double
    public let showRuby: Bool
    public let originalColor: Color
    public let furiganaColor: Color
    public let isVolatile: Bool

    public init(
        segments: [RubySegment],
        fontSize: Double,
        showRuby: Bool,
        originalColor: Color,
        furiganaColor: Color,
        isVolatile: Bool = false
    ) {
        self.segments = segments
        self.fontSize = fontSize
        self.showRuby = showRuby
        self.originalColor = originalColor
        self.furiganaColor = furiganaColor
        self.isVolatile = isVolatile
    }

    private var rubyFontSize: Double {
        max(10.0, fontSize * 0.46)
    }

    public var body: some View {
        if !showRuby {
            Text(segments.map(\.surface).joined())
                .font(.system(size: fontSize, weight: .semibold, design: .rounded))
                .foregroundStyle(originalColor.opacity(isVolatile ? 0.94 : 1.0))
                .multilineTextAlignment(.center)
                .shadow(color: .black.opacity(0.95), radius: 1.5, x: 0, y: 1)
                .shadow(color: .black.opacity(0.80), radius: 4.5, x: 0, y: 1)
        } else {
            FuriganaFlowLayout(horizontalSpacing: 1, verticalSpacing: 4) {
                ForEach(segments) { segment in
                    VStack(spacing: 0) {
                        if let hira = segment.hiragana, !hira.isEmpty {
                            Text(hira)
                                .font(.system(size: rubyFontSize, weight: .semibold, design: .rounded))
                                .foregroundStyle(furiganaColor.opacity(isVolatile ? 0.92 : 1.0))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: true)
                                .shadow(color: .black.opacity(0.95), radius: 1.2, x: 0, y: 1)
                                .shadow(color: .black.opacity(0.75), radius: 3.0, x: 0, y: 1)
                        } else {
                            // Keep identical vertical height so every base Kanji/Kana sits on one baseline
                            Text("あ")
                                .font(.system(size: rubyFontSize, weight: .semibold, design: .rounded))
                                .opacity(0)
                                .accessibilityHidden(true)
                        }

                        Text(segment.surface)
                            .font(.system(size: fontSize, weight: .semibold, design: .rounded))
                            .foregroundStyle(originalColor.opacity(isVolatile ? 0.94 : 1.0))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: true)
                            .shadow(color: .black.opacity(0.95), radius: 1.6, x: 0, y: 1)
                            .shadow(color: .black.opacity(0.80), radius: 4.5, x: 0, y: 1)
                    }
                }
            }
        }
    }
}

/// Center-aligned horizontal wrapping SwiftUI Layout specifically tuned for Ruby Furigana tokens.
public struct FuriganaFlowLayout: Layout {
    public var horizontalSpacing: CGFloat
    public var verticalSpacing: CGFloat

    public init(horizontalSpacing: CGFloat = 1, verticalSpacing: CGFloat = 4) {
        self.horizontalSpacing = horizontalSpacing
        self.verticalSpacing = verticalSpacing
    }

    private struct Row {
        var indices: [Int] = []
        var sizes: [CGSize] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    public func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard !subviews.isEmpty else { return .zero }

        // Guard against SwiftUI's .zero minimum-size probe so tokens never stack into a 1000px vertical column
        if let proposedW = proposal.width, proposedW <= 1 {
            let maxTokenH = subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 24
            return CGSize(width: 120, height: maxTokenH)
        }

        let maxWidth: CGFloat
        if let proposedW = proposal.width, proposedW.isFinite {
            maxWidth = max(120, proposedW)
        } else {
            maxWidth = .infinity
        }

        let rows = computeRows(maxWidth: maxWidth, subviews: subviews)
        let totalHeight = rows.enumerated().reduce(CGFloat(0)) { acc, item in
            acc + item.element.height + (item.offset > 0 ? verticalSpacing : 0)
        }
        let maxRowWidth = rows.map(\.width).max() ?? 0
        let finalWidth: CGFloat
        if let proposedW = proposal.width, proposedW.isFinite {
            finalWidth = min(maxRowWidth, proposedW)
        } else {
            finalWidth = maxRowWidth
        }
        return CGSize(width: max(finalWidth, 1), height: max(totalHeight, 1))
    }

    public func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard !subviews.isEmpty else { return }
        let rows = computeRows(maxWidth: max(120, bounds.width), subviews: subviews)
        var currentY = bounds.minY

        for row in rows {
            var currentX = bounds.minX + max(0, (bounds.width - row.width) / 2.0)
            for (idxInRow, subviewIndex) in row.indices.enumerated() {
                let size = row.sizes[idxInRow]
                // Bottom-align items inside the row so base text baselines match cleanly
                let itemY = currentY + (row.height - size.height)
                subviews[subviewIndex].place(
                    at: CGPoint(x: currentX, y: itemY),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: size.width, height: size.height)
                )
                currentX += size.width + horizontalSpacing
            }
            currentY += row.height + verticalSpacing
        }
    }

    private func computeRows(maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()

        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            let neededWidth = current.indices.isEmpty ? size.width : current.width + horizontalSpacing + size.width

            if !current.indices.isEmpty && neededWidth > maxWidth {
                rows.append(current)
                current = Row(indices: [index], sizes: [size], width: size.width, height: size.height)
            } else {
                current.indices.append(index)
                current.sizes.append(size)
                current.width = neededWidth
                current.height = max(current.height, size.height)
            }
        }

        if !current.indices.isEmpty {
            rows.append(current)
        }
        return rows
    }
}
