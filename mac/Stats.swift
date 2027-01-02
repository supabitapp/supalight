import Charts
import SwiftUI

struct Stats: View {
    let container: Container
    let panel: StatsPanel

    var body: some View {
        if !container.running {
            Stopped(container: container, reason: "Start it to see CPU, memory, network and disk activity.")
        } else if panel.graphs.isEmpty {
            if panel.problem.isEmpty { Loading(title: "Measuring…") } else { Empty(title: "Stats are not available", note: panel.problem) }
        } else {
            VStack(spacing: 0) {
                if !panel.problem.isEmpty { Strip(text: "Not updating: \(panel.problem)", symbol: "exclamationmark.triangle.fill", bad: true) {} }
                ScrollView {
                    VStack(spacing: 20) {
                        ForEach(panel.graphs) { GraphRow(graph: $0) }
                        HStack {
                            Text("1 minute ago")
                            Spacer()
                            Text("Latest")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, GraphRow.labels + 16)
                        .padding(.trailing, GraphRow.scale + 8)
                    }
                    .padding(20)
                }
            }
        }
    }
}

struct GraphRow: View {
    static let labels: CGFloat = 150
    static let scale: CGFloat = 62
    let graph: Graph

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(graph.title).font(.headline)
                if graph.series.count == 1 {
                    Text(graph.series[0].value)
                        .font(graph.series[0].measured ? .title2.weight(.semibold) : .body)
                        .foregroundStyle(graph.series[0].measured ? .primary : .secondary)
                    if !graph.note.isEmpty { Text(graph.note).font(.callout).foregroundStyle(.secondary) }
                } else {
                    ForEach(graph.series) { series in
                        HStack(spacing: 6) {
                            Capsule().fill(color(series)).frame(width: 10, height: 3)
                            Text(series.label).foregroundStyle(.secondary)
                            Spacer(minLength: 4)
                            Text(series.value).foregroundStyle(series.measured ? .primary : .secondary)
                        }
                        .font(.callout)
                    }
                }
            }
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(width: Self.labels, alignment: .leading)
            HStack(alignment: .top, spacing: 8) {
                chart
                VStack(alignment: .leading) {
                    Text(graph.scale)
                    Spacer()
                    if !graph.scale.isEmpty { Text("0") }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: Self.scale, alignment: .leading)
            }
        }
        .frame(height: 96)
    }

    private var chart: some View {
        Chart {
            ForEach(graph.series) { series in
                ForEach(series.points, id: \.at) { point in
                    if graph.series.count == 1 {
                        AreaMark(x: .value("Time", point.at), y: .value(series.label, point.value), series: .value("Run", "\(series.label) \(point.run)"))
                            .foregroundStyle(color(series).opacity(0.14))
                    }
                    LineMark(x: .value("Time", point.at), y: .value(series.label, point.value), series: .value("Run", "\(series.label) \(point.run)"))
                        .foregroundStyle(color(series))
                        .lineStyle(StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))
                }
                if let last = series.points.last, last.at == 0 {
                    PointMark(x: .value("Time", last.at), y: .value(series.label, last.value)).foregroundStyle(color(series)).symbolSize(24)
                }
            }
        }
        .chartXScale(domain: -60...0)
        .chartYScale(domain: 0...graph.top)
        .chartXAxis(.hidden)
        .chartYAxis { AxisMarks(values: [0, graph.top]) { AxisGridLine() } }
        .chartLegend(.hidden)
        .accessibilityElement()
        .accessibilityLabel(graph.summary)
    }

    private func color(_ series: Series) -> Color { series.id == graph.series[0].id ? .blue : .orange }
}
