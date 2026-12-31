import Foundation

public enum OutputFilterMode: String, Codable, CaseIterable {
    case all
    case only
    case except

    public var text: AppText {
        switch self {
        case .all: return .allExternalOutputs
        case .only: return .onlySelectedOutputs
        case .except: return .allExceptSelectedOutputs
        }
    }
}

/// Decides whether an external output UID may receive wake-ups.
/// `outputs` holds the UID/name pairs ticked in the panel, including disconnected devices.
public struct OutputFilter: Codable, Equatable {
    public var mode: OutputFilterMode
    public var outputs: [String: String]

    public init(mode: OutputFilterMode = .all, outputs: [String: String] = [:]) {
        self.mode = mode
        self.outputs = Self.normalizedOutputs(outputs)
    }

    private enum CodingKeys: String, CodingKey { case mode, outputs }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mode = try container.decode(OutputFilterMode.self, forKey: .mode)
        outputs = Self.normalizedOutputs(try container.decode([String: String].self, forKey: .outputs))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mode, forKey: .mode)
        try container.encode(Self.normalizedOutputs(outputs), forKey: .outputs)
    }

    /// Display audio UIDs gain a stream suffix (for example `_0C80D020`) after the
    /// device is re-enumerated on display sleep or reconnect. The part before that
    /// eight-hex-digit suffix is the stable base UID used for matching.
    public static func canonicalUID(_ uid: String) -> String {
        var value = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        while let cut = value.lastIndex(of: "_") {
            let suffix = value[value.index(after: cut)...]
            guard suffix.count == 8, suffix.allSatisfy({ $0.isHexDigit }) else { break }
            value = String(value[..<cut])
        }
        return value
    }

    static func normalizedOutputs(_ outputs: [String: String]) -> [String: String] {
        var normalized: [String: String] = [:]
        for (uid, name) in outputs.sorted(by: { $0.key < $1.key }) {
            let key = canonicalUID(uid)
            guard !key.isEmpty, normalized[key] == nil else { continue }
            normalized[key] = name
        }
        return normalized
    }

    public func normalized() -> OutputFilter {
        OutputFilter(mode: mode, outputs: outputs)
    }

    public func allows(_ uid: String) -> Bool {
        let candidate = Self.canonicalUID(uid)
        guard !candidate.isEmpty else { return false }
        let selected = Set(outputs.keys.map(Self.canonicalUID))
        switch mode {
        case .all: return true
        case .only: return selected.contains(candidate)
        case .except: return !selected.contains(candidate)
        }
    }
}
