import Foundation

/// Rules for names that cross between the device and the Mac.
public enum FileName {
    public static let maxLocalBytes = 255
    /// Fits both MTP's 254-character strings and Android's 255-byte file names.
    public static let maxDeviceBytes = 254

    /// Makes a device name safe to show and to use as one Mac path component.
    public static func sanitized(_ raw: String) -> String {
        let scalars = raw.unicodeScalars
            .filter { !isInvisible($0) }
            .map { $0 == "/" || $0 == ":" ? "_" : $0 }
        let name = truncated(String(String.UnicodeScalarView(scalars)), toBytes: maxLocalBytes)
        return name.isEmpty || name == "." || name == ".." ? "Untitled" : name
    }

    /// Why `name` can't be created on the device, or nil if it's fine.
    public static func deviceNameProblem(_ name: String) -> String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "The name can’t be empty." }
        if name.utf8.count > maxDeviceBytes {
            return "“\(name.prefix(40))…” is too long for the device."
        }
        if sanitized(name) != name {
            return "“\(name)” can’t be used: names can’t be “.” or “..” or contain “/”, “:” or invisible characters."
        }
        return nil
    }

    /// Names that APFS and Android storage treat as the same file map to the same key.
    public static func matchKey(_ name: String) -> String {
        name.decomposedStringWithCanonicalMapping.lowercased()
    }

    /// Finder-style "name 2.ext" that is free and fits in `limit` UTF-8 bytes.
    public static func unique(_ name: String, isFolder: Bool = false, limit: Int = maxLocalBytes,
                              isTaken: (String) -> Bool) -> String {
        guard isTaken(name) else { return name }
        let (stem, ext) = isFolder ? (name, nil) : split(name)
        for n in 2... {
            let suffix = " \(n)" + (ext.map { ".\($0)" } ?? "")
            let candidate = prefix(stem, bytes: limit - suffix.utf8.count) + suffix
            if !isTaken(candidate) { return candidate }
        }
        fatalError("unreachable")
    }

    static func truncated(_ name: String, toBytes limit: Int) -> String {
        guard name.utf8.count > limit else { return name }
        let (stem, ext) = split(name)
        if let ext {
            let short = prefix(stem, bytes: limit - ext.utf8.count - 1)
            if !short.isEmpty { return short + "." + ext }
        }
        return prefix(name, bytes: limit)
    }

    /// An extension longer than 16 bytes is treated as part of the name.
    private static func split(_ name: String) -> (stem: String, ext: String?) {
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty, ext.utf8.count <= 16 else { return (name, nil) }
        return ((name as NSString).deletingPathExtension, ext)
    }

    private static func prefix(_ text: String, bytes limit: Int) -> String {
        var used = 0
        var kept = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            used += UTF8.width(scalar)
            if used > limit { break }
            kept.append(scalar)
        }
        return String(kept)
    }

    /// Control, format and other default-ignorable characters, except the joiner and variation selectors emoji need.
    private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.value == 0x200D || scalar.properties.isVariationSelector { return false }
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: return true
        default: return scalar.properties.isDefaultIgnorableCodePoint
        }
    }
}
