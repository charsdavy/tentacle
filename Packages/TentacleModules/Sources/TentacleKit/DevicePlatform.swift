import Foundation
import os
#if os(macOS)
import Darwin
import IOKit
import SystemConfiguration
#elseif canImport(UIKit)
import Darwin
import UIKit
#endif

public enum DevicePlatform: String, Codable, Sendable {
    case macOS
    case iOS

    public static var current: DevicePlatform {
        #if os(macOS)
        return .macOS
        #else
        return .iOS
        #endif
    }

    private static let deviceNameCache = OSAllocatedUnfairLock<String?>(initialState: nil)
    private static let cachedModel: String = resolveLocalDeviceModel()

    /// Non-blocking display name for this device. Avoids `Host.current().localizedName` on macOS,
    /// which can stall the main thread on DNS/mDNS resolution.
    public static var localComputerName: String {
        #if os(macOS)
        if let name = SCDynamicStoreCopyComputerName(nil, nil) as String?,
           !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return name
        }
        let hostName = ProcessInfo.processInfo.hostName
        if !hostName.isEmpty && hostName != "localhost" {
            return hostName.hasSuffix(".local") ? String(hostName.dropLast(".local".count)) : hostName
        }
        return "Mac"
        #elseif canImport(UIKit)
        return ProcessInfo.processInfo.hostName
        #else
        return ProcessInfo.processInfo.hostName
        #endif
    }

    /// Human-readable hardware model name for the current device (e.g. `MacBook Pro (14-inch, Nov 2024)` or `iPhone 16 Pro`).
    /// Falls back to the raw hardware identifier (e.g. `Mac16,8` or `iPhone18,1`) when no marketing name is known.
    public static var localDeviceModel: String {
        cachedModel
    }

    /// Refreshes the thread-safe cached device name on iOS from `UIDevice.current.name`.
    @MainActor
    public static func refreshCachedDeviceName() {
        #if os(iOS) && canImport(UIKit)
        let name = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty {
            deviceNameCache.withLock { $0 = name }
        }
        #endif
    }

    /// Best-effort synchronous device name suitable for non-isolated callers (e.g. HTTP headers).
    public static var cachedDeviceName: String {
        #if os(macOS)
        return localComputerName
        #else
        if let cached = deviceNameCache.withLock({ $0 }), !cached.isEmpty {
            return cached
        }
        let fallback = localComputerName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !fallback.isEmpty && fallback != "localhost" {
            return fallback.hasSuffix(".local") ? String(fallback.dropLast(".local".count)) : fallback
        }
        return localDeviceModel
        #endif
    }

    /// Resolves the current device display name, hopping to `@MainActor` on iOS to read `UIDevice.current.name`.
    public static func currentDeviceName() async -> String {
        #if os(macOS)
        return localComputerName
        #elseif os(iOS) && canImport(UIKit)
        let name = await MainActor.run { UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines) }
        if !name.isEmpty {
            deviceNameCache.withLock { $0 = name }
            return name
        }
        return cachedDeviceName
        #else
        return localComputerName
        #endif
    }

    /// Encodes a UTF-8 string into pure ASCII RFC 3986 percent-encoded form for HTTP headers.
    public static func percentEncodedHeaderValue(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var out = String()
        out.reserveCapacity(trimmed.utf8.count)
        let hex: [UInt8] = Array("0123456789ABCDEF".utf8)
        for byte in trimmed.utf8 {
            let isUnreserved =
                (byte >= 0x41 && byte <= 0x5A) || // A-Z
                (byte >= 0x61 && byte <= 0x7A) || // a-z
                (byte >= 0x30 && byte <= 0x39) || // 0-9
                byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E // - . _ ~
            if isUnreserved {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out.append("%")
                out.append(Character(UnicodeScalar(hex[Int(byte >> 4)])))
                out.append(Character(UnicodeScalar(hex[Int(byte & 0x0F)])))
            }
        }
        return out
    }

    /// Maps an Apple hardware model identifier (such as `iPhone17,1` or `Mac15,6`) to a readable model name.
    /// Returns the trimmed raw identifier unchanged when no entry matches.
    public static func marketingModelName(for identifier: String) -> String {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return knownModelNames[trimmed] ?? trimmed
    }

    private static func resolveLocalDeviceModel() -> String {
        #if os(macOS)
        if let productName = readMacIOKitProductName(), !productName.isEmpty {
            return productName
        }
        if let hwModel = sysctlString("hw.model"), !hwModel.isEmpty {
            return marketingModelName(for: hwModel)
        }
        return "Mac"
        #elseif os(iOS)
        if let simulatorModel = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !simulatorModel.isEmpty {
            return marketingModelName(for: simulatorModel)
        }
        var systemInfo = utsname()
        uname(&systemInfo)
        let machine = withUnsafePointer(to: &systemInfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(_SYS_NAMELEN)) {
                String(cString: $0)
            }
        }
        let mapped = marketingModelName(for: machine)
        return mapped.isEmpty ? "iPhone" : mapped
        #else
        return "Unknown"
        #endif
    }

    #if os(macOS)
    private static func readMacIOKitProductName() -> String? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOPlatformDevice"), &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            defer { IOObjectRelease(service) }
            guard let raw = IORegistryEntryCreateCFProperty(
                service,
                "product-name" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() else {
                continue
            }
            if let data = raw as? Data {
                let cleaned = data.prefix(while: { $0 != 0 })
                if let text = String(data: cleaned, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                   !text.isEmpty {
                    return text
                }
            } else if let text = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !text.isEmpty {
                return text
            }
        }
        return nil
    }

    private static func sysctlString(_ name: String) -> String? {
        var size: Int = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    #endif

    private static let knownModelNames: [String: String] = [
        // iPhone
        "iPhone12,1": "iPhone 11",
        "iPhone12,3": "iPhone 11 Pro",
        "iPhone12,5": "iPhone 11 Pro Max",
        "iPhone12,8": "iPhone SE (2nd generation)",
        "iPhone13,1": "iPhone 12 mini",
        "iPhone13,2": "iPhone 12",
        "iPhone13,3": "iPhone 12 Pro",
        "iPhone13,4": "iPhone 12 Pro Max",
        "iPhone14,2": "iPhone 13 Pro",
        "iPhone14,3": "iPhone 13 Pro Max",
        "iPhone14,4": "iPhone 13 mini",
        "iPhone14,5": "iPhone 13",
        "iPhone14,6": "iPhone SE (3rd generation)",
        "iPhone14,7": "iPhone 14",
        "iPhone14,8": "iPhone 14 Plus",
        "iPhone15,2": "iPhone 14 Pro",
        "iPhone15,3": "iPhone 14 Pro Max",
        "iPhone15,4": "iPhone 15",
        "iPhone15,5": "iPhone 15 Plus",
        "iPhone16,1": "iPhone 15 Pro",
        "iPhone16,2": "iPhone 15 Pro Max",
        "iPhone17,1": "iPhone 16 Pro",
        "iPhone17,2": "iPhone 16 Pro Max",
        "iPhone17,3": "iPhone 16",
        "iPhone17,4": "iPhone 16 Plus",
        "iPhone17,5": "iPhone 16e",
        "iPhone18,1": "iPhone 17 Pro",
        "iPhone18,2": "iPhone 17 Pro Max",
        "iPhone18,3": "iPhone 17",
        "iPhone18,4": "iPhone Air",
        "iPhone18,5": "iPhone 17e",
        // iPad
        "iPad13,1": "iPad Air (4th generation)",
        "iPad13,2": "iPad Air (4th generation)",
        "iPad13,4": "iPad Pro 11-inch (3rd generation)",
        "iPad13,5": "iPad Pro 11-inch (3rd generation)",
        "iPad13,6": "iPad Pro 11-inch (3rd generation)",
        "iPad13,7": "iPad Pro 11-inch (3rd generation)",
        "iPad13,8": "iPad Pro 12.9-inch (5th generation)",
        "iPad13,9": "iPad Pro 12.9-inch (5th generation)",
        "iPad13,10": "iPad Pro 12.9-inch (5th generation)",
        "iPad13,11": "iPad Pro 12.9-inch (5th generation)",
        "iPad13,16": "iPad Air (5th generation)",
        "iPad13,17": "iPad Air (5th generation)",
        "iPad13,18": "iPad (10th generation)",
        "iPad13,19": "iPad (10th generation)",
        "iPad14,1": "iPad mini (6th generation)",
        "iPad14,2": "iPad mini (6th generation)",
        "iPad14,3": "iPad Pro 11-inch (4th generation)",
        "iPad14,4": "iPad Pro 11-inch (4th generation)",
        "iPad14,5": "iPad Pro 12.9-inch (6th generation)",
        "iPad14,6": "iPad Pro 12.9-inch (6th generation)",
        "iPad14,8": "iPad Air 11-inch (M2)",
        "iPad14,9": "iPad Air 11-inch (M2)",
        "iPad14,10": "iPad Air 13-inch (M2)",
        "iPad14,11": "iPad Air 13-inch (M2)",
        "iPad15,3": "iPad Air 11-inch (M3)",
        "iPad15,4": "iPad Air 11-inch (M3)",
        "iPad15,5": "iPad Air 13-inch (M3)",
        "iPad15,6": "iPad Air 13-inch (M3)",
        "iPad15,7": "iPad (A16)",
        "iPad15,8": "iPad (A16)",
        "iPad16,1": "iPad mini (A17 Pro)",
        "iPad16,2": "iPad mini (A17 Pro)",
        "iPad16,3": "iPad Pro 11-inch (M4)",
        "iPad16,4": "iPad Pro 11-inch (M4)",
        "iPad16,5": "iPad Pro 13-inch (M4)",
        "iPad16,6": "iPad Pro 13-inch (M4)",
        "iPad17,1": "iPad Pro 11-inch (M5)",
        "iPad17,2": "iPad Pro 11-inch (M5)",
        "iPad17,3": "iPad Pro 13-inch (M5)",
        "iPad17,4": "iPad Pro 13-inch (M5)",
        // Mac fallbacks (IOKit product-name is preferred on Apple Silicon)
        "MacBookAir10,1": "MacBook Air (M1, 2020)",
        "MacBookPro16,1": "MacBook Pro (16-inch, 2019)",
        "MacBookPro16,2": "MacBook Pro (13-inch, 2020)",
        "MacBookPro17,1": "MacBook Pro (13-inch, M1, 2020)",
        "MacBookPro18,1": "MacBook Pro (16-inch, 2021)",
        "MacBookPro18,2": "MacBook Pro (16-inch, 2021)",
        "MacBookPro18,3": "MacBook Pro (14-inch, 2021)",
        "MacBookPro18,4": "MacBook Pro (14-inch, 2021)",
        "Macmini9,1": "Mac mini (M1, 2020)",
        "iMac21,1": "iMac (24-inch, M1, 2021)",
        "iMac21,2": "iMac (24-inch, M1, 2021)",
        "Mac13,1": "Mac Studio (2022)",
        "Mac13,2": "Mac Studio (2022)",
        "Mac14,2": "MacBook Air (M2, 2022)",
        "Mac14,3": "Mac mini (2023)",
        "Mac14,5": "MacBook Pro (14-inch, 2023)",
        "Mac14,6": "MacBook Pro (16-inch, 2023)",
        "Mac14,7": "MacBook Pro (13-inch, M2, 2022)",
        "Mac14,9": "MacBook Pro (14-inch, 2023)",
        "Mac14,10": "MacBook Pro (16-inch, 2023)",
        "Mac14,12": "Mac mini (2023)",
        "Mac14,13": "Mac Studio (2023)",
        "Mac14,14": "Mac Studio (2023)",
        "Mac14,15": "MacBook Air (15-inch, M2, 2023)",
        "Mac15,3": "MacBook Pro (14-inch, Nov 2023)",
        "Mac15,4": "iMac (24-inch, 2023)",
        "Mac15,5": "iMac (24-inch, 2023)",
        "Mac15,6": "MacBook Pro (14-inch, Nov 2023)",
        "Mac15,7": "MacBook Pro (16-inch, Nov 2023)",
        "Mac15,8": "MacBook Pro (14-inch, Nov 2023)",
        "Mac15,9": "MacBook Pro (16-inch, Nov 2023)",
        "Mac15,10": "MacBook Pro (14-inch, Nov 2023)",
        "Mac15,11": "MacBook Pro (16-inch, Nov 2023)",
        "Mac15,12": "MacBook Air (13-inch, M3, 2024)",
        "Mac15,13": "MacBook Air (15-inch, M3, 2024)",
        "Mac15,14": "Mac Studio (2025)",
        "Mac16,1": "MacBook Pro (14-inch, Nov 2024)",
        "Mac16,2": "iMac (24-inch, 2024)",
        "Mac16,3": "iMac (24-inch, 2024)",
        "Mac16,5": "MacBook Pro (16-inch, Nov 2024)",
        "Mac16,6": "MacBook Pro (14-inch, Nov 2024)",
        "Mac16,7": "MacBook Pro (16-inch, Nov 2024)",
        "Mac16,8": "MacBook Pro (14-inch, Nov 2024)",
        "Mac16,9": "Mac Studio (2025)",
        "Mac16,10": "Mac mini (2024)",
        "Mac16,11": "Mac mini (2024)",
        "Mac16,12": "MacBook Air (13-inch, M4, 2025)",
        "Mac16,13": "MacBook Air (15-inch, M4, 2025)"
    ]
}
