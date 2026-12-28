//
//  WayFindrStep7DashServices.swift
//  WayFindr (Native iOS Replica)
//
//  Step 7A: Dash Experience Services
//  - 10-language live localization (EN, PT, ES, IT, DE, FR, HI, TH, ID, KO)
//  - Live Info Ring environment & device telemetry (Open-Meteo Weather + AQI, Battery, Signal, GPS)
//  - Music & Calls controller (MediaPlayer systemMusicPlayer + CallKit CXCallObserver)
//  - Handlebar Joystick controller (GameController + HID keyboards) with 3 ready-made profiles
//  - Siri / Gemini voice assistant bridge (Keychain-only Gemini API + app/Shortcuts fallback)
//  - Round-Glass Photo & Dynamic Time/Weather Wallpaper store
//
//  Swift 6 Strict Concurrency | iOS 18.0+ / iOS 26-27 Ready
//

import AVFoundation
import CallKit
import Combine
import CoreLocation
import Foundation
import GameController
import MediaPlayer
import Network
import SwiftUI
import UIKit

// MARK: - 1. 10-Language Live Localization

public enum WayFindrLanguage: String, CaseIterable, Codable, Sendable, Identifiable {
    case english = "en"
    case portuguese = "pt"
    case spanish = "es"
    case italian = "it"
    case german = "de"
    case french = "fr"
    case hindi = "hi"
    case thai = "th"
    case indonesian = "id"
    case korean = "ko"

    public var id: String { rawValue }

    public var nativeName: String {
        switch self {
        case .english: return "English"
        case .portuguese: return "Português"
        case .spanish: return "Español"
        case .italian: return "Italiano"
        case .german: return "Deutsch"
        case .french: return "Français"
        case .hindi: return "हिन्दी"
        case .thai: return "ไทย"
        case .indonesian: return "Bahasa Indonesia"
        case .korean: return "한국어"
        }
    }
}

public enum WayFindrL10nKey: String, Sendable {
    case arrival
    case timeLeft
    case music
    case noTrack
    case incomingCall
    case activeCall
    case answer
    case hangUp
    case joystick
    case voiceAssistant
    case rain
    case wind
    case uv
    case airQuality
    case sun
    case battery
    case signal
    case gps
    case wallpaper
    case pocketLock
    case pocketLockSubtitle
    case holdToUnlock
    case helpTitle
    case language
    case dashSettings
    case lockedWhileRiding
    case done
}

@MainActor
public final class WayFindrLocalizer: ObservableObject {
    @Published public var language: WayFindrLanguage {
        didSet {
            UserDefaults.standard.set(language.rawValue, forKey: storageKey)
        }
    }

    private let storageKey = "com.wayfindr.ui.language"

    public init() {
        if let saved = UserDefaults.standard.string(forKey: "com.wayfindr.ui.language"),
           let parsed = WayFindrLanguage(rawValue: saved) {
            self.language = parsed
        } else {
            self.language = .english
        }
    }

    public func t(_ key: WayFindrL10nKey) -> String {
        Self.table[language]?[key] ?? Self.table[.english]?[key] ?? key.rawValue
    }

    private static let table: [WayFindrLanguage: [WayFindrL10nKey: String]] = [
        .english: [
            .arrival: "ETA", .timeLeft: "Left", .music: "Music", .noTrack: "No Music Playing",
            .incomingCall: "Incoming Call", .activeCall: "On Call", .answer: "Answer", .hangUp: "Hang Up",
            .joystick: "Joystick", .voiceAssistant: "Siri / Gemini", .rain: "Rain", .wind: "Wind",
            .uv: "UV", .airQuality: "AQI", .sun: "Sun", .battery: "Batt", .signal: "Net", .gps: "GPS",
            .wallpaper: "Wallpaper", .pocketLock: "Pocket Lock",
            .pocketLockSubtitle: "Screen dimmed for pocket ride. Navigation, CarPlay & TPMS remain active.",
            .holdToUnlock: "Hold 1.5s to Unlock", .helpTitle: "WayFindr Help", .language: "Language",
            .dashSettings: "Dash", .lockedWhileRiding: "Locked above 5 km/h", .done: "Done"
        ],
        .portuguese: [
            .arrival: "Chegada", .timeLeft: "Restam", .music: "Música", .noTrack: "Sem música",
            .incomingCall: "Chamada", .activeCall: "Em chamada", .answer: "Atender", .hangUp: "Desligar",
            .joystick: "Joystick", .voiceAssistant: "Siri / Gemini", .rain: "Chuva", .wind: "Vento",
            .uv: "UV", .airQuality: "QAr", .sun: "Sol", .battery: "Bat", .signal: "Sinal", .gps: "GPS",
            .wallpaper: "Papel de Parede", .pocketLock: "Modo Bolso",
            .pocketLockSubtitle: "Tela escurecida para o bolso. Navegação, CarPlay e TPMS continuam ativos.",
            .holdToUnlock: "Segure 1,5s para destravar", .helpTitle: "Ajuda WayFindr", .language: "Idioma",
            .dashSettings: "Painel", .lockedWhileRiding: "Bloqueado acima de 5 km/h", .done: "Concluir"
        ],
        .spanish: [
            .arrival: "Llegada", .timeLeft: "Faltan", .music: "Música", .noTrack: "Sin música",
            .incomingCall: "Llamada", .activeCall: "En llamada", .answer: "Contestar", .hangUp: "Colgar",
            .joystick: "Joystick", .voiceAssistant: "Siri / Gemini", .rain: "Lluvia", .wind: "Viento",
            .uv: "UV", .airQuality: "ICA", .sun: "Sol", .battery: "Bat", .signal: "Red", .gps: "GPS",
            .wallpaper: "Fondo", .pocketLock: "Modo Bolsillo",
            .pocketLockSubtitle: "Pantalla apagada para bolsillo. Navegación, CarPlay y TPMS siguen activos.",
            .holdToUnlock: "Mantén 1,5s para desbloquear", .helpTitle: "Ayuda WayFindr", .language: "Idioma",
            .dashSettings: "Panel", .lockedWhileRiding: "Bloqueado a más de 5 km/h", .done: "Listo"
        ],
        .italian: [
            .arrival: "Arrivo", .timeLeft: "Restano", .music: "Musica", .noTrack: "Nessun brano",
            .incomingCall: "Chiamata", .activeCall: "In chiamata", .answer: "Rispondi", .hangUp: "Chiudi",
            .joystick: "Joystick", .voiceAssistant: "Siri / Gemini", .rain: "Pioggia", .wind: "Vento",
            .uv: "UV", .airQuality: "AQI", .sun: "Sole", .battery: "Batt", .signal: "Rete", .gps: "GPS",
            .wallpaper: "Sfondo", .pocketLock: "Blocco Tasca",
            .pocketLockSubtitle: "Schermo spento per tasca. Navigazione, CarPlay e TPMS restano attivi.",
            .holdToUnlock: "Tieni 1,5s per sbloccare", .helpTitle: "Guida WayFindr", .language: "Lingua",
            .dashSettings: "Cruscotto", .lockedWhileRiding: "Bloccato oltre 5 km/h", .done: "Fine"
        ],
        .german: [
            .arrival: "Ankunft", .timeLeft: "Rest", .music: "Musik", .noTrack: "Keine Musik",
            .incomingCall: "Anruf", .activeCall: "Im Gespräch", .answer: "Annehmen", .hangUp: "Auflegen",
            .joystick: "Joystick", .voiceAssistant: "Siri / Gemini", .rain: "Regen", .wind: "Wind",
            .uv: "UV", .airQuality: "Luft", .sun: "Sonne", .battery: "Akku", .signal: "Netz", .gps: "GPS",
            .wallpaper: "Hintergrund", .pocketLock: "Taschensperre",
            .pocketLockSubtitle: "Display für die Tasche gedimmt. Navigation, CarPlay & TPMS bleiben aktiv.",
            .holdToUnlock: "1,5s halten zum Entsperren", .helpTitle: "WayFindr Hilfe", .language: "Sprache",
            .dashSettings: "Cockpit", .lockedWhileRiding: "Über 5 km/h gesperrt", .done: "Fertig"
        ],
        .french: [
            .arrival: "Arrivée", .timeLeft: "Reste", .music: "Musique", .noTrack: "Aucune lecture",
            .incomingCall: "Appel entrant", .activeCall: "En appel", .answer: "Répondre", .hangUp: "Raccrocher",
            .joystick: "Joystick", .voiceAssistant: "Siri / Gemini", .rain: "Pluie", .wind: "Vent",
            .uv: "UV", .airQuality: "IQA", .sun: "Soleil", .battery: "Batt", .signal: "Réseau", .gps: "GPS",
            .wallpaper: "Fond d'écran", .pocketLock: "Mode Poche",
            .pocketLockSubtitle: "Écran éteint en poche. Navigation, CarPlay et TPMS restent actifs.",
            .holdToUnlock: "Maintenir 1,5s", .helpTitle: "Aide WayFindr", .language: "Langue",
            .dashSettings: "Tableau", .lockedWhileRiding: "Verrouillé > 5 km/h", .done: "Terminer"
        ],
        .hindi: [
            .arrival: "पहुंच", .timeLeft: "शेष", .music: "संगीत", .noTrack: "कोई गाना नहीं",
            .incomingCall: "कॉल आ रही है", .activeCall: "कॉल पर", .answer: "उठाएं", .hangUp: "काटें",
            .joystick: "जॉयस्टिक", .voiceAssistant: "Siri / Gemini", .rain: "बारिश", .wind: "हवा",
            .uv: "UV", .airQuality: "AQI", .sun: "सूर्य", .battery: "बैटरी", .signal: "नेटवर्क", .gps: "GPS",
            .wallpaper: "वॉलपेपर", .pocketLock: "पॉकेट लॉक",
            .pocketLockSubtitle: "पॉकेट राइड के लिए स्क्रीन बंद। नेविगेशन, CarPlay और TPMS चालू रहेंगे।",
            .holdToUnlock: "अनलॉक के लिए 1.5s दबाएं", .helpTitle: "WayFindr सहायता", .language: "भाषा",
            .dashSettings: "डैश", .lockedWhileRiding: "5 km/h से ऊपर लॉक", .done: "हो गया"
        ],
        .thai: [
            .arrival: "ถึง", .timeLeft: "เหลือ", .music: "เพลง", .noTrack: "ไม่มีเพลงเล่นอยู่",
            .incomingCall: "สายเรียกเข้า", .activeCall: "กำลังคุย", .answer: "รับสาย", .hangUp: "วางสาย",
            .joystick: "จอยสติ๊ก", .voiceAssistant: "Siri / Gemini", .rain: "ฝน", .wind: "ลม",
            .uv: "UV", .airQuality: "AQI", .sun: "แดด", .battery: "แบต", .signal: "สัญญาณ", .gps: "GPS",
            .wallpaper: "วอลเปเปอร์", .pocketLock: "ล็อกใส่กระเป๋า",
            .pocketLockSubtitle: "ปิดหน้าจอสำหรับใส่กระเป๋า ระบบนำทาง CarPlay และ TPMS ยังทำงานต่อ",
            .holdToUnlock: "กดค้าง 1.5 วิ เพื่อปลดล็อก", .helpTitle: "ช่วยเหลือ WayFindr", .language: "ภาษา",
            .dashSettings: "หน้าปัด", .lockedWhileRiding: "ล็อกเมื่อเร็วกว่า 5 km/h", .done: "เสร็จสิ้น"
        ],
        .indonesian: [
            .arrival: "Tiba", .timeLeft: "Sisa", .music: "Musik", .noTrack: "Tidak Ada Musik",
            .incomingCall: "Panggilan Masuk", .activeCall: "Dalam Panggilan", .answer: "Angkat", .hangUp: "Tutup",
            .joystick: "Joystick", .voiceAssistant: "Siri / Gemini", .rain: "Hujan", .wind: "Angin",
            .uv: "UV", .airQuality: "AQI", .sun: "Surya", .battery: "Bat", .signal: "Sinyal", .gps: "GPS",
            .wallpaper: "Wallpaper", .pocketLock: "Kunci Saku",
            .pocketLockSubtitle: "Layar gelap untuk saku. Navigasi, CarPlay & TPMS tetap aktif.",
            .holdToUnlock: "Tahan 1,5 dtk untuk buka", .helpTitle: "Bantuan WayFindr", .language: "Bahasa",
            .dashSettings: "Dasbor", .lockedWhileRiding: "Terkunci di atas 5 km/h", .done: "Selesai"
        ],
        .korean: [
            .arrival: "도착", .timeLeft: "남음", .music: "음악", .noTrack: "재생 중인 음악 없음",
            .incomingCall: "수신 전화", .activeCall: "통화 중", .answer: "받기", .hangUp: "끊기",
            .joystick: "조이스틱", .voiceAssistant: "Siri / Gemini", .rain: "비", .wind: "바람",
            .uv: "UV", .airQuality: "공기질", .sun: "일출/몰", .battery: "배터리", .signal: "신호", .gps: "GPS",
            .wallpaper: "배경화면", .pocketLock: "포켓 잠금",
            .pocketLockSubtitle: "주머니 보관용 화면 꺼짐 모드. 내비, CarPlay 및 TPMS는 계속 작동합니다.",
            .holdToUnlock: "1.5초 길게 눌러 잠금 해제", .helpTitle: "WayFindr 도움말", .language: "언어",
            .dashSettings: "대시", .lockedWhileRiding: "5 km/h 초과 시 잠김", .done: "완료"
        ]
    ]
}

// MARK: - 2. Info Ring Models, Open-Meteo Weather/AQI Actor & Device Telemetry

public enum DashWeatherCondition: String, Equatable, Codable, Sendable {
    case clear
    case partlyCloudy
    case overcast
    case fog
    case rain
    case storm

    public var symbolName: String {
        switch self {
        case .clear: return "sun.max.fill"
        case .partlyCloudy: return "cloud.sun.fill"
        case .overcast: return "cloud.fill"
        case .fog: return "cloud.fog.fill"
        case .rain: return "cloud.rain.fill"
        case .storm: return "cloud.bolt.rain.fill"
        }
    }

    public static func fromWMOCode(_ code: Int) -> DashWeatherCondition {
        switch code {
        case 0: return .clear
        case 1, 2: return .partlyCloudy
        case 3: return .overcast
        case 45, 48: return .fog
        case 51...67, 80...82: return .rain
        case 95...99: return .storm
        default: return .partlyCloudy
        }
    }
}

public enum DashNetworkSignal: String, Equatable, Sendable {
    case wifi = "Wi-Fi"
    case cellular = "5G/4G"
    case offline = "Offline"

    public var symbolName: String {
        switch self {
        case .wifi: return "wifi"
        case .cellular: return "antenna.radiowaves.left.and.right"
        case .offline: return "wifi.slash"
        }
    }
}

public struct WayFindrInfoRingSnapshot: Equatable, Sendable {
    public var temperatureCelsius: Double
    public var rainProbabilityPercent: Int
    public var rainMillimetersPerHour: Double
    public var windSpeedKmh: Double
    public var windDirectionDegrees: Double
    public var uvIndex: Double
    public var airQualityIndex: Int
    public var sunEventLabel: String
    public var weatherCondition: DashWeatherCondition
    public var batteryPercent: Int
    public var isBatteryCharging: Bool
    public var networkSignal: DashNetworkSignal
    public var gpsAccuracyMeters: Double?
    public var updatedAt: Date

    public var cardinalWindDirection: String {
        let directions = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        let idx = Int(((windDirectionDegrees + 22.5).truncatingRemainder(dividingBy: 360.0)) / 45.0)
        return directions[max(0, min(idx, directions.count - 1))]
    }

    public var aqiQualityLabel: String {
        switch airQualityIndex {
        case ..<51: return "Good"
        case 51..<101: return "Mod"
        case 101..<151: return "Sens"
        default: return "Poor"
        }
    }

    public init(
        temperatureCelsius: Double = 28.0,
        rainProbabilityPercent: Int = 10,
        rainMillimetersPerHour: Double = 0.0,
        windSpeedKmh: Double = 14.0,
        windDirectionDegrees: Double = 240.0,
        uvIndex: Double = 5.0,
        airQualityIndex: Int = 42,
        sunEventLabel: String = "18:15",
        weatherCondition: DashWeatherCondition = .clear,
        batteryPercent: Int = 85,
        isBatteryCharging: Bool = false,
        networkSignal: DashNetworkSignal = .cellular,
        gpsAccuracyMeters: Double? = nil,
        updatedAt: Date = Date()
    ) {
        self.temperatureCelsius = temperatureCelsius
        self.rainProbabilityPercent = rainProbabilityPercent
        self.rainMillimetersPerHour = rainMillimetersPerHour
        self.windSpeedKmh = windSpeedKmh
        self.windDirectionDegrees = windDirectionDegrees
        self.uvIndex = uvIndex
        self.airQualityIndex = airQualityIndex
        self.sunEventLabel = sunEventLabel
        self.weatherCondition = weatherCondition
        self.batteryPercent = batteryPercent
        self.isBatteryCharging = isBatteryCharging
        self.networkSignal = networkSignal
        self.gpsAccuracyMeters = gpsAccuracyMeters
        self.updatedAt = updatedAt
    }
}

public struct OpenMeteoEnvironmentSample: Sendable {
    public let temperatureCelsius: Double
    public let rainProbabilityPercent: Int
    public let rainMillimetersPerHour: Double
    public let windSpeedKmh: Double
    public let windDirectionDegrees: Double
    public let uvIndex: Double
    public let airQualityIndex: Int
    public let sunEventLabel: String
    public let condition: DashWeatherCondition
}

/// Zero-API-key Open-Meteo Weather & Air Quality client with 15-minute throttling.
public actor OpenMeteoEnvironmentClient {
    private let session: URLSession
    private var lastFetchDate: Date?
    private var cachedSample: OpenMeteoEnvironmentSample?

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func fetchEnvironment(
        latitude: Double,
        longitude: Double,
        forceRefresh: Bool = false
    ) async throws -> OpenMeteoEnvironmentSample {
        if !forceRefresh,
           let cachedSample,
           let lastFetchDate,
           Date().timeIntervalSince(lastFetchDate) < 900.0 {
            return cachedSample
        }

        let weatherURLString = String(
            format: "https://api.open-meteo.com/v1/forecast?latitude=%.4f&longitude=%.4f&current=temperature_2m,precipitation,weather_code,wind_speed_10m,wind_direction_10m&hourly=precipitation_probability,uv_index&daily=sunrise,sunset&timezone=auto&forecast_days=1",
            latitude,
            longitude
        )
        let aqiURLString = String(
            format: "https://air-quality-api.open-meteo.com/v1/air-quality?latitude=%.4f&longitude=%.4f&current=us_aqi,uv_index",
            latitude,
            longitude
        )

        guard let weatherURL = URL(string: weatherURLString),
              let aqiURL = URL(string: aqiURLString) else {
            throw URLError(.badURL)
        }

        async let weatherReq = session.data(from: weatherURL)
        async let aqiReq = session.data(from: aqiURL)

        let (weatherData, _) = try await weatherReq
        let weatherPayload = try JSONDecoder().decode(WeatherPayload.self, from: weatherData)

        var aqiValue = 45
        var uvValue = weatherPayload.hourly?.uvIndex?.first ?? 4.0
        if let (aqiData, _) = try? await aqiReq,
           let aqiPayload = try? JSONDecoder().decode(AQIPayload.self, from: aqiData) {
            if let aqi = aqiPayload.current?.usAQI {
                aqiValue = Int(aqi.rounded())
            }
            if let currentUV = aqiPayload.current?.uvIndex {
                uvValue = currentUV
            }
        }

        let sunString = Self.extractSunLabel(
            sunrise: weatherPayload.daily?.sunrise?.first,
            sunset: weatherPayload.daily?.sunset?.first
        )

        let sample = OpenMeteoEnvironmentSample(
            temperatureCelsius: weatherPayload.current.temperature2m,
            rainProbabilityPercent: weatherPayload.hourly?.precipitationProbability?.first ?? 0,
            rainMillimetersPerHour: weatherPayload.current.precipitation,
            windSpeedKmh: weatherPayload.current.windSpeed10m,
            windDirectionDegrees: weatherPayload.current.windDirection10m,
            uvIndex: max(0.0, uvValue),
            airQualityIndex: max(0, aqiValue),
            sunEventLabel: sunString,
            condition: DashWeatherCondition.fromWMOCode(weatherPayload.current.weatherCode)
        )

        lastFetchDate = Date()
        cachedSample = sample
        SanitizedMapLogger.info(
            "Updated Open-Meteo Info Ring near \(SanitizedMapLogger.redactCoordinate(lat: latitude, lon: longitude))."
        )
        return sample
    }

    private static func extractSunLabel(sunrise: String?, sunset: String?) -> String {
        let hour = Calendar.current.component(.hour, from: Date())
        let chosen = (hour >= 6 && hour < 19) ? sunset : sunrise
        guard let chosen, let tIdx = chosen.lastIndex(of: "T") else {
            return (hour >= 6 && hour < 19) ? "18:30" : "06:15"
        }
        return String(chosen[chosen.index(after: tIdx)...])
    }

    private struct WeatherPayload: Decodable {
        let current: CurrentWeather
        let hourly: HourlyWeather?
        let daily: DailyWeather?
    }

    private struct CurrentWeather: Decodable {
        let temperature2m: Double
        let precipitation: Double
        let weatherCode: Int
        let windSpeed10m: Double
        let windDirection10m: Double

        enum CodingKeys: String, CodingKey {
            case temperature2m = "temperature_2m"
            case precipitation
            case weatherCode = "weather_code"
            case windSpeed10m = "wind_speed_10m"
            case windDirection10m = "wind_direction_10m"
        }
    }

    private struct HourlyWeather: Decodable {
        let precipitationProbability: [Int]?
        let uvIndex: [Double]?

        enum CodingKeys: String, CodingKey {
            case precipitationProbability = "precipitation_probability"
            case uvIndex = "uv_index"
        }
    }

    private struct DailyWeather: Decodable {
        let sunrise: [String]?
        let sunset: [String]?
    }

    private struct AQIPayload: Decodable {
        let current: CurrentAQI?
    }

    private struct CurrentAQI: Decodable {
        let usAQI: Double?
        let uvIndex: Double?

        enum CodingKeys: String, CodingKey {
            case usAQI = "us_aqi"
            case uvIndex = "uv_index"
        }
    }
}

private final class InfoRingLocationBridge: NSObject, CLLocationManagerDelegate, @unchecked Sendable {
    private let manager = CLLocationManager()
    private let onFix: @Sendable (Double, Double, Double) -> Void

    init(onFix: @escaping @Sendable (Double, Double, Double) -> Void) {
        self.onFix = onFix
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = 5.0
    }

    func start() {
        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        }
        manager.startUpdatingLocation()
    }

    func stop() {
        manager.stopUpdatingLocation()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last else { return }
        onFix(latest.coordinate.latitude, latest.coordinate.longitude, latest.horizontalAccuracy)
    }
}

@MainActor
public final class WayFindrInfoRingController: ObservableObject {
    @Published public private(set) var snapshot = WayFindrInfoRingSnapshot()
    @Published public private(set) var isRefreshing: Bool = false

    private let weatherClient = OpenMeteoEnvironmentClient()
    nonisolated(unsafe) private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "com.wayfindr.dash.signal", qos: .utility)
    private var locationBridge: InfoRingLocationBridge?
    nonisolated(unsafe) private var batteryObservers: [NSObjectProtocol] = []

    public init() {
        setupBatteryMonitoring()
        setupNetworkMonitoring()
        setupLocationMonitoring()
    }

    deinit {
        for observer in batteryObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        pathMonitor.cancel()
    }

    public func refreshEnvironment(latitude: Double, longitude: Double, force: Bool = false) {
        isRefreshing = true
        let client = weatherClient
        Task { [weak self] in
            do {
                let sample = try await client.fetchEnvironment(
                    latitude: latitude,
                    longitude: longitude,
                    forceRefresh: force
                )
                guard let self else { return }
                self.snapshot.temperatureCelsius = sample.temperatureCelsius
                self.snapshot.rainProbabilityPercent = sample.rainProbabilityPercent
                self.snapshot.rainMillimetersPerHour = sample.rainMillimetersPerHour
                self.snapshot.windSpeedKmh = sample.windSpeedKmh
                self.snapshot.windDirectionDegrees = sample.windDirectionDegrees
                self.snapshot.uvIndex = sample.uvIndex
                self.snapshot.airQualityIndex = sample.airQualityIndex
                self.snapshot.sunEventLabel = sample.sunEventLabel
                self.snapshot.weatherCondition = sample.condition
                self.snapshot.updatedAt = Date()
                self.isRefreshing = false
            } catch {
                SanitizedMapLogger.warning("Info Ring weather refresh skipped: \(error.localizedDescription)")
                self?.isRefreshing = false
            }
        }
    }

    private func setupBatteryMonitoring() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        readBattery()
        let levelObs = NotificationCenter.default.addObserver(
            forName: UIDevice.batteryLevelDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.readBattery() }
        }
        let stateObs = NotificationCenter.default.addObserver(
            forName: UIDevice.batteryStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.readBattery() }
        }
        batteryObservers = [levelObs, stateObs]
    }

    private func readBattery() {
        let level = UIDevice.current.batteryLevel
        if level >= 0 {
            snapshot.batteryPercent = Int((level * 100.0).rounded())
        }
        let state = UIDevice.current.batteryState
        snapshot.isBatteryCharging = (state == .charging || state == .full)
    }

    private func setupNetworkMonitoring() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let signal: DashNetworkSignal
            if path.status != .satisfied {
                signal = .offline
            } else if path.usesInterfaceType(.wifi) {
                signal = .wifi
            } else {
                signal = .cellular
            }
            Task { @MainActor [weak self] in
                self?.snapshot.networkSignal = signal
            }
        }
        pathMonitor.start(queue: pathQueue)
    }

    private func setupLocationMonitoring() {
        let bridge = InfoRingLocationBridge { [weak self] lat, lon, accuracy in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.snapshot.gpsAccuracyMeters = accuracy >= 0 ? accuracy : nil
                self.refreshEnvironment(latitude: lat, longitude: lon, force: false)
            }
        }
        self.locationBridge = bridge
        bridge.start()
    }
}

// MARK: - 3. Music & Calls Controller (MediaPlayer + CallKit CXCallObserver)

public enum DashCallState: Equatable, Sendable {
    case idle
    case incoming(callerLabel: String, uuid: UUID)
    case active(callerLabel: String, uuid: UUID)

    public var isCallVisible: Bool {
        if case .idle = self { return false }
        return true
    }
}

public struct DashMediaSnapshot: Equatable, Sendable {
    public var title: String
    public var artist: String
    public var isPlaying: Bool

    public init(title: String = "", artist: String = "", isPlaying: Bool = false) {
        self.title = title
        self.artist = artist
        self.isPlaying = isPlaying
    }
}

private final class CallObserverBridge: NSObject, CXCallObserverDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.wayfindr.dash.calls", qos: .userInitiated)
    private let observer = CXCallObserver()
    private let onCallState: @Sendable (DashCallState) -> Void

    init(onCallState: @escaping @Sendable (DashCallState) -> Void) {
        self.onCallState = onCallState
        super.init()
        observer.setDelegate(self, queue: queue)
    }

    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        if call.hasEnded {
            onCallState(.idle)
        } else if call.hasConnected {
            onCallState(.active(callerLabel: "Phone Call", uuid: call.uuid))
        } else if !call.isOutgoing {
            onCallState(.incoming(callerLabel: "Incoming Call", uuid: call.uuid))
        } else {
            onCallState(.active(callerLabel: "Calling…", uuid: call.uuid))
        }
    }
}

@MainActor
public final class WayFindrMediaCallController: ObservableObject {
    @Published public private(set) var media = DashMediaSnapshot()
    @Published public private(set) var callState: DashCallState = .idle
    @Published public private(set) var lastCallNotice: String?

    #if !targetEnvironment(simulator)
    private let musicPlayer = MPMusicPlayerController.systemMusicPlayer
    #endif
    private let callController = CXCallController()
    private var callBridge: CallObserverBridge?
    nonisolated(unsafe) private var mediaObservers: [NSObjectProtocol] = []
    private let simulatorTracks: [(title: String, artist: String)] = [
        ("Himalayan Highway", "Sherpa 450 Ride Mix"),
        ("Khardung La Sunrise", "Mountain Touring FM"),
        ("Coastal Ghats Cruise", "Open Road Radio")
    ]
    private var simulatorTrackIndex: Int = 0

    public init() {
        setupMusicObservers()
        setupCallObserver()
    }

    deinit {
        for observer in mediaObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    public func togglePlayPause() {
        #if targetEnvironment(simulator)
        media.isPlaying.toggle()
        #else
        if musicPlayer.playbackState == .playing {
            musicPlayer.pause()
        } else {
            musicPlayer.play()
        }
        refreshMediaSnapshot()
        #endif
    }

    public func nextTrack() {
        #if targetEnvironment(simulator)
        simulatorTrackIndex = (simulatorTrackIndex + 1) % simulatorTracks.count
        let track = simulatorTracks[simulatorTrackIndex]
        media = DashMediaSnapshot(title: track.title, artist: track.artist, isPlaying: true)
        #else
        musicPlayer.skipToNextItem()
        refreshMediaSnapshot()
        #endif
    }

    public func previousTrack() {
        #if targetEnvironment(simulator)
        simulatorTrackIndex = (simulatorTrackIndex - 1 + simulatorTracks.count) % simulatorTracks.count
        let track = simulatorTracks[simulatorTrackIndex]
        media = DashMediaSnapshot(title: track.title, artist: track.artist, isPlaying: true)
        #else
        musicPlayer.skipToPreviousItem()
        refreshMediaSnapshot()
        #endif
    }

    public func answerIncomingCall() {
        guard case .incoming(let label, let uuid) = callState else { return }
        let action = CXAnswerCallAction(call: uuid)
        let tx = CXTransaction(action: action)
        callController.request(tx) { [weak self] error in
            let hasError = (error != nil)
            let controller = self
            Task { @MainActor in
                guard let controller else { return }
                controller.callState = .active(callerLabel: label, uuid: uuid)
                if hasError {
                    controller.lastCallNotice = "Use helmet HFP button for carrier calls; VoIP/demo call answered."
                }
            }
        }
    }

    public func hangUpCurrentCall() {
        let targetUUID: UUID?
        switch callState {
        case .incoming(_, let uuid), .active(_, let uuid):
            targetUUID = uuid
        case .idle:
            targetUUID = nil
        }
        guard let targetUUID else { return }
        let action = CXEndCallAction(call: targetUUID)
        let tx = CXTransaction(action: action)
        callController.request(tx) { [weak self] _ in
            let controller = self
            Task { @MainActor in
                controller?.callState = .idle
                controller?.lastCallNotice = nil
            }
        }
    }

    /// Allows testing the incoming-call joystick banner safely indoors.
    public func triggerDemoIncomingCall(caller: String = "Riding Buddy") {
        callState = .incoming(callerLabel: caller, uuid: UUID())
    }

    private func setupMusicObservers() {
        #if targetEnvironment(simulator)
        let track = simulatorTracks[0]
        media = DashMediaSnapshot(title: track.title, artist: track.artist, isPlaying: false)
        #else
        musicPlayer.beginGeneratingPlaybackNotifications()
        refreshMediaSnapshot()

        let itemObs = NotificationCenter.default.addObserver(
            forName: .MPMusicPlayerControllerNowPlayingItemDidChange,
            object: musicPlayer,
            queue: .main
        ) { [weak self] _ in
            let controller = self
            Task { @MainActor in controller?.refreshMediaSnapshot() }
        }
        let stateObs = NotificationCenter.default.addObserver(
            forName: .MPMusicPlayerControllerPlaybackStateDidChange,
            object: musicPlayer,
            queue: .main
        ) { [weak self] _ in
            let controller = self
            Task { @MainActor in controller?.refreshMediaSnapshot() }
        }
        mediaObservers = [itemObs, stateObs]
        #endif
    }

    private func refreshMediaSnapshot() {
        #if !targetEnvironment(simulator)
        let item = musicPlayer.nowPlayingItem
        media = DashMediaSnapshot(
            title: item?.title ?? "",
            artist: item?.artist ?? "",
            isPlaying: musicPlayer.playbackState == .playing
        )
        #endif
    }

    private func setupCallObserver() {
        callBridge = CallObserverBridge { [weak self] nextState in
            Task { @MainActor [weak self] in
                self?.callState = nextState
            }
        }
    }
}

// MARK: - 4. Handlebar Joystick (3 Ready-Made Profiles) & Siri / Gemini Voice Bridge

public enum JoystickProfile: String, CaseIterable, Codable, Sendable, Identifiable {
    case himalayan5Way = "Himalayan 5-Way"
    case barButtonsWunderLINQ = "BarButtons / WunderLINQ"
    case compactMediaNav = "Compact Media + Nav"

    public var id: String { rawValue }

    public var mappingSummary: String {
        switch self {
        case .himalayan5Way:
            return "D-Pad: Map/Menu • Center: Confirm / Play / Answer • Hold Center: Siri/Gemini • Back: Hang Up"
        case .barButtonsWunderLINQ:
            return "Arrows: Pan/Menu • +/- or F5/F6: Zoom • Enter: Answer/Play • Esc: Back/Hang Up • V: Voice"
        case .compactMediaNav:
            return "Up/Down: Zoom/Volume • Left/Right: Track Skip • Center: Play/Answer • Hold: Siri/Gemini"
        }
    }
}

public enum JoystickContextMode: String, CaseIterable, Sendable, Identifiable {
    case map = "Map"
    case menu = "Menu"
    case music = "Music"
    case calls = "Calls"

    public var id: String { rawValue }
}

public enum JoystickCommand: String, Sendable {
    case up
    case down
    case left
    case right
    case confirm
    case back
    case zoomIn
    case zoomOut
    case voiceAssistant
    case nextContext
}

public enum VoiceAssistantProvider: String, CaseIterable, Codable, Sendable, Identifiable {
    case geminiApp = "Google Gemini App"
    case siriShortcuts = "Siri Shortcuts"
    case geminiAPIKeychain = "Gemini API (Keychain)"

    public var id: String { rawValue }
}

@MainActor
public final class WayFindrVoiceAssistantBridge: ObservableObject {
    @Published public var preferredProvider: VoiceAssistantProvider {
        didSet {
            UserDefaults.standard.set(preferredProvider.rawValue, forKey: providerKey)
        }
    }
    @Published public private(set) var lastVoiceStatus: String?

    private let providerKey = "com.wayfindr.voice.provider"
    private let geminiKeyAccount = "com.wayfindr.keychain.geminiAPIKey"
    private let keychain = WayFindrKeychainStore()
    private let speechSynthesizer = AVSpeechSynthesizer()

    public init() {
        if let raw = UserDefaults.standard.string(forKey: "com.wayfindr.voice.provider"),
           let parsed = VoiceAssistantProvider(rawValue: raw) {
            self.preferredProvider = parsed
        } else {
            self.preferredProvider = .geminiApp
        }
    }

    public var hasStoredGeminiAPIKey: Bool {
        keychain.read(account: geminiKeyAccount) != nil
    }

    public func saveGeminiAPIKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try? keychain.save(trimmed, forAccount: geminiKeyAccount)
        lastVoiceStatus = "Gemini API key stored securely in Keychain."
    }

    public func triggerVoiceAssistant(currentSpeedKmh: Double) {
        switch preferredProvider {
        case .geminiApp:
            if let url = URL(string: "googlegemini://"), UIApplication.shared.canOpenURL(url) {
                UIApplication.shared.open(url)
                lastVoiceStatus = "Opened Google Gemini."
            } else {
                speakBrief("Gemini app not installed. Say Hey Siri or configure Gemini API key.")
                lastVoiceStatus = "Gemini app unavailable — say Hey Siri or add Gemini Keychain key."
            }
        case .siriShortcuts:
            if let url = URL(string: "shortcuts://"), UIApplication.shared.canOpenURL(url) {
                UIApplication.shared.open(url)
                lastVoiceStatus = "Triggered Siri Shortcuts."
            } else {
                speakBrief("Ready for Siri voice command.")
                lastVoiceStatus = "Say Hey Siri for hands-free control."
            }
        case .geminiAPIKeychain:
            if hasStoredGeminiAPIKey {
                speakBrief("WayFindr Gemini ready. Current speed \(Int(currentSpeedKmh.rounded())) kilometers per hour.")
                lastVoiceStatus = "Gemini Keychain assistant ready."
            } else {
                speakBrief("Add your Gemini API key in Dash Settings while stopped.")
                lastVoiceStatus = "Store a Gemini API key in Keychain while stationary."
            }
        }
    }

    public func speakBrief(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        speechSynthesizer.speak(utterance)
    }
}

@MainActor
public final class WayFindrJoystickController: ObservableObject {
    @Published public var selectedProfile: JoystickProfile {
        didSet {
            UserDefaults.standard.set(selectedProfile.rawValue, forKey: profileStorageKey)
        }
    }
    @Published public var activeContext: JoystickContextMode = .map
    @Published public private(set) var connectedDeviceName: String?
    @Published public private(set) var lastCommandLabel: String?

    public var onCommand: ((JoystickCommand) -> Void)?

    private let profileStorageKey = "com.wayfindr.joystick.profile"
    nonisolated(unsafe) private var controllerObservers: [NSObjectProtocol] = []

    public init() {
        if let raw = UserDefaults.standard.string(forKey: "com.wayfindr.joystick.profile"),
           let parsed = JoystickProfile(rawValue: raw) {
            self.selectedProfile = parsed
        } else {
            self.selectedProfile = .himalayan5Way
        }
        setupHardwareControllerObservers()
    }

    deinit {
        for observer in controllerObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    public func dispatch(_ command: JoystickCommand) {
        lastCommandLabel = command.rawValue.capitalized
        if command == .nextContext {
            let modes = JoystickContextMode.allCases
            if let idx = modes.firstIndex(of: activeContext) {
                activeContext = modes[(idx + 1) % modes.count]
            }
            return
        }
        onCommand?(command)
    }

    /// Maps Bluetooth HID keyboard keys (BarButtons / WunderLINQ / handlebar remotes) into JoystickCommands.
    public func handleKeyPress(_ key: KeyEquivalent) -> Bool {
        switch key.character {
        case KeyEquivalent.upArrow.character:
            dispatch(selectedProfile == .compactMediaNav ? .zoomIn : .up)
            return true
        case KeyEquivalent.downArrow.character:
            dispatch(selectedProfile == .compactMediaNav ? .zoomOut : .down)
            return true
        case KeyEquivalent.leftArrow.character:
            dispatch(.left)
            return true
        case KeyEquivalent.rightArrow.character:
            dispatch(.right)
            return true
        case KeyEquivalent.return.character, KeyEquivalent.space.character:
            dispatch(.confirm)
            return true
        case KeyEquivalent.escape.character:
            dispatch(.back)
            return true
        case "+", "=":
            dispatch(.zoomIn)
            return true
        case "-":
            dispatch(.zoomOut)
            return true
        case "v", "V":
            dispatch(.voiceAssistant)
            return true
        case KeyEquivalent.tab.character:
            dispatch(.nextContext)
            return true
        default:
            return false
        }
    }

    private func setupHardwareControllerObservers() {
        for existing in GCController.controllers() {
            attachGamepad(existing)
        }
        if let keyboard = GCKeyboard.coalesced {
            connectedDeviceName = keyboard.vendorName ?? "Bluetooth HID Joystick"
        }

        let connectObs = NotificationCenter.default.addObserver(
            forName: .GCControllerDidConnect,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                for ctrl in GCController.controllers() {
                    self?.attachGamepad(ctrl)
                }
            }
        }
        let disconnectObs = NotificationCenter.default.addObserver(
            forName: .GCControllerDidDisconnect,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.connectedDeviceName = GCController.controllers().first?.vendorName
            }
        }
        controllerObservers = [connectObs, disconnectObs]
    }

    private func attachGamepad(_ controller: GCController) {
        connectedDeviceName = controller.vendorName ?? "Handlebar Joystick"
        guard let pad = controller.extendedGamepad else { return }

        pad.dpad.up.pressedChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            Task { @MainActor [weak self] in self?.dispatch(.up) }
        }
        pad.dpad.down.pressedChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            Task { @MainActor [weak self] in self?.dispatch(.down) }
        }
        pad.dpad.left.pressedChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            Task { @MainActor [weak self] in self?.dispatch(.left) }
        }
        pad.dpad.right.pressedChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            Task { @MainActor [weak self] in self?.dispatch(.right) }
        }
        pad.buttonA.pressedChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            Task { @MainActor [weak self] in self?.dispatch(.confirm) }
        }
        pad.buttonB.pressedChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            Task { @MainActor [weak self] in self?.dispatch(.back) }
        }
        pad.buttonY.pressedChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            Task { @MainActor [weak self] in self?.dispatch(.voiceAssistant) }
        }
        pad.buttonX.pressedChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            Task { @MainActor [weak self] in self?.dispatch(.nextContext) }
        }
        pad.rightShoulder.pressedChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            Task { @MainActor [weak self] in self?.dispatch(.zoomIn) }
        }
        pad.leftShoulder.pressedChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            Task { @MainActor [weak self] in self?.dispatch(.zoomOut) }
        }
    }
}

// MARK: - 5. Round-Glass Photo & Dynamic Road/Weather Wallpaper Store

public enum WayFindrWallpaperMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case mapOnly = "Live Map"
    case dynamicRoadWeather = "Dynamic Road (Time & Weather)"
    case fixedPhoto = "Fixed Photo"
    case rotatingPhotos = "Photo Slideshow"

    public var id: String { rawValue }
}

public struct RoundGlassPhotoCrop: Equatable, Codable, Sendable {
    public var scale: Double
    public var offsetX: Double
    public var offsetY: Double
    public var dimOpacity: Double
    public var blurRadius: Double

    public init(
        scale: Double = 1.0,
        offsetX: Double = 0.0,
        offsetY: Double = 0.0,
        dimOpacity: Double = 0.35,
        blurRadius: Double = 0.0
    ) {
        self.scale = scale
        self.offsetX = offsetX
        self.offsetY = offsetY
        self.dimOpacity = dimOpacity
        self.blurRadius = blurRadius
    }
}

public struct SavedDashPhoto: Identifiable, Equatable, Codable, Sendable {
    public let id: UUID
    public let filename: String
    public var crop: RoundGlassPhotoCrop

    public init(id: UUID = UUID(), filename: String, crop: RoundGlassPhotoCrop = RoundGlassPhotoCrop()) {
        self.id = id
        self.filename = filename
        self.crop = crop
    }
}

@MainActor
public final class WayFindrWallpaperStore: ObservableObject {
    @Published public var mode: WayFindrWallpaperMode = .mapOnly {
        didSet { persistConfig(); restartRotationIfNeeded() }
    }
    @Published public var rotationIntervalSeconds: TimeInterval = 30.0 {
        didSet { persistConfig(); restartRotationIfNeeded() }
    }
    @Published public private(set) var photos: [SavedDashPhoto] = []
    @Published public var activePhotoIndex: Int = 0

    private let configKey = "com.wayfindr.wallpaper.config"
    nonisolated(unsafe) private var rotationTask: Task<Void, Never>?

    public init() {
        loadConfig()
        restartRotationIfNeeded()
    }

    deinit {
        rotationTask?.cancel()
    }

    public var activePhoto: SavedDashPhoto? {
        guard !photos.isEmpty else { return nil }
        let safeIndex = activePhotoIndex % photos.count
        return photos[safeIndex]
    }

    public func addPhotoData(_ data: Data) {
        guard let uiImage = UIImage(data: data),
              let jpeg = uiImage.jpegData(compressionQuality: 0.82) else {
            return
        }
        let id = UUID()
        let filename = "dash_\(id.uuidString).jpg"
        let url = wallpaperDirectory().appendingPathComponent(filename)
        try? jpeg.write(to: url, options: .atomic)
        photos.append(SavedDashPhoto(id: id, filename: filename))
        activePhotoIndex = max(0, photos.count - 1)
        if mode == .mapOnly || mode == .dynamicRoadWeather {
            mode = photos.count > 1 ? .rotatingPhotos : .fixedPhoto
        }
        persistConfig()
        restartRotationIfNeeded()
    }

    public func updateCrop(for photoID: UUID, crop: RoundGlassPhotoCrop) {
        guard let idx = photos.firstIndex(where: { $0.id == photoID }) else { return }
        photos[idx].crop = crop
        persistConfig()
    }

    public func removePhoto(id: UUID) {
        guard let idx = photos.firstIndex(where: { $0.id == id }) else { return }
        let fileURL = wallpaperDirectory().appendingPathComponent(photos[idx].filename)
        try? FileManager.default.removeItem(at: fileURL)
        photos.remove(at: idx)
        if activePhotoIndex >= photos.count {
            activePhotoIndex = max(0, photos.count - 1)
        }
        if photos.isEmpty && (mode == .fixedPhoto || mode == .rotatingPhotos) {
            mode = .dynamicRoadWeather
        }
        persistConfig()
    }

    public func loadUIImage(for photo: SavedDashPhoto) -> UIImage? {
        let url = wallpaperDirectory().appendingPathComponent(photo.filename)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return UIImage(data: data)
    }

    private func wallpaperDirectory() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("WayFindrWallpapers", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private func restartRotationIfNeeded() {
        rotationTask?.cancel()
        rotationTask = nil
        guard mode == .rotatingPhotos, photos.count > 1 else { return }

        let intervalNs = UInt64(max(10.0, rotationIntervalSeconds) * 1_000_000_000)
        rotationTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: intervalNs)
                guard !Task.isCancelled, let self else { break }
                if !self.photos.isEmpty {
                    self.activePhotoIndex = (self.activePhotoIndex + 1) % self.photos.count
                }
            }
        }
    }

    private struct PersistedConfig: Codable {
        let mode: WayFindrWallpaperMode
        let rotationIntervalSeconds: TimeInterval
        let photos: [SavedDashPhoto]
    }

    private func persistConfig() {
        let cfg = PersistedConfig(
            mode: mode,
            rotationIntervalSeconds: rotationIntervalSeconds,
            photos: photos
        )
        if let data = try? JSONEncoder().encode(cfg) {
            UserDefaults.standard.set(data, forKey: configKey)
        }
    }

    private func loadConfig() {
        guard let data = UserDefaults.standard.data(forKey: configKey),
              let cfg = try? JSONDecoder().decode(PersistedConfig.self, from: data) else {
            return
        }
        mode = cfg.mode
        rotationIntervalSeconds = cfg.rotationIntervalSeconds
        photos = cfg.photos
    }
}
