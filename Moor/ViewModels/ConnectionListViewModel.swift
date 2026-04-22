import Foundation
import Combine
import MoorCore

@MainActor
final class ConnectionListViewModel: ObservableObject {
    @Published var connections: [ServerConnection] = []
    @Published var addConnectionRequested: Bool = false

    private let manager: ConnectionManager

    init(manager: ConnectionManager = InMemoryConnectionManager()) {
        self.manager = manager
    }

    func refresh() async {
        connections = await manager.list()
    }
}
