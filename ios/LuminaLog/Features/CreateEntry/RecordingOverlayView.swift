import SwiftUI

struct RecordingOverlayView: View {
    @ObservedObject var recorder: RecordingSession
    let onStop: () -> Void

    var body: some View {
        ZStack(alignment: .bottom) {
            SignalScope(levels: recorder.levels)
                .ignoresSafeArea()
                .accessibilityHidden(true)

            if case .paused = recorder.state {
                Text("Recording paused. Tap Stop to finish saving.")
                    .foregroundStyle(.white)
                    .padding()
                    .frame(maxHeight: .infinity, alignment: .top)
            }

            Button(action: onStop) {
                Label("Stop", systemImage: "stop.fill")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 34)
                    .frame(minHeight: 56)
                    .background(Color(red: 0.76, green: 0.10, blue: 0.16), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityValue(recorder.elapsedLabel)
            .padding(.bottom, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.018, green: 0.052, blue: 0.078).ignoresSafeArea())
    }
}

struct SignalScope: View {
    let levels: [CGFloat]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Canvas { context, size in
            let mid = size.height / 2
            let step = max(8, size.width / 40)
            var grid = Path()
            var major = Path()
            for i in 0...Int(size.width / step) {
                let x = CGFloat(i) * step
                grid.move(to: CGPoint(x: x, y: 0))
                grid.addLine(to: CGPoint(x: x, y: size.height))
                if i.isMultiple(of: 5) {
                    major.move(to: CGPoint(x: x, y: 0))
                    major.addLine(to: CGPoint(x: x, y: size.height))
                }
            }
            let rows = Int(mid / step)
            for i in -rows...rows {
                let y = mid + CGFloat(i) * step
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: size.width, y: y))
                if i.isMultiple(of: 5) {
                    major.move(to: CGPoint(x: 0, y: y))
                    major.addLine(to: CGPoint(x: size.width, y: y))
                }
            }
            context.stroke(grid, with: .color(.cyan.opacity(0.09)), lineWidth: 0.5)
            context.stroke(major, with: .color(.cyan.opacity(0.18)), lineWidth: 0.8)

            var trace = Path()
            trace.move(to: CGPoint(x: 0, y: mid))
            let count = levels.count / 2
            let stepX = size.width / CGFloat(reduceMotion ? max(count, 1) : 512)
            for i in 0..<count {
                let x = size.width - CGFloat(count - i) * stepX
                for sample in levels[(2 * i)...(2 * i + 1)] {
                    let scale = log1p(80 * min(1, abs(sample))) / log1p(CGFloat(80))
                    let y = mid - (sample < 0 ? -1 : 1) * scale * mid * 0.85
                    trace.addLine(to: CGPoint(x: x, y: y))
                }
            }
            trace.addLine(to: CGPoint(x: size.width, y: mid))
            let ink = Color(red: 0.31, green: 0.98, blue: 0.81)
            context.stroke(trace, with: .color(ink.opacity(0.12)), lineWidth: 4)
            context.stroke(trace, with: .color(ink), lineWidth: 1)
        }
    }
}
