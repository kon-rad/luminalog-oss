import SwiftUI
import UIKit

/// Bottom-panel voice recorder. Occupies the lower portion of the screen so the
/// prompt banner (if any) and the journal editor remain visible above it.
/// Both the X (top-right of the panel) and the Stop button finalize the recording
/// via `onStop`. There is no discard path.
struct RecordingOverlayView: View {

    @ObservedObject var recorder: RecordingSession
    let onStop: () -> Void
    let onResume: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // Drag handle
            RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous)
                .fill(Color.textSecondary.opacity(0.3))
                .frame(width: 36, height: 5)
                .padding(.top, Spacing.s)
                .padding(.bottom, Spacing.xs)

            if case .paused = recorder.state {
                Text("Paused, tap the mic to resume")
                    .font(.captionText)
                    .foregroundStyle(Color.textSecondary)
                    .padding(.bottom, Spacing.xs)
            }

            // Waveform + timer row
            HStack(spacing: Spacing.m) {
                WaveformView(levels: recorder.levels, color: Color.record)
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)

                Text(recorder.elapsedLabel)
                    .font(.system(.body, design: .default).weight(.semibold).monospacedDigit())
                    .foregroundStyle(Color.textPrimary)
                    .fixedSize()
                    .accessibilityLabel("Recording, \(recorder.elapsedLabel)")
            }
            .padding(.horizontal, Spacing.m)

            // Controls row: stop button (centered) + X dismiss
            HStack {
                Spacer()

                if case .paused = recorder.state {
                    Button(action: onResume) {
                        ZStack {
                            Circle().fill(Color.record).frame(width: 64, height: 64)
                            Image(systemName: "mic.fill")
                                .font(.system(size: 22)).foregroundStyle(Color.onRecord)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Resume recording")
                } else {
                    Button(action: onStop) {
                        ZStack {
                            Circle().fill(Color.record).frame(width: 64, height: 64)
                            Image(systemName: "stop.fill")
                                .font(.system(size: 22)).foregroundStyle(Color.onRecord)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop recording")
                }

                Spacer()
            }
            .overlay(alignment: .trailing) {
                Button(action: onStop) {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color.textSecondary)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(Color.secondaryBackground))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Stop recording")
                .padding(.trailing, Spacing.m)
            }
            .padding(.vertical, Spacing.m)
        }
        .background(
            Color.appBackground
                .clipShape(RoundedRectangle(cornerRadius: CornerRadius.xLarge, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: CornerRadius.xLarge, style: .continuous)
                        .strokeBorder(Color.line, lineWidth: 1)
                )
                .ignoresSafeArea(edges: .bottom)
        )
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
    }
}
