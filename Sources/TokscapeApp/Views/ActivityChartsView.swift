import SwiftUI
import TokscapeCore

// MARK: - Animatable Fixed-Length Series for Smooth Non-Overshooting Curve Morphing

private struct AnimatableCurveSeries: VectorArithmetic, Equatable {
    static let sampleCount = 160

    var values: [Double]

    init(values: [Double]) {
        if values.count == Self.sampleCount {
            self.values = values
        } else if values.isEmpty {
            self.values = Array(repeating: 0.0, count: Self.sampleCount)
        } else if values.count > Self.sampleCount {
            self.values = Array(values.prefix(Self.sampleCount))
        } else {
            let pad = values.last ?? 0.0
            self.values = values + Array(repeating: pad, count: Self.sampleCount - values.count)
        }
    }

    static let zero = AnimatableCurveSeries(values: Array(repeating: 0.0, count: sampleCount))

    static func + (lhs: AnimatableCurveSeries, rhs: AnimatableCurveSeries) -> AnimatableCurveSeries {
        var out = [Double](repeating: 0.0, count: sampleCount)
        for i in 0..<sampleCount {
            out[i] = lhs.values[i] + rhs.values[i]
        }
        return AnimatableCurveSeries(values: out)
    }

    static func - (lhs: AnimatableCurveSeries, rhs: AnimatableCurveSeries) -> AnimatableCurveSeries {
        var out = [Double](repeating: 0.0, count: sampleCount)
        for i in 0..<sampleCount {
            out[i] = lhs.values[i] - rhs.values[i]
        }
        return AnimatableCurveSeries(values: out)
    }

    mutating func scale(by rhs: Double) {
        for i in 0..<Self.sampleCount {
            values[i] *= rhs
        }
    }

    var magnitudeSquared: Double {
        var sum = 0.0
        for v in values {
            sum += v * v
        }
        return sum
    }
}

// MARK: - Fritsch-Carlson Monotone Cubic Hermite Spline

private enum MonotoneSplineBuilder {
    /// Builds a smooth curve path that strictly preserves monotonicity (zero overshoot / undershoot).
    static func linePath(points: [CGPoint]) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)
        let n = points.count
        guard n > 1 else { return path }
        if n == 2 {
            path.addLine(to: points[1])
            return path
        }

        // Secant slopes between consecutive points
        var dx = [CGFloat](repeating: 0, count: n - 1)
        var m = [CGFloat](repeating: 0, count: n - 1)
        for i in 0..<(n - 1) {
            let h = points[i + 1].x - points[i].x
            dx[i] = h
            m[i] = h > 0 ? (points[i + 1].y - points[i].y) / h : 0
        }

        // Initial tangents
        var t = [CGFloat](repeating: 0, count: n)
        t[0] = m[0]
        t[n - 1] = m[n - 2]
        for i in 1..<(n - 1) {
            if m[i - 1] == 0 || m[i] == 0 || (m[i - 1] > 0) != (m[i] > 0) {
                t[i] = 0
            } else {
                t[i] = (m[i - 1] + m[i]) * 0.5
            }
        }

        // Fritsch-Carlson clamping to ensure monotonicity inside every segment
        for i in 0..<(n - 1) {
            if m[i] == 0 {
                t[i] = 0
                t[i + 1] = 0
            } else {
                let a = t[i] / m[i]
                let b = t[i + 1] / m[i]
                let magSq = a * a + b * b
                if magSq > 9.0 {
                    let tau = 3.0 / sqrt(magSq)
                    t[i] = tau * a * m[i]
                    t[i + 1] = tau * b * m[i]
                }
            }
        }

        for i in 0..<(n - 1) {
            let p0 = points[i]
            let p1 = points[i + 1]
            let h = dx[i] / 3.0
            let c1 = CGPoint(x: p0.x + h, y: p0.y + t[i] * h)
            let c2 = CGPoint(x: p1.x - h, y: p1.y - t[i + 1] * h)
            path.addCurve(to: p1, control1: c1, control2: c2)
        }
        return path
    }
}

// MARK: - Weekly Bar Chart (Single GPU Canvas)

struct WeeklyBarChartView: View {
    let weeklyBuckets: [WeeklyBucket]
    let source: UsageSource
    let palette: ThemePalette

    @State private var hoveredIndex: Int?
    @State private var yScale = ChartSeriesHelper.niceYAxis(maxValue: 0)

    private let leftAxisWidth: CGFloat = 54
    private let bottomAxisHeight: CGFloat = 24
    private let topPadding: CGFloat = 8
    private let rightPadding: CGFloat = 10

    private var activeBucket: WeeklyBucket? {
        if let hoveredIndex, hoveredIndex >= 0, hoveredIndex < weeklyBuckets.count {
            return weeklyBuckets[hoveredIndex]
        }
        return weeklyBuckets.last
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let bucket = activeBucket {
                HStack(spacing: 12) {
                    Text(DateKeyHelper.formatWeekRange(startDate: bucket.startDate))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)

                    Text(UsageFormatters.formatCompactTokens(bucket.tokens))
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(palette.accent)
                        .contentTransition(.numericText())

                    if source == .all {
                        Text("ChatGPT \(UsageFormatters.formatCompactTokens(bucket.chatgptTokens))  ·  Antigravity \(UsageFormatters.formatCompactTokens(bucket.agyTokens))")
                            .font(.system(size: 11.5))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .glassEffect(.regular, in: .capsule)
            }

            if weeklyBuckets.isEmpty {
                Text("暂无每周活动数据")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { geo in
                    let plot = plotRect(for: geo.size)
                    let count = weeklyBuckets.count
                    let slotWidth = plot.width / CGFloat(max(1, count))
                    let barWidth = max(3, min(32, slotWidth * 0.68))

                    Canvas { context, _ in
                        // Y-axis grid lines & labels
                        for tick in yScale.ticks {
                            let ratio = yScale.maxValue > 0 ? CGFloat(Double(tick) / yScale.maxValue) : 0
                            let y = plot.maxY - ratio * plot.height

                            var gridPath = Path()
                            gridPath.move(to: CGPoint(x: plot.minX, y: y))
                            gridPath.addLine(to: CGPoint(x: plot.maxX, y: y))
                            context.stroke(
                                gridPath,
                                with: .color(Color.primary.opacity(0.08)),
                                style: StrokeStyle(lineWidth: 0.6, dash: [3, 3])
                            )

                            let label = context.resolve(
                                Text(UsageFormatters.formatCompactTokens(tick))
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                            )
                            context.draw(label, at: CGPoint(x: plot.minX - 8, y: y), anchor: .trailing)
                        }

                        // Gradient rounded bars
                        let barGradient = Gradient(colors: [palette.accent, palette.accent.opacity(0.60)])
                        let maxVal = yScale.maxValue

                        for i in 0..<count {
                            let bucket = weeklyBuckets[i]
                            let norm = maxVal > 0 ? min(1.0, max(0.0, Double(bucket.tokens) / maxVal)) : 0
                            let barH = max(bucket.tokens > 0 ? 2 : 0, CGFloat(norm) * plot.height)
                            let centerX = plot.minX + (CGFloat(i) + 0.5) * slotWidth
                            let rect = CGRect(
                                x: centerX - barWidth * 0.5,
                                y: plot.maxY - barH,
                                width: barWidth,
                                height: barH
                            )
                            let radius = min(5, barWidth * 0.35, barH * 0.5)
                            let path = Path(roundedRect: rect, cornerRadius: radius, style: .continuous)

                            let isHighlighted = hoveredIndex == nil || hoveredIndex == i
                            context.opacity = isHighlighted ? 1.0 : 0.32
                            context.fill(
                                path,
                                with: .linearGradient(
                                    barGradient,
                                    startPoint: CGPoint(x: centerX, y: rect.minY),
                                    endPoint: CGPoint(x: centerX, y: rect.maxY)
                                )
                            )
                        }
                        context.opacity = 1.0

                        // X-axis tick labels (up to 6 evenly spaced)
                        let ticks = evenlySpacedIndices(count: count, maxTicks: 6)
                        for idx in ticks {
                            let centerX = plot.minX + (CGFloat(idx) + 0.5) * slotWidth
                            let label = context.resolve(
                                Text(DateKeyHelper.formatShortDate(weeklyBuckets[idx].startDate))
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                            )
                            let anchor: UnitPoint = idx == 0 ? .leading : (idx == count - 1 ? .trailing : .center)
                            context.draw(label, at: CGPoint(x: centerX, y: plot.maxY + 13), anchor: anchor)
                        }
                    }
                    .animation(.easeOut(duration: 0.2), value: source)
                    .contentShape(.rect)
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            let next = hitTestBar(at: location, plot: plot, count: count)
                            if next != hoveredIndex {
                                hoveredIndex = next
                            }
                        case .ended:
                            if hoveredIndex != nil {
                                hoveredIndex = nil
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            recomputeScale()
        }
        .onChange(of: weeklyBuckets) { _, _ in
            recomputeScale()
            if let hoveredIndex, hoveredIndex >= weeklyBuckets.count {
                self.hoveredIndex = nil
            }
        }
        .onChange(of: source) { _, _ in
            hoveredIndex = nil
        }
    }

    private func recomputeScale() {
        let maxVal = weeklyBuckets.map(\.tokens).max() ?? 0
        yScale = ChartSeriesHelper.niceYAxis(maxValue: maxVal)
    }

    private func plotRect(for size: CGSize) -> CGRect {
        let w = max(40, size.width - leftAxisWidth - rightPadding)
        let h = max(40, size.height - topPadding - bottomAxisHeight)
        return CGRect(x: leftAxisWidth, y: topPadding, width: w, height: h)
    }

    private func hitTestBar(at point: CGPoint, plot: CGRect, count: Int) -> Int? {
        guard count > 0, point.x >= plot.minX, point.x <= plot.maxX, point.y >= plot.minY, point.y <= plot.maxY else {
            return nil
        }
        let slot = plot.width / CGFloat(count)
        let idx = Int((point.x - plot.minX) / slot)
        return max(0, min(count - 1, idx))
    }
}

// MARK: - Cumulative Area Chart (Single GPU Canvas + Monotone Cubic Spline)

struct CumulativeAreaChartView: View {
    let cumulativeBuckets: [DailyBucket]
    let source: UsageSource
    let palette: ThemePalette

    @State private var denseDays: [DailyBucket] = []
    @State private var yScale = ChartSeriesHelper.niceYAxis(maxValue: 0)
    @State private var targetSamples = AnimatableCurveSeries.zero
    @State private var hoveredIndex: Int?

    private let leftAxisWidth: CGFloat = 54
    private let bottomAxisHeight: CGFloat = 24
    private let topPadding: CGFloat = 8
    private let rightPadding: CGFloat = 10

    private var activeBucket: DailyBucket? {
        if let hoveredIndex, hoveredIndex >= 0, hoveredIndex < denseDays.count {
            return denseDays[hoveredIndex]
        }
        return denseDays.last
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let bucket = activeBucket {
                HStack(spacing: 12) {
                    Text(DateKeyHelper.formatDisplayDate(bucket.date))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)

                    Text("累计 \(UsageFormatters.formatCompactTokens(bucket.tokens))")
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(palette.accent)
                        .contentTransition(.numericText())

                    if source == .all {
                        Text("ChatGPT \(UsageFormatters.formatCompactTokens(bucket.chatgptTokens))  ·  Antigravity \(UsageFormatters.formatCompactTokens(bucket.agyTokens))")
                            .font(.system(size: 11.5))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .glassEffect(.regular, in: .capsule)
            }

            if denseDays.isEmpty {
                Text("暂无累计数据")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { geo in
                    let plot = plotRect(for: geo.size)
                    let xTicks = evenlySpacedIndices(count: denseDays.count, maxTicks: 6)
                        .map { idx in
                            let ratio = denseDays.count > 1 ? CGFloat(idx) / CGFloat(denseDays.count - 1) : 0
                            return (ratio: ratio, label: DateKeyHelper.formatShortDate(denseDays[idx].date), index: idx)
                        }
                    let hoverInfo = currentHoverPoint(plot: plot)

                    CumulativeCanvasSurface(
                        series: targetSamples,
                        yTicks: yScale.ticks,
                        yMaxValue: yScale.maxValue,
                        xTicks: xTicks,
                        hoverInfo: hoverInfo,
                        palette: palette,
                        leftAxisWidth: leftAxisWidth,
                        bottomAxisHeight: bottomAxisHeight,
                        topPadding: topPadding,
                        rightPadding: rightPadding
                    )
                    // Explicitly use easeOut (never underdamped spring) so interpolation t stays in [0, 1]
                    // and any blend of two monotone curves remains strictly monotone.
                    .animation(.easeOut(duration: 0.26), value: targetSamples)
                    .animation(.easeOut(duration: 0.24), value: source)
                    .contentShape(.rect)
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            let next = hitTestDay(at: location, plot: plot, count: denseDays.count)
                            if next != hoveredIndex {
                                hoveredIndex = next
                            }
                        case .ended:
                            if hoveredIndex != nil {
                                hoveredIndex = nil
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            rebuildSeries(from: cumulativeBuckets)
        }
        .onChange(of: cumulativeBuckets) { _, newValue in
            rebuildSeries(from: newValue)
        }
        .onChange(of: source) { _, _ in
            hoveredIndex = nil
        }
    }

    private func rebuildSeries(from buckets: [DailyBucket]) {
        let dense = ChartSeriesHelper.densifyCumulative(buckets)
        let maxVal = dense.last?.tokens ?? 0
        let scale = ChartSeriesHelper.niceYAxis(maxValue: maxVal)
        let samples = ChartSeriesHelper.sampleNormalized(
            dense,
            maxValue: scale.maxValue,
            count: AnimatableCurveSeries.sampleCount
        )

        denseDays = dense
        yScale = scale
        targetSamples = AnimatableCurveSeries(values: samples)
        if let hoveredIndex, hoveredIndex >= dense.count {
            self.hoveredIndex = nil
        }
    }

    private func plotRect(for size: CGSize) -> CGRect {
        let w = max(40, size.width - leftAxisWidth - rightPadding)
        let h = max(40, size.height - topPadding - bottomAxisHeight)
        return CGRect(x: leftAxisWidth, y: topPadding, width: w, height: h)
    }

    private func hitTestDay(at point: CGPoint, plot: CGRect, count: Int) -> Int? {
        guard count > 0, point.x >= plot.minX, point.x <= plot.maxX, point.y >= plot.minY, point.y <= plot.maxY else {
            return nil
        }
        if count == 1 { return 0 }
        let ratio = (point.x - plot.minX) / plot.width
        let idx = Int((ratio * CGFloat(count - 1)).rounded())
        return max(0, min(count - 1, idx))
    }

    private func currentHoverPoint(plot: CGRect) -> CGPoint? {
        guard let hoveredIndex, hoveredIndex >= 0, hoveredIndex < denseDays.count, yScale.maxValue > 0 else {
            return nil
        }
        let ratioX = denseDays.count > 1 ? CGFloat(hoveredIndex) / CGFloat(denseDays.count - 1) : 0.5
        let ratioY = min(1.0, max(0.0, CGFloat(Double(denseDays[hoveredIndex].tokens) / yScale.maxValue)))
        return CGPoint(
            x: plot.minX + ratioX * plot.width,
            y: plot.maxY - ratioY * plot.height
        )
    }
}

private struct CumulativeCanvasSurface: View, Animatable {
    var series: AnimatableCurveSeries
    let yTicks: [Int64]
    let yMaxValue: Double
    let xTicks: [(ratio: CGFloat, label: String, index: Int)]
    let hoverInfo: CGPoint?
    let palette: ThemePalette
    let leftAxisWidth: CGFloat
    let bottomAxisHeight: CGFloat
    let topPadding: CGFloat
    let rightPadding: CGFloat

    nonisolated var animatableData: AnimatableCurveSeries {
        get { series }
        set { series = newValue }
    }

    var body: some View {
        Canvas { context, size in
            let plot = CGRect(
                x: leftAxisWidth,
                y: topPadding,
                width: max(40, size.width - leftAxisWidth - rightPadding),
                height: max(40, size.height - topPadding - bottomAxisHeight)
            )

            // Y-axis grid lines & labels
            for tick in yTicks {
                let ratio = yMaxValue > 0 ? CGFloat(Double(tick) / yMaxValue) : 0
                let y = plot.maxY - ratio * plot.height

                var gridPath = Path()
                gridPath.move(to: CGPoint(x: plot.minX, y: y))
                gridPath.addLine(to: CGPoint(x: plot.maxX, y: y))
                context.stroke(
                    gridPath,
                    with: .color(Color.primary.opacity(0.08)),
                    style: StrokeStyle(lineWidth: 0.6, dash: [3, 3])
                )

                let label = context.resolve(
                    Text(UsageFormatters.formatCompactTokens(tick))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                )
                context.draw(label, at: CGPoint(x: plot.minX - 8, y: y), anchor: .trailing)
            }

            // Build monotone spline points from fixed-length normalized samples
            let vals = series.values
            let count = vals.count
            let stepX = count > 1 ? plot.width / CGFloat(count - 1) : plot.width
            var points: [CGPoint] = []
            points.reserveCapacity(count)
            for i in 0..<count {
                let clamped = min(1.0, max(0.0, vals[i]))
                let x = plot.minX + CGFloat(i) * stepX
                let y = plot.maxY - CGFloat(clamped) * plot.height
                points.append(CGPoint(x: x, y: y))
            }

            if let first = points.first, let last = points.last {
                let linePath = MonotoneSplineBuilder.linePath(points: points)

                var areaPath = linePath
                areaPath.addLine(to: CGPoint(x: last.x, y: plot.maxY))
                areaPath.addLine(to: CGPoint(x: first.x, y: plot.maxY))
                areaPath.closeSubpath()

                context.fill(
                    areaPath,
                    with: .linearGradient(
                        Gradient(colors: [palette.chartTop, palette.chartBottom]),
                        startPoint: CGPoint(x: plot.midX, y: plot.minY),
                        endPoint: CGPoint(x: plot.midX, y: plot.maxY)
                    )
                )

                context.stroke(
                    linePath,
                    with: .color(palette.accent),
                    style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round)
                )
            }

            // X-axis date ticks
            let totalTicks = xTicks.count
            for (pos, tick) in xTicks.enumerated() {
                let x = plot.minX + tick.ratio * plot.width
                let resolved = context.resolve(
                    Text(tick.label)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                )
                let anchor: UnitPoint = pos == 0 ? .leading : (pos == totalTicks - 1 ? .trailing : .center)
                context.draw(resolved, at: CGPoint(x: x, y: plot.maxY + 13), anchor: anchor)
            }

            // Hover rule line & indicator dot
            if let hover = hoverInfo {
                var rulePath = Path()
                rulePath.move(to: CGPoint(x: hover.x, y: plot.minY))
                rulePath.addLine(to: CGPoint(x: hover.x, y: plot.maxY))
                context.stroke(
                    rulePath,
                    with: .color(palette.accent.opacity(0.45)),
                    style: StrokeStyle(lineWidth: 1, dash: [4, 4])
                )

                let haloRect = CGRect(x: hover.x - 8, y: hover.y - 8, width: 16, height: 16)
                context.fill(Path(ellipseIn: haloRect), with: .color(palette.accent.opacity(0.22)))

                let dotRect = CGRect(x: hover.x - 4.2, y: hover.y - 4.2, width: 8.4, height: 8.4)
                context.fill(Path(ellipseIn: dotRect), with: .color(palette.accent))
                context.stroke(Path(ellipseIn: dotRect), with: .color(.white.opacity(0.9)), lineWidth: 1.5)
            }
        }
    }
}

// MARK: - Shared Axis Tick Helper

private func evenlySpacedIndices(count: Int, maxTicks: Int) -> [Int] {
    guard count > 0 else { return [] }
    guard count > maxTicks, maxTicks >= 2 else {
        return Array(0..<count)
    }
    var indices: [Int] = []
    indices.reserveCapacity(maxTicks)
    for i in 0..<maxTicks {
        let idx = Int((Double(i) / Double(maxTicks - 1) * Double(count - 1)).rounded())
        if indices.last != idx {
            indices.append(idx)
        }
    }
    return indices
}
