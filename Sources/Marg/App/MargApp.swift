//
//  MargApp.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Stage 2: @main SwiftUI Entry Point
//  - Plain `let container` (zero high-frequency root App.body re-renders)
//  - 1.5s "Saarathi" SplashView -> HomeView (strictly zero TFT preview on phone)
//  - Handles incoming shared map / marg:// / saarathi:// destination URLs
//

import SwiftUI

@main
public struct MargApp: App {
    private let container = AppContainer.shared

    public init() {}

    public var body: some Scene {
        WindowGroup {
            MargRootFlowView(
                container: container,
                appearance: container.appearance
            )
        }
    }
}

private struct MargRootFlowView: View {
    let container: AppContainer
    @ObservedObject var appearance: MargAppearanceSettings
    @AppStorage("saarathi_hasSeenControlsTour_v1") private var hasSeenControlsTour = false
    @State private var showSplash: Bool = true
    @State private var isControlsTourPresented: Bool = false

    var body: some View {
        ZStack {
            HomeView(container: container)
                .opacity(showSplash ? 0 : 1)

            if showSplash {
                SplashView {
                    withAnimation(.easeOut(duration: 0.35)) {
                        showSplash = false
                    }
                    container.startPostLaunchServices()
                    if !hasSeenControlsTour {
                        isControlsTourPresented = true
                    }
                }
                .transition(.opacity)
                .zIndex(10)
            }
        }
        .preferredColorScheme(appearance.mode.preferredColorScheme)
        .sheet(isPresented: $isControlsTourPresented, onDismiss: {
            hasSeenControlsTour = true
        }) {
            ControlsGuideView(mode: .tour) {
                hasSeenControlsTour = true
            }
        }
        .onOpenURL { url in
            if let imported = container.destinationStore.importFromSharedURL(url.absoluteString) {
                container.dashboard.activeDestinationName = imported.name
                container.diagnosticsLog.record(category: "Share", message: "Received shared destination '\(imported.name)'.")
            }
        }
    }
}
