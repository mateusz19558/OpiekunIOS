import Foundation
import UIKit

public extension Notification.Name {
    static let opiekunConnectionFallbackChanged = Notification.Name("opiekunConnectionFallbackChanged")
}

public enum APIError: LocalizedError {
    case invalidURL
    case unauthorized
    case serverError(Int)
    case decodingError(Error)
    case networkError(Error)
    case invalidResponse
    case custom(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Nieprawidłowy adres serwera"
        case .unauthorized:
            return "Brak autoryzacji (nieprawidłowy PIN rodzica)"
        case .serverError(let code):
            return "Błąd serwera (kod: \(code))"
        case .decodingError(let err):
            return "Błąd przetwarzania danych: \(err.localizedDescription)"
        case .networkError(let err):
            return "Błąd sieci: \(err.localizedDescription)"
        case .invalidResponse:
            return "Otrzymano nieprawidłową odpowiedź"
        case .custom(let msg):
            return msg
        }
    }
}

public final class APIService {
    public static let shared = APIService()

    private let session: URLSession
    private let jsonDecoder: JSONDecoder
    private let jsonEncoder: JSONEncoder

    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 15
        self.session = URLSession(configuration: config)

        self.jsonDecoder = JSONDecoder()
        self.jsonDecoder.keyDecodingStrategy = .convertFromSnakeCase

        self.jsonEncoder = JSONEncoder()
    }

    // Dynamic decoder for camelCase or exact match
    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        // First try standard
        let standardDecoder = JSONDecoder()
        do {
            return try standardDecoder.decode(T.self, from: data)
        } catch {
            // Try with snake_case
            return try jsonDecoder.decode(T.self, from: data)
        }
    }

    private func makeRequest(
        endpoint: String,
        method: String = "GET",
        profile: ConnectionProfile,
        body: Data? = nil,
        timeout: TimeInterval? = nil
    ) throws -> URLRequest {
        guard let url = URL(string: "\(profile.baseURLString)\(endpoint)") else {
            throw APIError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        if let timeout = timeout {
            request.timeoutInterval = timeout
        }
        request.setValue(profile.pin, forHTTPHeaderField: "X-Parent-PIN")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        if let body = body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }

        return request
    }

    private func performRequest(
        endpoint: String,
        method: String = "GET",
        profile: ConnectionProfile,
        body: Data? = nil
    ) async throws -> (Data, HTTPURLResponse, ConnectionProfile) {
        let canFallback = (profile.mode == .auto && !profile.cleanRemoteURLString.isEmpty)
        let primaryTimeout: TimeInterval = (canFallback && !profile.isRemoteFallbackActive) ? 2.5 : 10.0

        do {
            let req = try makeRequest(endpoint: endpoint, method: method, profile: profile, body: body, timeout: primaryTimeout)
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
            if http.statusCode == 401 { throw APIError.unauthorized }

            // If a stale remote tunnel returns 502/503/520-530, try local fallback if available
            if canFallback && profile.isRemoteFallbackActive && (http.statusCode == 502 || http.statusCode == 503 || (520...530).contains(http.statusCode)) {
                throw APIError.serverError(http.statusCode)
            }

            guard (200...299).contains(http.statusCode) else {
                throw APIError.serverError(http.statusCode)
            }
            return (data, http, profile)
        } catch let error as APIError {
            if case .unauthorized = error { throw error }
            if case .invalidURL = error, !canFallback { throw error }
            if case .serverError(let code) = error, !(canFallback && profile.isRemoteFallbackActive && (code == 502 || code == 503 || (520...530).contains(code))) {
                throw error
            }
            guard canFallback else { throw error }
        } catch {
            guard canFallback else { throw error }
        }

        // Automatic fallback: Local <-> Remote (LTE)
        var fallbackProfile = profile
        fallbackProfile.isRemoteFallbackActive = !profile.isRemoteFallbackActive
        let fallbackReq = try makeRequest(endpoint: endpoint, method: method, profile: fallbackProfile, body: body, timeout: 10.0)
        let (data, response) = try await session.data(for: fallbackReq)
        guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
        if http.statusCode == 401 { throw APIError.unauthorized }
        guard (200...299).contains(http.statusCode) else {
            throw APIError.serverError(http.statusCode)
        }

        await MainActor.run {
            NotificationCenter.default.post(name: .opiekunConnectionFallbackChanged, object: fallbackProfile.isRemoteFallbackActive)
        }
        return (data, http, fallbackProfile)
    }

    // MARK: - Status
    public func getStatus(profile: ConnectionProfile) async throws -> GuardianStatus {
        let (data, _, _) = try await performRequest(endpoint: "/api/status", profile: profile)
        return try decode(GuardianStatus.self, from: data)
    }

    public func getStatusWithResolvedProfile(profile: ConnectionProfile) async throws -> (GuardianStatus, ConnectionProfile) {
        let (data, _, usedProfile) = try await performRequest(endpoint: "/api/status", profile: profile)
        let status = try decode(GuardianStatus.self, from: data)
        return (status, usedProfile)
    }

    // MARK: - Verify PIN
    public func verifyPin(pin: String, profile: ConnectionProfile) async throws -> Bool {
        let body = try JSONSerialization.data(withJSONObject: ["pin": pin])
        let (data, _, _) = try await performRequest(endpoint: "/api/verify-pin", method: "POST", profile: profile, body: body)

        struct VerifyResponse: Codable {
            let success: Bool
        }
        let res = try decode(VerifyResponse.self, from: data)
        return res.success
    }

    // MARK: - Lock / Unlock
    public func setManualLock(locked: Bool, profile: ConnectionProfile) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["locked": locked])
        _ = try await performRequest(endpoint: "/api/lock", method: "POST", profile: profile, body: body)
    }

    // MARK: - Internet Killswitch
    public func setInternetBlocked(blocked: Bool, profile: ConnectionProfile) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["blocked": blocked])
        _ = try await performRequest(endpoint: "/api/block-internet", method: "POST", profile: profile, body: body)
    }

    // MARK: - Website Block
    public func setWebsitesBlocked(enabled: Bool, profile: ConnectionProfile) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["enabled": enabled])
        _ = try await performRequest(endpoint: "/api/block-websites", method: "POST", profile: profile, body: body)
    }

    // MARK: - Windows Settings
    public func setWindowsSettingsBlocked(blocked: Bool, profile: ConnectionProfile) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["blocked": blocked])
        _ = try await performRequest(endpoint: "/api/toggle-windows-settings", method: "POST", profile: profile, body: body)
    }

    // MARK: - System Tools (CMD, Regedit, PowerShell)
    public func setSystemToolsBlocked(blocked: Bool, profile: ConnectionProfile) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["blocked": blocked])
        _ = try await performRequest(endpoint: "/api/toggle-system-tools", method: "POST", profile: profile, body: body)
    }

    // MARK: - Blocked Applications Master Toggle
    public func setBlockedApplicationsEnabled(enabled: Bool, profile: ConnectionProfile) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["enabled": enabled])
        _ = try await performRequest(endpoint: "/api/toggle-blocked-apps", method: "POST", profile: profile, body: body)
    }

    // MARK: - Add / Remove Blocked App
    public func addBlockedApp(appName: String, profile: ConnectionProfile) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["appName": appName])
        _ = try await performRequest(endpoint: "/api/add-blocked-app", method: "POST", profile: profile, body: body)
    }

    public func removeBlockedApp(appName: String, profile: ConnectionProfile) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["appName": appName])
        _ = try await performRequest(endpoint: "/api/remove-blocked-app", method: "POST", profile: profile, body: body)
    }

    // MARK: - Running Processes
    public func getRunningApps(profile: ConnectionProfile) async throws -> [RunningApp] {
        let (data, _, _) = try await performRequest(endpoint: "/api/running-apps", profile: profile)
        return try decode([RunningApp].self, from: data)
    }

    // MARK: - Screenshot
    public func fetchScreenshot(profile: ConnectionProfile) async throws -> UIImage {
        let (data, _, _) = try await performRequest(endpoint: "/api/screenshot", profile: profile)
        guard let image = UIImage(data: data) else {
            throw APIError.custom("Nie udało się zdekodować obrazu zrzutu ekranu")
        }
        return image
    }

    // MARK: - Send Message
    public func sendMessage(message: String, profile: ConnectionProfile) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["message": message])
        _ = try await performRequest(endpoint: "/api/send-message", method: "POST", profile: profile, body: body)
    }

    // MARK: - Bonus Time & Reset
    public func addBonusTime(minutes: Int, profile: ConnectionProfile) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["minutes": minutes])
        _ = try await performRequest(endpoint: "/api/add-bonus-time", method: "POST", profile: profile, body: body)
    }

    public func resetTodayTime(profile: ConnectionProfile) async throws {
        _ = try await performRequest(endpoint: "/api/reset-today-time", method: "POST", profile: profile)
    }

    // MARK: - Scheduled Lock
    public func scheduleLock(minutes: Int, profile: ConnectionProfile) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["minutes": minutes])
        _ = try await performRequest(endpoint: "/api/schedule-lock", method: "POST", profile: profile, body: body)
    }

    public func cancelScheduledLock(profile: ConnectionProfile) async throws {
        _ = try await performRequest(endpoint: "/api/cancel-scheduled-lock", method: "POST", profile: profile)
    }

    // MARK: - Time Request Response
    public func respondTimeRequest(id: String, approved: Bool, minutes: Int? = nil, profile: ConnectionProfile) async throws {
        var payload: [String: Any] = ["id": id, "approved": approved]
        if let minutes = minutes {
            payload["minutes"] = minutes
        }
        let body = try JSONSerialization.data(withJSONObject: payload)
        _ = try await performRequest(endpoint: "/api/time-request/respond", method: "POST", profile: profile, body: body)
    }

    // MARK: - Windows Users
    public func getUsers(profile: ConnectionProfile) async throws -> UsersResponse {
        let (data, _, _) = try await performRequest(endpoint: "/api/users", profile: profile)
        return try decode(UsersResponse.self, from: data)
    }

    // MARK: - Full Settings
    public func getSettings(profile: ConnectionProfile) async throws -> AppSettings {
        let (data, _, _) = try await performRequest(endpoint: "/api/settings", profile: profile)
        return try decode(AppSettings.self, from: data)
    }

    public func saveSettings(settings: AppSettings, profile: ConnectionProfile) async throws {
        let encoder = JSONEncoder()
        let body = try encoder.encode(settings)
        _ = try await performRequest(endpoint: "/api/settings", method: "POST", profile: profile, body: body)
    }

    // MARK: - Logs
    public func getLogs(profile: ConnectionProfile) async throws -> LogsResponse {
        let (data, _, _) = try await performRequest(endpoint: "/api/logs", profile: profile)
        return try decode(LogsResponse.self, from: data)
    }

    public func clearLogs(profile: ConnectionProfile) async throws {
        _ = try await performRequest(endpoint: "/api/logs/clear", method: "POST", profile: profile)
    }

    // MARK: - Remote Mode
    public func setRemoteMode(enabled: Bool, blockInput: Bool, profile: ConnectionProfile) async throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "enabled": enabled,
            "blockInput": blockInput
        ])
        _ = try await performRequest(endpoint: "/api/remote-mode", method: "POST", profile: profile, body: body)
    }

    // MARK: - Remote Desktop Control (Mouse, Keyboard & Fast Screen)
    public func fetchRemoteScreen(quality: Int = 55, profile: ConnectionProfile) async throws -> UIImage {
        let (data, _, _) = try await performRequest(endpoint: "/api/remote/screen?q=\(quality)", profile: profile)
        guard let image = UIImage(data: data) else {
            throw APIError.custom("Nie udało się zdekodować obrazu")
        }
        return image
    }

    public func sendRemoteMouse(x: Double, y: Double, action: String = "click", scroll: Int = 0, profile: ConnectionProfile) async throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "x": x,
            "y": y,
            "action": action,
            "scroll": scroll
        ])
        _ = try await performRequest(endpoint: "/api/remote/mouse", method: "POST", profile: profile, body: body)
    }

    public func sendRemoteKeyboard(text: String? = nil, key: String? = nil, profile: ConnectionProfile) async throws {
        var dict: [String: Any] = [:]
        if let text = text, !text.isEmpty { dict["text"] = text }
        if let key = key, !key.isEmpty { dict["key"] = key }
        let body = try JSONSerialization.data(withJSONObject: dict)
        _ = try await performRequest(endpoint: "/api/remote/keyboard", method: "POST", profile: profile, body: body)
    }
}

