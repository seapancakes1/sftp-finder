import Foundation
import MoorCore

/// Recognizes `.mrpack` drops on a connection and turns them into an
/// `installModpack` drop action. Only claims drops of a single file
/// with a `.mrpack` extension — plain zips and folders are out of M3
/// scope.
struct ModpackDropHandler {
    func canHandle(fileURLs: [URL]) -> Bool {
        guard fileURLs.count == 1 else { return false }
        let url = fileURLs[0]
        return url.pathExtension.lowercased() == "mrpack"
    }

    func resolve(fileURLs: [URL], connection: ServerConnection) -> ConnectionDropAction? {
        guard canHandle(fileURLs: fileURLs), let url = fileURLs.first else { return nil }
        return ConnectionDropAction(kind: .installModpack(fileURL: url, connectionID: connection.id))
    }
}
