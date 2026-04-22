import Foundation

public enum ConnectionStatus: Equatable, Sendable {
    case disconnected
    case connecting
    case connected(since: Date)
    case failed(message: String)

    public var isActive: Bool {
        switch self {
        case .connected: return true
        case .connecting, .disconnected, .failed: return false
        }
    }
}
