//
//  SplashView.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Stage 2: 1.5s "Saarathi" Opening Animation (emblem + wordmark only, no tagline).
//  Transitions seamlessly into HomeView without blocking background initialization.
//

import SwiftUI

public struct SplashView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var scale: CGFloat = 0.86
    @State private var opacity: Double = 0.0

    public let onFinished: () -> Void

    public init(onFinished: @escaping () -> Void) {
        self.onFinished = onFinished
    }

    public var body: some View {
        ZStack {
            (colorScheme == .light ? MargPalette.lightCanvas : MargPalette.darkCanvas)
                .ignoresSafeArea()

            VStack(spacing: 18) {
                ZStack {
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [MargPalette.streamingGreen, Color(red: 0.055, green: 0.647, blue: 0.914)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 84, height: 84)
                        .shadow(color: MargPalette.streamingGreen.opacity(0.28), radius: 20, y: 8)

                    Image(systemName: "location.north.fill")
                        .font(.system(size: 38, weight: .bold))
                        .foregroundStyle(.black)
                }

                Text("Saarathi")
                    .font(MargTypography.poppins(36, weight: .extrabold))
                    .tracking(-0.5)
                    .foregroundStyle(colorScheme == .light ? Color(red: 0.059, green: 0.090, blue: 0.165) : .white)
            }
            .scaleEffect(scale)
            .opacity(opacity)
        }
        .task {
            if reduceMotion {
                scale = 1.0
                opacity = 1.0
            } else {
                withAnimation(.spring(response: 0.85, dampingFraction: 0.82)) {
                    scale = 1.0
                    opacity = 1.0
                }
            }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            onFinished()
        }
    }
}
