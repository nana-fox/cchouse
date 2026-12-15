import AppKit
import SwiftUI

struct OnboardingGuide: View {
    @Binding var selection: OnboardingSpec.Slide
    var surface: OnboardingSpec.Surface

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            CCSegmented(
                selection: $selection,
                options: OnboardingSpec.Slide.allCases.map { .init(value: $0, title: $0.tabTitle) },
                size: .regular30
            )
            .accessibilityLabel("使用说明")

            // Measure all three slides inside one ZStack so switching tabs never changes the card or sheet height.
            ZStack(alignment: .topLeading) {
                ForEach(OnboardingSpec.Slide.allCases) { item in
                    slideContent(for: item)
                        .hidden()
                        .accessibilityHidden(true)
                }
                slideContent(for: selection)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) {
            withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
                selection = selection.stepping(by: -1)
            }
            return .handled
        }
        .onKeyPress(.rightArrow) {
            withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
                selection = selection.stepping(by: 1)
            }
            return .handled
        }
    }

    @ViewBuilder
    private func slideContent(for slide: OnboardingSpec.Slide) -> some View {
        let spec = OnboardingSpec.derive(surface: surface, slide: slide)
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(spec.headline)
                    .font(.cc(.title, weight: .semibold))
                    .tracking(-0.2)
                    .foregroundStyle(Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if !spec.lead.isEmpty {
                    Text(spec.lead)
                        .font(.cc(.footnote))
                        .foregroundStyle(Palette.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if !spec.bullets.isEmpty {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(Array(spec.bullets.enumerated()), id: \.offset) { _, bullet in
                        HStack(alignment: .top, spacing: 10) {
                            ZStack {
                                RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                                    .fill(Palette.accentSoft)
                                Image(systemName: bullet.icon)
                                    .font(.cc(.control, weight: .semibold))
                                    .foregroundStyle(Palette.accent)
                            }
                            .frame(width: 28, height: 28)
                            .accessibilityHidden(true)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(bullet.title)
                                    .font(.cc(.body, weight: .semibold))
                                    .foregroundStyle(Palette.ink)
                                Text(bullet.detail)
                                    .font(.cc(.footnote))
                                    .foregroundStyle(Palette.ink2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }

            if !spec.networkCards.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(spec.networkCards.enumerated()), id: \.offset) { _, card in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(card.title)
                                    .font(.cc(.body, weight: .semibold))
                                    .foregroundStyle(Palette.ink)
                                Text(card.badge)
                                    .font(.cc(.micro, weight: .semibold))
                                    .foregroundStyle(card.recommended ? Palette.accent : Palette.ink2)
                                    .padding(.horizontal, 6.5)
                                    .frame(height: 18)
                                    .background(
                                        Capsule()
                                            .fill(card.recommended ? Palette.accentSoft : Palette.planBadge)
                                    )
                            }
                            Text(card.detail)
                                .font(.cc(.footnote))
                                .foregroundStyle(Palette.ink2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(
                            RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                                .fill(Palette.controlSurface)
                        )
                        .hairlineBorder(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                    }
                    if let footnote = spec.footnote {
                        Text(footnote)
                            .font(.cc(.footnote))
                            .foregroundStyle(Palette.ink3)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 1)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct OnboardingCardContainer<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ViewThatFits(in: .vertical) {
            card
                .padding(.horizontal, 28)
                .padding(.vertical, 18)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            ScrollView(.vertical) {
                card
                    .padding(.horizontal, 28)
                    .padding(.vertical, 18)
                    .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.canvas)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .padding(24)
        .frame(width: OnboardingSpec.pageCardWidth)
        .background(
            RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                .fill(Palette.cardSurface)
        )
        .hairlineBorder(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
    }
}

struct GuideSheet: View {
    @EnvironmentObject var model: AppModel
    @State private var slide: OnboardingSpec.Slide = .isolation

    var body: some View {
        CCSheet(OnboardingSpec.sheetTitle, onClose: { model.sheet = nil }) {
            OnboardingGuide(selection: $slide, surface: .guideSheet)
        } footer: {
            Button {
                NSWorkspace.shared.open(OnboardingSpec.websiteURL)
            } label: {
                HStack(spacing: 3) {
                    Text(OnboardingSpec.fullDocsTitle)
                    Image(systemName: "arrow.up.right")
                        .font(.cc(.inline, weight: .semibold))
                        .accessibilityHidden(true)
                }
            }
            .buttonStyle(.ccLink)
            .padding(.leading, -5)
            .help("在浏览器中打开完整说明")

            Spacer()

            Button(OnboardingSpec.dismissTitle) {
                model.sheet = nil
            }
            .buttonStyle(.ccPrimary)
            .keyboardShortcut(.defaultAction)
        }
    }
}
