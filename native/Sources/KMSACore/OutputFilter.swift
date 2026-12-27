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
        self.outputs = outputs
    }

    public func allows(_ uid: String) -> Bool {
        guard !uid.isEmpty else { return false }
        switch mode {
        case .all: return true
        case .only: return outputs[uid] != nil
        case .except: return outputs[uid] == nil
        }
    }
}
