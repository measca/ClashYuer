import AppKit
import Foundation

/// Resolves the ClashYuerKit resource bundle reliably across packaged `.app` bundles
/// (`Contents/Resources/`), SwiftPM CLI builds, and `swift test`.
public enum AppResources {
    public static let bundle: Bundle = {
        let name = "ClashYuer_ClashYuerKit.bundle"
        let candidates: [URL?] = [
            Bundle.main.resourceURL?.appendingPathComponent(name),
            Bundle.main.bundleURL.appendingPathComponent(name),
            Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent(name),
        ]
        for case let url? in candidates {
            if let bundle = Bundle(url: url) {
                return bundle
            }
        }
        return Bundle.module
    }()
}

/// Lightweight runtime localization reading directly from cached zh-Hans / en Localizable.strings bundles.
public enum L10n {
    private static let cachedBundles: [AppLanguage: Bundle] = {
        var map: [AppLanguage: Bundle] = [:]
        for lang in AppLanguage.allCases {
            for candidate in [lang.rawValue, lang.rawValue.lowercased()] {
                if let path = AppResources.bundle.path(forResource: candidate, ofType: "lproj"),
                    let bundle = Bundle(path: path)
                {
                    map[lang] = bundle
                    break
                }
            }
        }
        return map
    }()

    public static func text(_ key: String, language: AppLanguage, fallback: String? = nil) -> String {
        if let bundle = cachedBundles[language] {
            let value = bundle.localizedString(forKey: key, value: "\u{0}", table: "Localizable")
            if value != "\u{0}" { return value }
        }
        return fallback ?? key
    }

    public static func image(named name: String) -> NSImage? {
        if let cached = AppResources.bundle.image(forResource: name) {
            return cached
        }
        if let url = AppResources.bundle.url(forResource: name, withExtension: "png") {
            return NSImage(contentsOf: url)
        }
        return nil
    }

    public static func formatRate(_ bytesPerSec: Int64) -> String {
        formatBytes(bytesPerSec) + "/s"
    }

    /// Compact rate format tailored for the narrow menu-bar status item (e.g. `0 B/s`, `12.4 K/s`, `98.7 M/s`).
    public static func formatCompactRate(_ bytesPerSec: Int64) -> String {
        let v = Double(max(0, bytesPerSec))
        if v < 1024 { return "\(Int(v)) B/s" }
        let kb = v / 1024
        if kb < 1024 {
            return kb < 100 ? String(format: "%.1f K/s", kb) : String(format: "%.0f K/s", kb)
        }
        let mb = kb / 1024
        if mb < 1024 {
            return mb < 100 ? String(format: "%.1f M/s", mb) : String(format: "%.0f M/s", mb)
        }
        let gb = mb / 1024
        return String(format: "%.1f G/s", gb)
    }

    public static func formatBytes(_ bytes: Int64) -> String {
        let v = Double(max(0, bytes))
        if v < 1024 { return "\(Int(v)) B" }
        if v < 1024 * 1024 { return String(format: "%.1f KB", v / 1024) }
        if v < 1024 * 1024 * 1024 { return String(format: "%.1f MB", v / (1024 * 1024)) }
        let gb = v / (1024 * 1024 * 1024)
        if gb < 1024 { return String(format: "%.2f GB", gb) }
        return String(format: "%.2f TB", gb / 1024)
    }
}
