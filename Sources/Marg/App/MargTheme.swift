//
//  MargTheme.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Stage 1: Poppins Typography, Dark/Light/System Appearance,
//  Liquid Glass Transparency Controller & Thermal Monitor.
//
//  Swift 6 Strict Concurrency | iOS 18.0+ / iOS 26-27 Liquid Glass Ready
//

import Combine
import Foundation
import SwiftUI
import UIKit

// MARK: - 1. Poppins Typography Helper

public enum MargFontWeight: Hashable, Sendable {
    case regular
    case medium
    case semibold
    case bold
    case extrabold

    var postScriptName: String {
        switch self {
        case .regular: return "Poppins-Regular"
        case .medium: return "Poppins-Medium"
        case .semibold: return "Poppins-SemiBold"
        case .bold: return "Poppins-Bold"
        case .extrabold: return "Poppins-ExtraBold"
        }
    }

    var swiftUIWeight: Font.Weight {
        switch self {
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        case .extrabold: return .heavy
        }
    }

    var uiFontWeight: UIFont.Weight {
        switch self {
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        case .extrabold: return .heavy
        }
    }
}

public enum MargTypography {
    private struct FontCacheKey: Hashable {
        let weight: MargFontWeight
        let sizeTenths: Int
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var uiFontCache: [FontCacheKey: UIFont] = [:]
    private static let hasBundledPoppins: Bool = (UIFont(name: MargFontWeight.regular.postScriptName, size: 12) != nil)

    /// Returns the bundled Poppins font when available, falling back seamlessly to SF Pro Rounded.
    public static func poppins(_ size: CGFloat, weight: MargFontWeight = .regular) -> Font {
        if hasBundledPoppins {
            return .custom(weight.postScriptName, size: size)
        }
        return .system(size: size, weight: weight.swiftUIWeight, design: .rounded)
    }

    /// Cached UIFont lookup for the 15 FPS CoreGraphics TFT renderer (avoids repeated font-table scans).
    public static func uiPoppins(_ size: CGFloat, weight: MargFontWeight = .regular) -> UIFont {
        let key = FontCacheKey(weight: weight, sizeTenths: Int((size * 10.0).rounded()))
        cacheLock.lock()
        if let cached = uiFontCache[key] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let resolved: UIFont
        if hasBundledPoppins, let font = UIFont(name: weight.postScriptName, size: size) {
            resolved = font
        } else {
            let base = UIFont.systemFont(ofSize: size, weight: weight.uiFontWeight)
            if let rounded = base.fontDescriptor.withDesign(.rounded) {
                resolved = UIFont(descriptor: rounded, size: size)
            } else {
                resolved = base
            }
        }

        cacheLock.lock()
        uiFontCache[key] = resolved
        cacheLock.unlock()
        return resolved
    }
}

// MARK: - 2. Appearance Mode & Liquid Glass Transparency Settings

public enum MargAppearanceMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case system = "System"
    case dark = "Dark"
    case light = "Light"

    public var id: String { rawValue }

    public var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .dark: return .dark
        case .light: return .light
        }
    }
}

@MainActor
public final class MargThermalMonitor: ObservableObject {
    @Published public private(set) var thermalState: ProcessInfo.ThermalState

    nonisolated(unsafe) private var observer: NSObjectProtocol?

    public var shouldReduceGlassShaders: Bool {
        thermalState == .serious || thermalState == .critical
    }

    public init() {
        self.thermalState = ProcessInfo.processInfo.thermalState
        observer = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.thermalState = ProcessInfo.processInfo.thermalState
            }
        }
    }

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}

public enum MargTFTMapThemeMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case auto = "Auto"
    case dark = "Dark"
    case light = "Light"

    public var id: String { rawValue }

    /// Resolves whether the Tripper Dash TFT & Navigation Map should render in high-contrast Daylight Light mode.
    public func resolvedIsLight(at date: Date = Date(), calendar: Calendar = .current) -> Bool {
        switch self {
        case .dark: return false
        case .light: return true
        case .auto:
            let hour = calendar.component(.hour, from: date)
            return (6..<18).contains(hour)
        }
    }
}

public enum MargNavigationMarkerStyle: String, CaseIterable, Codable, Sendable, Identifiable {
    case himalayan450 = "Himalayan 450"
    case arrow = "Location Arrow"

    public var id: String { rawValue }
}

public enum MargMapProviderOption: String, CaseIterable, Codable, Sendable, Identifiable {
    case osm = "OSM"
    case appleMaps = "Apple"

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .osm: return "OSM"
        case .appleMaps: return "Apple Maps"
        }
    }

    /// Safely decodes a stored `UserDefaults` value; legacy `"Google"` / `"google"` / `"google_maps"` falls back to `.osm`.
    public static func fromStoredRawValue(_ raw: String?) -> MargMapProviderOption {
        guard let raw else { return .osm }
        if let parsed = MargMapProviderOption(rawValue: raw) {
            return parsed
        }
        return .osm
    }
}

@MainActor
public final class MargAppearanceSettings: ObservableObject {
    @Published public var mode: MargAppearanceMode {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: modeKey) }
    }

    @Published public var tftMapTheme: MargTFTMapThemeMode {
        didSet {
            UserDefaults.standard.set(tftMapTheme.rawValue, forKey: tftThemeKey)
            onTFTThemeChanged?(tftMapTheme)
        }
    }

    @Published public var navigationMarker: MargNavigationMarkerStyle {
        didSet {
            UserDefaults.standard.set(navigationMarker.rawValue, forKey: markerKey)
            onNavigationMarkerChanged?(navigationMarker)
        }
    }

    @Published public var mapProvider: MargMapProviderOption {
        didSet {
            UserDefaults.standard.set(mapProvider.rawValue, forKey: mapProviderKey)
            onMapProviderChanged?(mapProvider)
        }
    }

    @Published public var dashBasemap: DashBasemapKind {
        didSet {
            UserDefaults.standard.set(dashBasemap.rawValue, forKey: dashBasemapKey)
            onDashBasemapChanged?(dashBasemap)
        }
    }

    @Published public var showMapKitLegalNotice: Bool {
        didSet {
            UserDefaults.standard.set(showMapKitLegalNotice, forKey: mapKitLegalNoticeKey)
        }
    }

    /// User-configurable Liquid Glass surface opacity (`0.25` ultra-translucent ... `0.95` crisp frost).
    @Published public var glassTransparency: Double {
        didSet {
            let clamped = min(max(glassTransparency, 0.25), 0.95)
            if clamped != glassTransparency {
                glassTransparency = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: transparencyKey)
        }
    }

    public var onTFTThemeChanged: ((MargTFTMapThemeMode) -> Void)?
    public var onNavigationMarkerChanged: ((MargNavigationMarkerStyle) -> Void)?
    public var onMapProviderChanged: ((MargMapProviderOption) -> Void)?
    public var onDashBasemapChanged: ((DashBasemapKind) -> Void)?

    private let modeKey = "com.marg.ui.appearanceMode"
    private let tftThemeKey = "com.marg.tft.mapThemeMode"
    private let markerKey = "com.marg.nav.markerStyle"
    private let mapProviderKey = "com.marg.nav.mapProvider"
    private let dashBasemapKey = "com.marg.tft.dashBasemap"
    private let mapKitLegalNoticeKey = "com.marg.tft.showMapKitLegalNotice"
    private let transparencyKey = "com.marg.ui.glassTransparency"

    public init() {
        if let raw = UserDefaults.standard.string(forKey: "com.marg.ui.appearanceMode"),
           let parsed = MargAppearanceMode(rawValue: raw) {
            self.mode = parsed
        } else {
            self.mode = .dark
        }
        if let rawTFT = UserDefaults.standard.string(forKey: "com.marg.tft.mapThemeMode"),
           let parsedTFT = MargTFTMapThemeMode(rawValue: rawTFT) {
            self.tftMapTheme = parsedTFT
        } else {
            self.tftMapTheme = .dark
        }
        if let rawMarker = UserDefaults.standard.string(forKey: "com.marg.nav.markerStyle"),
           let parsedMarker = MargNavigationMarkerStyle(rawValue: rawMarker) {
            self.navigationMarker = parsedMarker
        } else {
            self.navigationMarker = .himalayan450
        }
        self.mapProvider = MargMapProviderOption.fromStoredRawValue(
            UserDefaults.standard.string(forKey: "com.marg.nav.mapProvider")
        )
        self.dashBasemap = DashBasemapKind.fromStoredRawValue(
            UserDefaults.standard.string(forKey: "com.marg.tft.dashBasemap")
        )
        if UserDefaults.standard.object(forKey: "com.marg.tft.showMapKitLegalNotice") != nil {
            self.showMapKitLegalNotice = UserDefaults.standard.bool(forKey: "com.marg.tft.showMapKitLegalNotice")
        } else {
            self.showMapKitLegalNotice = true
        }
        let savedAlpha = UserDefaults.standard.object(forKey: "com.marg.ui.glassTransparency") as? Double
        self.glassTransparency = min(max(savedAlpha ?? 0.68, 0.25), 0.95)
    }
}

// MARK: - 3. Semantic Palette & iOS 26/27 Liquid Glass Modifier (Dark & Light Calibrated)

public enum MargPalette {
    public static let streamingGreen = Color(red: 0.133, green: 0.773, blue: 0.369)   // #22C55E
    public static let warningOrange = Color(red: 0.976, green: 0.451, blue: 0.086)    // #F97316
    public static let criticalRed = Color(red: 0.937, green: 0.267, blue: 0.267)      // #EF4444
    public static let actionBlue = Color(red: 0.231, green: 0.510, blue: 0.965)       // #3B82F6
    public static let darkCanvas = Color.black                                         // #000000
    public static let lightCanvas = Color(red: 0.933, green: 0.957, blue: 0.984)      // #EEF4FB
}

public struct MargLiquidGlassModifier<S: InsettableShape>: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    private let shape: S
    private let transparency: Double
    private let interactive: Bool
    private let reduceShaders: Bool

    public init(
        shape: S,
        transparency: Double = 0.68,
        interactive: Bool = false,
        reduceShaders: Bool = false
    ) {
        self.shape = shape
        self.transparency = min(max(transparency, 0.25), 0.95)
        self.interactive = interactive
        self.reduceShaders = reduceShaders
    }

    public func body(content: Content) -> some View {
        let isLight = (colorScheme == .light)
        let tintFill: Color = isLight
            ? Color.white.opacity(transparency)
            : Color(red: 0.11, green: 0.11, blue: 0.12).opacity(transparency)
        let rimStroke: Color = isLight
            ? Color.black.opacity(0.09)
            : Color.white.opacity(0.16)

        if reduceShaders {
            content
                .background(tintFill, in: shape)
                .overlay(shape.strokeBorder(rimStroke, lineWidth: 1))
        } else {
            #if compiler(>=6.2)
            if #available(iOS 26.0, *) {
                content
                    .background(tintFill.opacity(0.35), in: shape)
                    .glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
                    .overlay(shape.strokeBorder(rimStroke, lineWidth: 1))
            } else {
                content
                    .background(.ultraThinMaterial, in: shape)
                    .background(tintFill, in: shape)
                    .overlay(shape.strokeBorder(rimStroke, lineWidth: 1))
                    .shadow(color: isLight ? Color.black.opacity(0.06) : Color.black.opacity(0.35), radius: 12, y: 6)
            }
            #else
            content
                .background(.ultraThinMaterial, in: shape)
                .background(tintFill, in: shape)
                .overlay(shape.strokeBorder(rimStroke, lineWidth: 1))
                .shadow(color: isLight ? Color.black.opacity(0.06) : Color.black.opacity(0.35), radius: 12, y: 6)
            #endif
        }
    }
}

public extension View {
    func margLiquidGlass<S: InsettableShape>(
        in shape: S = RoundedRectangle(cornerRadius: 20, style: .continuous),
        transparency: Double = 0.68,
        interactive: Bool = false,
        reduceShaders: Bool = false
    ) -> some View {
        modifier(
            MargLiquidGlassModifier(
                shape: shape,
                transparency: transparency,
                interactive: interactive,
                reduceShaders: reduceShaders
            )
        )
    }
}

public struct MargGlassContainer<Content: View>: View {
    private let spacing: CGFloat
    private let content: () -> Content

    public init(spacing: CGFloat = 12, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    public var body: some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
        #else
        content()
        #endif
    }
}
