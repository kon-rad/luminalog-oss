import SwiftUI

struct RecordingOverlayView: View {
    @ObservedObject var recorder: RecordingSession
    let onStop: () -> Void

    @State private var resuming = false
    @State private var resumeFailed = false

    var body: some View {
        VStack(spacing: Spacing.s) {
            VStack(spacing: Spacing.xs) {
                Text(recorder.isRecording ? "Recording" : "Paused")
                    .font(.uiBody)
                    .foregroundStyle(Color.textSecondary)
                Text(recorder.recordingTime)
                    .font(.largeTitle.weight(.medium))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.4)
                    .accessibilityLabel("Elapsed time")
                    .accessibilityValue(recorder.recordingTime)
            }
            .foregroundStyle(Color.textPrimary)

            SignalScope(levels: recorder.levels)
                .frame(maxHeight: 184)
                .frame(maxHeight: .infinity)
                .accessibilityHidden(true)

            if resumeFailed {
                Text("Couldn’t resume. Try again or tap Stop to keep the audio.")
                    .font(.callout)
                    .foregroundStyle(Color.textPrimary)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spacing.m) { controls }.fixedSize(horizontal: true, vertical: false)
                VStack(spacing: Spacing.s) { controls }
            }
            .buttonStyle(.plain)
            .disabled(resuming)
        }
        .padding(.vertical, Spacing.m)
        .padding(.horizontal, Spacing.m)
        .frame(maxWidth: 640, maxHeight: .infinity)
        .frame(maxWidth: .infinity)
        .background(Color.appBackground.ignoresSafeArea())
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
                .font(.sectionHeader)
                .padding(.horizontal, 22)
                .frame(minHeight: 56)
                .foregroundStyle(Color.accentText)
                .background(Color.accentTint, in: RoundedRectangle(cornerRadius: CornerRadius.medium))
        }

        Button(action: onStop) {
            Label("Stop", systemImage: "stop.fill")
                .font(.sectionHeader)
                .padding(.horizontal, 34)
                .frame(minHeight: 56)
                .foregroundStyle(Color.onAccent)
                .background(Color.accentWarm, in: RoundedRectangle(cornerRadius: CornerRadius.medium))
        }
    }
}

struct SignalScope: View {
    let levels: [CGFloat]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Canvas { context, size in
            let mid = size.height / 2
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
            context.stroke(trace, with: .color(Color.accentText), lineWidth: 1)
        }
    }
}
