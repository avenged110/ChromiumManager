// MARK: - Crypto.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only

import CommonCrypto
import CryptoKit
import Foundation
import IOKit
import Security

struct ManagerError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

func sha256Hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

/// Chromium's macOS OSCrypt ("v10"): AES-128-CBC, key = PBKDF2-SHA1(Keychain password, "saltysalt", 1003).
struct OSCrypt: Equatable {
    let password: String
    private let key: Data

    init(password: String) {
        self.password = password
        var key = Data(count: kCCKeySizeAES128)
        let salt = Array("saltysalt".utf8)
        _ = key.withUnsafeMutableBytes { k in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password, password.utf8.count,
                                 salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003,
                                 k.bindMemory(to: UInt8.self).baseAddress, kCCKeySizeAES128)
        }
        self.key = key
    }

    static func == (a: OSCrypt, b: OSCrypt) -> Bool { a.password == b.password }

    private static let prefix = Data("v10".utf8)
    private static let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)

    static func isEncrypted(_ blob: Data) -> Bool { blob.starts(with: prefix) }

    func decrypt(_ blob: Data) -> Data? {
        guard OSCrypt.isEncrypted(blob) else { return nil }
        // CommonCrypto does not reject bad PKCS#7 padding (a wrong key "decrypts" to garbage
        // without error), so decrypt unpadded and check the padding strictly here.
        let body = blob.dropFirst(3)
        guard !body.isEmpty, body.count % kCCBlockSizeAES128 == 0,
              let padded = crypt(CCOperation(kCCDecrypt), body, padding: false),
              let n = padded.last, (1...kCCBlockSizeAES128).contains(Int(n)), padded.count >= Int(n),
              padded.suffix(Int(n)).allSatisfy({ $0 == n }) else { return nil }
        return padded.dropLast(Int(n))
    }

    func encrypt(_ plaintext: Data) -> Data {
        // Encryption with a valid key and IV cannot fail; a nil here is a programming error.
        OSCrypt.prefix + crypt(CCOperation(kCCEncrypt), plaintext, padding: true)!
    }

    private func crypt(_ op: CCOperation, _ input: Data, padding: Bool) -> Data? {
        var out = Data(count: input.count + kCCBlockSizeAES128)
        var moved = 0
        let outCapacity = out.count
        let status = out.withUnsafeMutableBytes { o in
            input.withUnsafeBytes { i in
                key.withUnsafeBytes { k in
                    OSCrypt.iv.withUnsafeBytes { v in
                        CCCrypt(op, CCAlgorithm(kCCAlgorithmAES), CCOptions(padding ? kCCOptionPKCS7Padding : 0),
                                k.baseAddress, key.count, v.baseAddress,
                                i.baseAddress, input.count, o.baseAddress, outCapacity, &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return out.prefix(moved)
    }

    /// Re-encrypts an OSCrypt blob from `old` to `new`. Blobs that are not OSCrypt, or that
    /// were already undecryptable in the source profile, are returned untouched.
    static func reencrypt(_ blob: Data, from old: OSCrypt, to new: OSCrypt) -> Data {
        guard old != new, let plain = old.decrypt(blob) else { return blob }
        return new.encrypt(plain)
    }
}

/// The "Chromium Safe Storage" Keychain item that holds the OSCrypt password.
enum SafeStorage {
    static let service = "Chromium Safe Storage"
    static let account = "Chromium"
    /// Chromium's --use-mock-keychain password, used only for testing against throwaway profiles.
    static let mockPassword = "mock_password"

    static func read() throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data, let s = String(data: data, encoding: .utf8) else {
            throw ManagerError("Cannot read the \"\(service)\" Keychain item (\(SecCopyErrorMessageString(status, nil) as String? ?? "status \(status)"))")
        }
        return s
    }

    static func create(password: String) throws {
        let attrs: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(password.utf8),
        ]
        let status = SecItemAdd(attrs as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw ManagerError("Cannot create the \"\(service)\" Keychain item (status \(status))")
        }
    }
}

/// Reproduces Chromium's tracked-preference protection so restored startup and search settings
/// are accepted instead of being reset as "tampered".
/// MAC = HMAC-SHA256(key: "", deviceID + path + value), encrypted hash = OSCrypt(SHA256(path + value)),
/// super MAC = HMAC over the whole sorted `protection.macs` dictionary.
struct PrefSigner {
    let deviceID: String
    let crypt: OSCrypt

    static func machineDeviceID() throws -> String {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        defer { IOObjectRelease(service) }
        guard service != 0,
              let uuid = IORegistryEntryCreateCFProperty(service, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String else {
            throw ManagerError("Cannot read this Mac's hardware UUID")
        }
        return uuid
    }

    /// Chromium hashes dictionaries with empty child dictionaries and lists removed (recursively).
    static func hashString(_ value: JSON?) -> String {
        guard let value else { return "" }
        func strip(_ v: JSON) -> JSON {
            guard case .object(let pairs) = v else { return v }
            return .object(pairs.compactMap { k, child in
                let s = strip(child)
                if case .object(let p) = s, p.isEmpty { return nil }
                if case .array(let a) = s, a.isEmpty { return nil }
                return (k, s)
            })
        }
        return strip(value).serialized(sortKeys: true)
    }

    func mac(path: String, value: JSON?) -> String {
        let message = Data((deviceID + path + PrefSigner.hashString(value)).utf8)
        let code = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: Data()))
        return code.map { String(format: "%02X", $0) }.joined()
    }

    func encryptedHash(path: String, value: JSON?) -> String {
        let digest = Data(SHA256.hash(data: Data((path + PrefSigner.hashString(value)).utf8)))
        return crypt.encrypt(digest).base64EncodedString()
    }

    /// Sets (or removes, when `value` is nil) a tracked pref in a Secure Preferences document
    /// and writes its MAC and encrypted hash. Call `seal` afterwards.
    func set(_ path: String, _ value: JSON?, in prefs: inout JSON) throws {
        try prefs.set(path, value)
        try prefs.set("protection.macs." + path, .string(mac(path: path, value: value)))
        try prefs.set("protection.macs." + path + "_encrypted_hash", .string(encryptedHash(path: path, value: value)))
    }

    func seal(_ prefs: inout JSON) throws {
        let macs = prefs.value(at: "protection.macs") ?? .object([])
        let message = Data((deviceID + macs.serialized(sortKeys: true)).utf8)
        let code = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: Data()))
        try prefs.set("protection.super_mac", .string(code.map { String(format: "%02X", $0) }.joined()))
    }

    func verify(_ path: String, in prefs: JSON) -> Bool {
        guard let stored = prefs.value(at: "protection.macs." + path)?.stringValue else { return false }
        return stored == mac(path: path, value: prefs.value(at: path))
    }
}
