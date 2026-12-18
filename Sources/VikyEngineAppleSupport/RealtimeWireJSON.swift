import Foundation
import VikyEngineCore

package enum RealtimeWire {
    package static func frame(
        type: String,
        eventID: String,
        fields: [String: WireJSON] = [:],
        module: ModuleKind
    ) throws(EngineFailure) -> RealtimeFrame {
        var object = fields
        object["event_id"] = .string(eventID)
        object["type"] = .string(type)
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return .text(String(decoding: try encoder.encode(WireJSON.object(object)), as: UTF8.self))
        } catch {
            throw EngineFailure(
                module: module,
                kind: .recoverable,
                code: "\(module.rawValue)-wire-encoding-failed",
                message: "could not encode outbound \(type) event")
        }
    }
}

package enum WireJSON: Encodable, Sendable, Equatable {
    case number(Double)
    case string(String)
    case object([String: WireJSON])

    package func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}
