import Foundation
import Observation
import Security

private final class WatermarkLicenseSnapshot: @unchecked Sendable {
    static let shared = WatermarkLicenseSnapshot()
    private let lock = NSLock()
    private var unlocked = false

    var isUnlocked: Bool {
        get { lock.withLock { unlocked } }
        set { lock.withLock { unlocked = newValue } }
    }
}

/// Manages the one-time €5 Polar.sh license that unlocks turning off the Gild
/// corner watermark. Verification uses Polar's unauthenticated customer-portal
/// endpoints (safe to call directly from a desktop app, no secret token needed),
/// then persists the validated activation in the macOS Keychain for offline use.
@MainActor
@Observable
final class WatermarkLicense {
    /// Fill in your Polar.sh Checkout Link and Organization ID after creating a
    /// €5 one-time product with a "License Keys" benefit on https://polar.sh.
    /// You can set these constants directly or override them via Info.plist keys
    /// (`GildCheckoutURL`, `GildPolarOrganizationID`, `GildPolarBenefitID`).
    enum Config {
        static let defaultCheckoutURL = "https://buy.polar.sh/polar_cl_cWlF9RE5PFAoFBOydm9y6LHk0sx2Oobs8qqil30MKdZ"
        static let defaultPolarOrganizationID = "4853b783-ea3b-4017-b74f-7ed68183b786"
        static let defaultPolarBenefitID = "2fb9aa45-be5c-4cdb-a89e-ebca5e2de526"

        static var checkoutURL: URL? {
            let raw = plistString("GildCheckoutURL") ?? defaultCheckoutURL
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("REPLACE_") else { return nil }
            return URL(string: trimmed)
        }

        static var polarOrganizationID: String {
            let raw = plistString("GildPolarOrganizationID") ?? defaultPolarOrganizationID
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        static var polarBenefitID: String? {
            let raw = plistString("GildPolarBenefitID") ?? defaultPolarBenefitID
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty || trimmed.hasPrefix("REPLACE_") ? nil : trimmed
        }

        static var isConfigured: Bool {
            !polarOrganizationID.isEmpty && !polarOrganizationID.hasPrefix("REPLACE_")
        }

        private static func plistString(_ key: String) -> String? {
            guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    struct StoredLicense: Codable, Equatable, Sendable {
        let key: String
        let activationID: String?
        let displayKey: String
        let activatedAt: Date
    }

    static let shared = WatermarkLicense()

    /// Thread-safe read for `EditedVideo` / `Compositor` render paths.
    nonisolated static var isUnlockedSnapshot: Bool {
        WatermarkLicenseSnapshot.shared.isUnlocked
    }

    private(set) var stored: StoredLicense?
    private(set) var isValidating = false
    var errorMessage: String?

    var isUnlocked: Bool { stored != nil }

    private static let keychainService = "com.faustozamparelli.gild.watermark-license"
    private static let legacyKeychainService = "dev.ciak.Ciak.watermark-license"
    private static let keychainAccount = "polar-license"

    private init() {
        let loaded = Self.loadFromKeychain()
        stored = loaded
        Self.setSnapshot(loaded != nil)
    }

    /// Activates (or validates, if the Polar benefit has no seat limit) `rawKey`
    /// against Polar.sh and saves the result in macOS Keychain.
    @discardableResult
    func activate(key rawKey: String) async -> Bool {
        guard !isValidating else { return false }
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            errorMessage = "Enter your license key."
            return false
        }
        guard Config.isConfigured else {
            errorMessage = "Checkout is not configured in this build."
            return false
        }

        isValidating = true
        errorMessage = nil
        defer { isValidating = false }

        let organizationID = Config.polarOrganizationID
        let benefitID = Config.polarBenefitID
        do {
            let result = try await Self.verifyWithPolar(
                key: key,
                organizationID: organizationID,
                benefitID: benefitID
            )
            do {
                try Self.saveToKeychain(result)
            } catch {
                if let activationID = result.activationID {
                    await Self.deactivateOnPolar(
                        key: result.key,
                        organizationID: organizationID,
                        activationID: activationID
                    )
                }
                throw error
            }
            stored = result
            Self.setSnapshot(true)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// Deactivates the current machine on Polar and removes the stored license
    /// from Keychain so the watermark locks back on. Returns `true` if cleared.
    @discardableResult
    func deactivate() async -> Bool {
        guard !isValidating else { return false }
        guard let current = stored else { return true }

        isValidating = true
        errorMessage = nil
        defer { isValidating = false }

        if let activationID = current.activationID, Config.isConfigured {
            let released = await Self.deactivateOnPolar(
                key: current.key,
                organizationID: Config.polarOrganizationID,
                activationID: activationID
            )
            guard released else {
                errorMessage = "Could not reach Polar to release this Mac's seat. Check your internet connection and try again."
                return false
            }
        }

        stored = nil
        Self.setSnapshot(false)
        Self.deleteFromKeychain()
        return true
    }

    private static func setSnapshot(_ unlocked: Bool) {
        WatermarkLicenseSnapshot.shared.isUnlocked = unlocked
    }

    // MARK: Polar.sh Customer Portal API

    private enum LicenseError: LocalizedError {
        case invalidResponse
        case rejected(String)
        case keychain(OSStatus)

        var errorDescription: String? {
            switch self {
            case .invalidResponse:
                "Could not read the response from Polar. Check your connection and try again."
            case .rejected(let message):
                message
            case .keychain(let status):
                "Could not save license to Keychain (error \(status))."
            }
        }
    }

    private struct PolarLicenseKeyDTO: Decodable {
        let status: String
        let displayKey: String?
        let benefitID: String?
        let expiresAt: String?

        enum CodingKeys: String, CodingKey {
            case status
            case displayKey = "display_key"
            case benefitID = "benefit_id"
            case expiresAt = "expires_at"
        }
    }

    private struct PolarActivateResponse: Decodable {
        let id: String
        let licenseKey: PolarLicenseKeyDTO

        enum CodingKeys: String, CodingKey {
            case id
            case licenseKey = "license_key"
        }
    }

    private struct PolarErrorEnvelope: Decodable {
        let detail: Detail?
        let errorDescription: String?

        enum CodingKeys: String, CodingKey {
            case detail
            case errorDescription = "error_description"
        }

        enum Detail: Decodable {
            case message(String)
            case items([DetailItem])

            struct DetailItem: Decodable {
                let msg: String?
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let str = try? container.decode(String.self) {
                    self = .message(str)
                } else if let arr = try? container.decode([DetailItem].self) {
                    self = .items(arr)
                } else {
                    self = .message("License validation failed.")
                }
            }

            var text: String {
                switch self {
                case .message(let s): s
                case .items(let items): items.compactMap(\.msg).joined(separator: " ")
                }
            }
        }

        var message: String? {
            if let text = detail?.text, !text.isEmpty { return text }
            if let desc = errorDescription, !desc.isEmpty { return desc }
            return nil
        }
    }

    nonisolated private static func verifyWithPolar(key: String, organizationID: String, benefitID: String?) async throws -> StoredLicense {
        let rawHost = ProcessInfo.processInfo.hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = rawHost.isEmpty ? "Mac" : rawHost
        let activateBody: [String: Any] = [
            "key": key,
            "organization_id": organizationID,
            "label": label,
        ]
        let (activateData, activateCode) = try await postJSON(
            url: URL(string: "https://api.polar.sh/v1/customer-portal/license-keys/activate")!,
            body: activateBody
        )

        if (200...299).contains(activateCode) {
            guard let decoded = try? JSONDecoder().decode(PolarActivateResponse.self, from: activateData) else {
                // The activation went through but its reply is unreadable: it
                // used a seat, so give it back if its id can be found.
                let object = try? JSONSerialization.jsonObject(with: activateData) as? [String: Any]
                if let activationID = object?["id"] as? String {
                    await deactivateOnPolar(key: key, organizationID: organizationID, activationID: activationID)
                    throw LicenseError.invalidResponse
                }
                throw LicenseError.rejected("Polar activated this key but its reply could not be read, so this Mac may be using a seat. Try again; if Polar says the key is active on too many Macs, contact the author.")
            }
            do {
                try ensureGranted(decoded.licenseKey, requiredBenefitID: benefitID)
            } catch {
                await deactivateOnPolar(key: key, organizationID: organizationID, activationID: decoded.id)
                throw error
            }
            return StoredLicense(
                key: key,
                activationID: decoded.id,
                displayKey: decoded.licenseKey.displayKey ?? Self.mask(key),
                activatedAt: Date()
            )
        }

        // If the Polar benefit does not enable activation/seat limits, Polar rejects
        // /activate and expects /validate instead. Never fall back on seat-limit errors.
        let activateError = parsePolarError(activateData)
        let lowerError = activateError?.lowercased() ?? ""
        let isSeatLimit = lowerError.contains("limit")
            || lowerError.contains("reached")
            || lowerError.contains("exceeded")
        let shouldFallbackToValidate = (activateCode == 403 || activateCode == 422)
            && !isSeatLimit
            && (lowerError.contains("does not require activation")
                || lowerError.contains("does not support activation")
                || lowerError.contains("/validate")
                || lowerError.contains("not enabled"))

        if shouldFallbackToValidate {
            var validateBody: [String: Any] = [
                "key": key,
                "organization_id": organizationID,
            ]
            if let benefitID { validateBody["benefit_id"] = benefitID }
            let (validateData, validateCode) = try await postJSON(
                url: URL(string: "https://api.polar.sh/v1/customer-portal/license-keys/validate")!,
                body: validateBody
            )
            if (200...299).contains(validateCode) {
                guard let decoded = try? JSONDecoder().decode(PolarLicenseKeyDTO.self, from: validateData) else {
                    throw LicenseError.invalidResponse
                }
                try ensureGranted(decoded, requiredBenefitID: benefitID)
                return StoredLicense(
                    key: key,
                    activationID: nil,
                    displayKey: decoded.displayKey ?? Self.mask(key),
                    activatedAt: Date()
                )
            }
            throw LicenseError.rejected(parsePolarError(validateData) ?? "This license key is not valid.")
        }

        if isSeatLimit, activateCode == 403 || activateCode == 422 {
            throw LicenseError.rejected("This license key is already active on too many Macs. Deactivate it on one of them (from that Mac's Gild) or contact the author, then try again.")
        }
        if activateCode == 404 {
            throw LicenseError.rejected("License key not found. Double-check the key and try again.")
        }
        throw LicenseError.rejected(activateError ?? "Could not validate this license key (HTTP \(activateCode)).")
    }

    @discardableResult
    nonisolated private static func deactivateOnPolar(key: String, organizationID: String, activationID: String) async -> Bool {
        let body: [String: Any] = [
            "key": key,
            "organization_id": organizationID,
            "activation_id": activationID,
        ]
        guard let (_, code) = try? await postJSON(
            url: URL(string: "https://api.polar.sh/v1/customer-portal/license-keys/deactivate")!,
            body: body
        ) else {
            return false
        }
        return (200...299).contains(code) || code == 404
    }

    nonisolated private static func ensureGranted(_ dto: PolarLicenseKeyDTO, requiredBenefitID: String?) throws {
        guard dto.status.lowercased() == "granted" else {
            throw LicenseError.rejected("This license key is \(dto.status).")
        }
        if let requiredBenefitID {
            guard dto.benefitID == requiredBenefitID else {
                throw LicenseError.rejected("This license key is for a different product.")
            }
        }
        if let expiresRaw = dto.expiresAt,
           let expires = parseISO8601Date(expiresRaw),
           expires < Date() {
            throw LicenseError.rejected("This license key has expired.")
        }
    }

    nonisolated private static func parseISO8601Date(_ string: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) {
            return date
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
    }

    nonisolated private static func postJSON(url: URL, body: [String: Any]) async throws -> (Data, Int) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LicenseError.invalidResponse
        }
        return (data, http.statusCode)
    }

    nonisolated private static func parsePolarError(_ data: Data) -> String? {
        try? JSONDecoder().decode(PolarErrorEnvelope.self, from: data).message
    }

    nonisolated private static func mask(_ key: String) -> String {
        let suffix = String(key.suffix(6))
        return key.count > 6 ? "••••-\(suffix)" : key
    }

    // MARK: Keychain

    private static func loadFromKeychain() -> StoredLicense? {
        if let current = loadFromKeychain(service: keychainService) {
            return current
        }
        if let legacy = loadFromKeychain(service: legacyKeychainService) {
            if (try? saveToKeychain(legacy)) != nil {
                deleteFromKeychain(service: legacyKeychainService)
            }
            return legacy
        }
        return nil
    }

    private static func loadFromKeychain(service: String) -> StoredLicense? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(StoredLicense.self, from: data)
    }

    private static func saveToKeychain(_ license: StoredLicense) throws {
        let data = try JSONEncoder().encode(license)
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
        ]
        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let updates: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
            ]
            let updateStatus = SecItemUpdate(baseQuery as CFDictionary, updates as CFDictionary)
            guard updateStatus == errSecSuccess else { throw LicenseError.keychain(updateStatus) }
        } else if status != errSecSuccess {
            throw LicenseError.keychain(status)
        }
    }

    private static func deleteFromKeychain() {
        deleteFromKeychain(service: keychainService)
        deleteFromKeychain(service: legacyKeychainService)
    }

    private static func deleteFromKeychain(service: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: keychainAccount,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
