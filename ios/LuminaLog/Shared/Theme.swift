import SwiftUI
import UIKit

// MARK: - Colors
//
// Every colour reads the active theme from `AppearanceStore.shared`. Because the
// store is `@Observable`, a view body that reads any of these re-evaluates when the
// theme changes. Values live in `Resources/Themes/*.json`, never in Swift.

extension Color {

    private static var tokens: ThemeColors { AppearanceStore.shared.activeTheme.colors }

    /// The single accent: buttons, selection fills.
    static var accentWarm: Color { tokens.accent.color }

    /// Accent used as text on `appBackground` (meets 4.5:1, unlike `accentWarm` on Paper).
    static var accentText: Color { tokens.accentText.color }

    /// Chips, user message and AI summary tint.
    static var accentTint: Color { tokens.accentTint.color }

    /// Text and icons placed on an `accentWarm` fill.
    static var onAccent: Color { tokens.onAccent.color }

    /// Solid mid-tone gold card surface (Daily Reflections); white text stays legible.
    static var goldSurface: Color { tokens.gold.color }
    /// Text colour on `goldSurface` (at least 4.5:1).
    static var onGold: Color { tokens.onGold.color }

    /// Constellation and hero plates (always near-black).
    static var plate: Color { tokens.plate.color }

    /// Primary screen background.
    static var appBackground: Color { tokens.background.color }

    /// Secondary background for grouped sections and sheets.
    static var secondaryBackground: Color { tokens.backgroundElevated.color }

    /// Card surfaces (entry rows, stat cards, prompt cards, fields).
    static var cardBackground: Color { tokens.card.color }

    /// Card borders and dividers.
    static var line: Color { tokens.line.color }

    /// Primary text.
    static var textPrimary: Color { tokens.textPrimary.color }

    /// Secondary text: captions, timestamps, supporting copy.
    static var textSecondary: Color { tokens.textSecondary.color }

    /// Tertiary text: meta lines and section labels.
    static var textTertiary: Color { tokens.textTertiary.color }

    /// Destructive actions (Delete Account, end call).
    static var danger: Color { tokens.danger.color }

    /// Recording buttons and indicators (record start/stop, live dots, listening mic).
    static var record: Color { tokens.record.color }
    /// Glyph or text on a `record` fill.
    static var onRecord: Color { tokens.onRecord.color }

    static var callControlOutline: Color { tokens.callControlOutline.color }
    static var callActionText: Color { tokens.callActionText.color }
    static var callErrorText: Color { tokens.callErrorText.color }

    // MARK: Journal-type tints
    //
    // Derived from the accent hue unless the theme overrides them.

    /// Text entries: the accent.
    static var tintText: Color { tokens.tintText.color }
    /// Voice entries.
    static var tintVoice: Color { tokens.tintVoice.color }
    /// Video entries.
    static var tintVideo: Color { tokens.tintVideo.color }
    /// Image entries.
    static var tintImage: Color { tokens.tintImage.color }
}

// MARK: - Typography
//
// Journal content and quotes use a serif design for a warm, bookish feel;
// UI chrome stays on the default SF system design.

extension Font {

    /// Large serif title for journal entries and the wordmark.
    static let journalTitle = Font.system(.largeTitle, design: .serif).weight(.semibold)

    /// Compact serif title for the journal detail header (single line).
    static let journalDetailTitle = Font.system(.title2, design: .serif).weight(.semibold)

    /// Serif body for journal text content.
    static let journalBody = Font.system(.body, design: .serif)

    /// Serif italic style for prompts and reflective quotes.
    static let promptQuote = Font.system(.title3, design: .serif).italic()

    /// Compact serif italic for prompt list rows.
    static let promptQuoteCompact = Font.system(.body, design: .serif).italic()

    /// Serif headline for entry titles in lists.
    static let entryTitle = Font.system(.headline, design: .serif).weight(.semibold)

    /// Bold rounded-feel numerals for stats (streaks, word counts).
    static let statValue = Font.system(.title2, design: .default).weight(.bold)

    /// Section headers in UI chrome.
    static let sectionHeader = Font.system(.headline, design: .default)

    /// Standard UI body text (chrome, settings, buttons).
    static let uiBody = Font.system(.body, design: .default)

    /// Small supporting text — timestamps, labels, badges.
    static let captionText = Font.system(.caption, design: .default)
}

// MARK: - Spacing

/// Spacing scale used throughout the app (points). Base values are multiplied by
/// the Density setting and the Text size step's spacing scale, rounded to 0.5 pt.
enum Spacing {
    private static var store: AppearanceStore { .shared }

    private static func scaled(_ base: CGFloat) -> CGFloat {
        (base * store.spacingMultiplier * 2).rounded() / 2
    }

    /// Tight inline gaps (base 4).
    static var xs: CGFloat { scaled(4) }
    /// Small gaps between related elements (base 8).
    static var s: CGFloat { scaled(8) }
    /// Default padding and stack spacing (base 16).
    static var m: CGFloat { scaled(16) }
    /// Section spacing (base 24).
    static var l: CGFloat { scaled(24) }
    /// Large screen-level spacing (base 32).
    static var xl: CGFloat { scaled(32) }

    /// Card vertical padding (Default 10).
    static var cardPaddingV: CGFloat { scaledCard(store.density.cardMetrics.v) }
    /// Card horizontal padding (Default 12).
    static var cardPaddingH: CGFloat { scaledCard(store.density.cardMetrics.h) }
    /// Gap between cards (Default 8).
    static var cardGap: CGFloat { scaledCard(store.density.cardMetrics.gap) }
    /// Horizontal screen margin (Default 12).
    static var screenMargin: CGFloat { scaledCard(store.density.cardMetrics.margin) }

    /// Card metrics already include the density; only the text step scale applies.
    private static func scaledCard(_ value: CGFloat) -> CGFloat {
        (value * store.spacingScale * 2).rounded() / 2
    }
}

// MARK: - Corner Radius

/// Corner radius scale, driven by the Corners setting (Default 6 / 8 / 8 / 12).
enum CornerRadius {
    /// Chips and fields.
    static var small: CGFloat { AppearanceStore.shared.corners.radii.small }
    /// Buttons.
    static var medium: CGFloat { AppearanceStore.shared.corners.radii.medium }
    /// Cards.
    static var large: CGFloat { AppearanceStore.shared.corners.radii.large }
    /// Sheets and hero surfaces.
    static var xLarge: CGFloat { AppearanceStore.shared.corners.radii.xLarge }
}
