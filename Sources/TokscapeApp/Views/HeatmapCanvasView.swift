import SwiftUI
import TokscapeCore

private struct HeatmapCellData: Equatable {
    let col: Int
    let row: Int
    let date: String
    let tokens: Int64
    let agyTokens: Int64
    let chatgptTokens: Int64
    let level: Int // 0 = empty, 1..5 = active ramp
    let isFuture: Bool
}

private struct MonthLabelData: Equatable {
    let col: Int
    let text: String
}

private struct HeatmapGridModel {
    static let columns = 53
    static let rows = 7

    let cells: [HeatmapCellData]
    let monthLabels: [MonthLabelData]

    static func build(from dailyBuckets: [DailyBucket], referenceDate: Date = Date()) -> HeatmapGridModel {
        let tz = TimeZone.current
        let todayKey = DateKeyHelper.dateString(from: referenceDate, timeZone: tz)
        guard let todayDay = DateKeyHelper.dayNumber(fromDateString: todayKey) else {
            return HeatmapGridModel(cells: [], monthLabels: [])
        }

        var bucketMap: [String: DailyBucket] = [:]
        bucketMap.reserveCapacity(dailyBuckets.count)
        var nonZeroValues: [Int64] = []
        nonZeroValues.reserveCapacity(dailyBuckets.count)

        for bucket in dailyBuckets {
            bucketMap[bucket.date] = bucket
            if bucket.tokens > 0 {
                nonZeroValues.append(bucket.tokens)
            }
        }
        nonZeroValues.sort()

        let thresholds = computeThresholds(sortedNonZero: nonZeroValues)

        // Align the last column's end to Saturday of the current week (Sunday=0..Saturday=6)
        let todayWeekday = DateKeyHelper.sundayBasedWeekday(forDayNumber: todayDay)
        let endOfCurrentWeek = todayDay + Int64(6 - todayWeekday)
        let startDay = endOfCurrentWeek - Int64(columns * rows - 1)

        var cells: [HeatmapCellData] = []
        cells.reserveCapacity(columns * rows)

        var monthLabels: [MonthLabelData] = []
        var lastMonthKey: Int = -1

        for col in 0..<columns {
            for row in 0..<rows {
                let dayNumber = startDay + Int64(col * rows + row)
                let dateKey = DateKeyHelper.dateString(fromDayNumber: dayNumber)
                let isFuture = dayNumber > todayDay
                let bucket = bucketMap[dateKey]
                let tokens = isFuture ? 0 : (bucket?.tokens ?? 0)
                let level = isFuture ? 0 : colorLevel(for: tokens, thresholds: thresholds)

                cells.append(
                    HeatmapCellData(
                        col: col,
                        row: row,
                        date: dateKey,
                        tokens: tokens,
                        agyTokens: isFuture ? 0 : (bucket?.agyTokens ?? 0),
                        chatgptTokens: isFuture ? 0 : (bucket?.chatgptTokens ?? 0),
                        level: level,
                        isFuture: isFuture
                    )
                )

                if row == 0, let md = DateKeyHelper.monthAndDay(forDateString: dateKey) {
                    let uniqueMonth = md.year * 12 + md.month
                    if uniqueMonth != lastMonthKey {
                        // Avoid labeling a cramped very-first column if month changes right after
                        if !(col == 0 && md.day > 20) {
                            monthLabels.append(MonthLabelData(col: col, text: "\(md.month)月"))
                        }
                        lastMonthKey = uniqueMonth
                    }
                }
            }
        }

        return HeatmapGridModel(cells: cells, monthLabels: monthLabels)
    }

    private static func computeThresholds(sortedNonZero: [Int64]) -> (Int64, Int64, Int64, Int64) {
        guard !sortedNonZero.isEmpty else {
            return (1, 2, 3, 4)
        }
        func quantile(_ q: Double) -> Int64 {
            let idx = min(sortedNonZero.count - 1, max(0, Int(Double(sortedNonZero.count - 1) * q)))
            return sortedNonZero[idx]
        }
        return (quantile(0.25), quantile(0.50), quantile(0.75), quantile(0.90))
    }

    private static func colorLevel(for tokens: Int64, thresholds: (Int64, Int64, Int64, Int64)) -> Int {
        if tokens <= 0 { return 0 }
        if tokens <= thresholds.0 { return 1 }
        if tokens <= thresholds.1 { return 2 }
        if tokens <= thresholds.2 { return 3 }
        if tokens <= thresholds.3 { return 4 }
        return 5
    }
}

struct HeatmapCanvasView: View {
    let dailyBuckets: [DailyBucket]
    let source: UsageSource
    let palette: ThemePalette

    @State private var hoveredIndex: Int?
    @State private var gridModel = HeatmapGridModel(cells: [], monthLabels: [])

    private var labelHeight: CGFloat { 26 }

    var body: some View {
        let model = gridModel
        VStack(spacing: 14) {
            GeometryReader { geo in
                let metrics = layoutMetrics(for: geo.size)

                ZStack(alignment: .topLeading) {
                    Canvas { context, _ in
                        // Draw all 371 dots in a single GPU-accelerated pass (zero glassEffect on dots)
                        for cell in model.cells {
                            if cell.isFuture { continue }

                            let x = metrics.originX + CGFloat(cell.col) * metrics.step
                            let y = metrics.originY + CGFloat(cell.row) * metrics.step
                            let rect = CGRect(x: x, y: y, width: metrics.cellSize, height: metrics.cellSize)
                            let radius = metrics.cellSize * 0.36
                            let path = Path(roundedRect: rect, cornerRadius: radius, style: .continuous)

                            let fill: Color
                            if cell.level == 0 {
                                fill = palette.emptyCell
                            } else {
                                fill = palette.levelColors[min(cell.level - 1, palette.levelColors.count - 1)]
                            }
                            context.fill(path, with: .color(fill))

                            if let hoveredIndex,
                               hoveredIndex == cell.col * HeatmapGridModel.rows + cell.row {
                                context.stroke(
                                    path,
                                    with: .color(Color.primary.opacity(0.65)),
                                    lineWidth: 1.5
                                )
                            }
                        }

                        // Draw Chinese month labels along the bottom axis
                        for label in model.monthLabels {
                            let x = metrics.originX + CGFloat(label.col) * metrics.step
                            let y = metrics.originY + CGFloat(HeatmapGridModel.rows) * metrics.step + 14
                            let resolved = context.resolve(
                                Text(label.text)
                                    .font(.system(size: 11.5, weight: .regular))
                                    .foregroundStyle(.secondary)
                            )
                            context.draw(resolved, at: CGPoint(x: x, y: y), anchor: .leading)
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .contentShape(.rect)
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            let nextIdx = hitTestIndex(at: location, metrics: metrics)
                            // Only mutate @State when hovered cell actually changes (keeps 120Hz smooth)
                            if nextIdx != hoveredIndex {
                                hoveredIndex = nextIdx
                            }
                        case .ended:
                            if hoveredIndex != nil {
                                hoveredIndex = nil
                            }
                        }
                    }

                    // Liquid Glass floating tooltip for the hovered cell only
                    if let hoveredIndex,
                       hoveredIndex >= 0,
                       hoveredIndex < model.cells.count {
                        let cell = model.cells[hoveredIndex]
                        if !cell.isFuture {
                            let tooltipPoint = tooltipPosition(for: cell, metrics: metrics, bounds: geo.size)
                            HeatmapTooltipView(cell: cell, source: source, palette: palette)
                                .position(tooltipPoint)
                                .allowsHitTesting(false)
                                .transition(.opacity)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Bottom subtle legend
            HStack(spacing: 8) {
                Spacer()
                Text("少")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(palette.emptyCell)
                    .frame(width: 10, height: 10)
                ForEach(0..<palette.levelColors.count, id: \.self) { idx in
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(palette.levelColors[idx])
                        .frame(width: 10, height: 10)
                }
                Text("多")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear {
            gridModel = HeatmapGridModel.build(from: dailyBuckets)
        }
        .onChange(of: dailyBuckets) { _, newBuckets in
            gridModel = HeatmapGridModel.build(from: newBuckets)
            if let hoveredIndex, hoveredIndex >= gridModel.cells.count {
                self.hoveredIndex = nil
            }
        }
        .onChange(of: source) { _, _ in
            hoveredIndex = nil
        }
    }

    private struct GridMetrics {
        let cellSize: CGFloat
        let gap: CGFloat
        let step: CGFloat
        let originX: CGFloat
        let originY: CGFloat
        let gridWidth: CGFloat
        let gridHeight: CGFloat
    }

    private func layoutMetrics(for size: CGSize) -> GridMetrics {
        let cols = CGFloat(HeatmapGridModel.columns)
        let rows = CGFloat(HeatmapGridModel.rows)
        let gapRatio: CGFloat = 0.28

        let availW = max(200, size.width)
        let availH = max(80, size.height - labelHeight)

        let maxCellByW = availW / (cols + (cols - 1) * gapRatio)
        let maxCellByH = availH / (rows + (rows - 1) * gapRatio)
        let cellSize = max(5, min(maxCellByW, maxCellByH, 16.5))
        let gap = cellSize * gapRatio
        let step = cellSize + gap

        let gridWidth = cols * cellSize + (cols - 1) * gap
        let gridHeight = rows * cellSize + (rows - 1) * gap
        let originX = max(0, (size.width - gridWidth) * 0.5)
        let originY = max(0, (size.height - labelHeight - gridHeight) * 0.5)

        return GridMetrics(
            cellSize: cellSize,
            gap: gap,
            step: step,
            originX: originX,
            originY: originY,
            gridWidth: gridWidth,
            gridHeight: gridHeight
        )
    }

    /// O(1) coordinate division hit testing (no per-cell bounds scanning).
    private func hitTestIndex(at point: CGPoint, metrics: GridMetrics) -> Int? {
        let relX = point.x - metrics.originX
        let relY = point.y - metrics.originY
        guard relX >= 0, relY >= 0, relX <= metrics.gridWidth, relY <= metrics.gridHeight else {
            return nil
        }
        let col = Int(relX / metrics.step)
        let row = Int(relY / metrics.step)
        guard col >= 0, col < HeatmapGridModel.columns, row >= 0, row < HeatmapGridModel.rows else {
            return nil
        }
        let inCellX = relX - CGFloat(col) * metrics.step
        let inCellY = relY - CGFloat(row) * metrics.step
        guard inCellX <= metrics.cellSize + metrics.gap * 0.6,
              inCellY <= metrics.cellSize + metrics.gap * 0.6 else {
            return nil
        }
        return col * HeatmapGridModel.rows + row
    }

    private func tooltipPosition(for cell: HeatmapCellData, metrics: GridMetrics, bounds: CGSize) -> CGPoint {
        let cellCenterX = metrics.originX + CGFloat(cell.col) * metrics.step + metrics.cellSize * 0.5
        let cellTopY = metrics.originY + CGFloat(cell.row) * metrics.step

        let estHalfW: CGFloat = source == .all ? 126 : 80
        let estH: CGFloat = source == .all ? 88 : 56

        let clampedX = min(max(cellCenterX, estHalfW + 8), bounds.width - estHalfW - 8)
        let preferAboveY = cellTopY - estH * 0.5 - 12
        let belowY = cellTopY + metrics.cellSize + estH * 0.5 + 12
        let finalY = preferAboveY >= estH * 0.5 + 2 ? preferAboveY : min(belowY, bounds.height - estH * 0.5)

        return CGPoint(x: clampedX, y: finalY)
    }
}

private struct HeatmapTooltipView: View {
    let cell: HeatmapCellData
    let source: UsageSource
    let palette: ThemePalette

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(DateKeyHelper.formatDisplayDate(cell.date))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(DateKeyHelper.chineseWeekdayName(forDateString: cell.date))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }

            if cell.tokens > 0 {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(UsageFormatters.formatCompactTokens(cell.tokens))
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(palette.accent)
                    Text("(\(UsageFormatters.formatExactTokens(cell.tokens)))")
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                if source == .all {
                    HStack(spacing: 10) {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Color(red: 0.90, green: 0.39, blue: 0.12))
                                .frame(width: 6, height: 6)
                            Text("ChatGPT \(UsageFormatters.formatCompactTokens(cell.chatgptTokens))")
                                .font(.system(size: 10.5))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Color(red: 0.09, green: 0.52, blue: 0.86))
                                .frame(width: 6, height: 6)
                            Text("Antigravity \(UsageFormatters.formatCompactTokens(cell.agyTokens))")
                                .font(.system(size: 10.5))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } else {
                Text("无 Token 活动")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .fixedSize()
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(0.08), radius: 12, y: 6)
    }
}
