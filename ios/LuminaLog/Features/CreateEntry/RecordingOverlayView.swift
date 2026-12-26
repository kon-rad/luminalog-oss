import SwiftUI

struct RecordingOverlayView: View {
    @ObservedObject var recorder: RecordingSession
    let onStop: () -> Void

    @State private var resuming = false
    @State private var resumeFailed = false

    var body: some View {
        ZStack {
            SignalScope(levels: recorder.levels)
                .ignoresSafeArea()
                .accessibilityHidden(true)

            VStack(spacing: 12) {
                Text(recorder.isRecording ? "Recording" : "Paused")
                    .font(.headline)
                Text(recorder.preciseElapsedLabel)
                    .font(.system(.largeTitle, design: .rounded).weight(.semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.4)
                    .accessibilityLabel("Elapsed time")
                    .accessibilityValue(recorder.preciseElapsedLabel)
                Spacer(minLength: 8)
                if resumeFailed {
                    Text("Couldn’t resume. Try again or tap Stop to keep the audio.")
                        .font(.callout)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) { controls }.fixedSize(horizontal: true, vertical: false)
                    VStack(spacing: 8) { controls }
                }
                .buttonStyle(.plain)
                .disabled(resuming)
            }
            .foregroundStyle(.white)
            .padding(24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.018, green: 0.052, blue: 0.078).ignoresSafeArea())
    }

    @ViewBuilder
    private var controls: some View {
        Button {
            if recorder.isRecording {
                recorder.pause(reason: .manual)
            } else {
                resuming = true
                resumeFailed = false
                Task {
                    let resumed = await recorder.resume()
                    resumeFailed = !resumed
                    resuming = false
                }
            }
        } label: {
            Label(recorder.isRecording ? "Pause" : "Resume",
                  systemImage: recorder.isRecording ? "pause.fill" : "play.fill")
                .font(.headline)
                .padding(.horizontal, 22)
                .frame(minHeight: 56)
                .background(.white.opacity(0.2), in: Capsule())
        }

        Button(action: onStop) {
            Label("Stop", systemImage: "stop.fill")
                .font(.headline)
                .padding(.horizontal, 34)
                .frame(minHeight: 56)
                .background(Color(red: 0.76, green: 0.10, blue: 0.16), in: Capsule())
        }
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
