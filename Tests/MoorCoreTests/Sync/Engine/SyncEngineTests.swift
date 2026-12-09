import XCTest
@testable import MoorCore

final class SyncEngineTests: XCTestCase {
    private var fs: FakeRemoteFS!
    private var signaler: RecordingSignaler!
    private var clock: TestClock!
    private var server: SyncServer!
    private var engine: SyncEngine!

    override func setUp() async throws {
        fs = FakeRemoteFS()
        signaler = RecordingSignaler()
        clock = TestClock()
        fs.mkdir("/srv")
        fs.mkdir("/srv/mods")
        fs.write("/srv/server.properties", "motd=hi")
        fs.write("/srv/mods/a.jar", "AAAA")
        server = .test("Survival", root: "/srv")
        engine = try makeEngine(domain: .umbrella)
        try await engine.configure(servers: [server], fileSystems: [server.id: fs])
        // The first configure lifts any backoff (one errorsResolved signal,
        // sent from a task); let it land so tests count from a settled state.
        for _ in 0..<100 where signaler.errorResolvedSignals == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func makeEngine(domain: SyncDomainKind, hooks: SyncEngineHooks = SyncEngineHooks()) throws -> SyncEngine {
        let clock = self.clock!
        return SyncEngine(domain: domain, store: try MetadataStore(url: nil), signaler: signaler,
                          hooks: hooks, clock: { clock.now })
    }

    private func child(_ name: String, in items: [SyncItem]) throws -> SyncItem {
        try XCTUnwrap(items.first { $0.filename == name }, "no \(name) in \(items.map(\.filename))")
    }

    private func drain(from anchor: Data) async throws -> SyncEngine.ChangeSet {
        try await engine.changes(since: anchor, limit: 1000)
    }

    // MARK: - Shape

    func test_umbrellaRootListsServerFolders() async throws {
        let items = try await engine.enumerateContainer(.root)
        XCTAssertEqual(items.map(\.filename), ["Survival"])
        XCTAssertEqual(items.first?.id, .server(server.id))
        XCTAssertEqual(items.first?.parentID, .root)
        XCTAssertEqual(items.first?.kind, .serverFolder)
        XCTAssertFalse(items.first?.capabilities.contains(.delete) ?? true)
    }

    func test_serverFolderListsRemoteChildren() async throws {
        let items = try await engine.enumerateContainer(.server(server.id))
        XCTAssertEqual(items.map(\.filename).sorted(), ["mods", "server.properties"])
        for item in items {
            XCTAssertEqual(item.parentID, .server(server.id))
            guard case .row = item.id else { return XCTFail("expected row id, got \(item.id)") }
        }
        let mods = try child("mods", in: items)
        let jars = try await engine.enumerateContainer(mods.id)
        XCTAssertEqual(jars.map(\.filename), ["a.jar"])
        XCTAssertEqual(jars.first?.parentID, mods.id)
        XCTAssertEqual(jars.first?.size, 4)
    }

    func test_singleDomainRootIsServerRoot() async throws {
        let single = try makeEngine(domain: .single(serverID: server.id))
        let other = SyncServer.test("Other")
        try await single.configure(servers: [server, other], fileSystems: [server.id: fs, other.id: fs])
        let items = try await single.enumerateContainer(.root)
        XCTAssertEqual(items.map(\.filename).sorted(), ["mods", "server.properties"])
        XCTAssertTrue(items.allSatisfy { $0.parentID == .root })
        let root = try await single.item(for: .root)
        XCTAssertEqual(root.kind, .root)
        XCTAssertTrue(root.capabilities.contains(.addSubItems))
    }

    func test_folderNamesAreSanitizedAndUnique() {
        let a = SyncServer.test("Box/One")
        let b = SyncServer.test("box-one")
        let c = SyncServer.test("  ")
        let d = SyncServer.test(".hidden")
        let names = SyncEngine.folderNames(for: [a, b, c, d])
        XCTAssertEqual(Set(names.values).count, 4)
        XCTAssertEqual(names[c.id], "Server")
        XCTAssertEqual(names[d.id], "hidden")
        let pair = Set([names[a.id], names[b.id]].compactMap { $0?.lowercased() })
        XCTAssertEqual(pair, ["box-one", "box-one (2)"], "\(names)")
    }

    // MARK: - Remote changes reach the working set

    func test_remoteAddModifyDeleteFlowThroughJournal() async throws {
        let rootItems = try await engine.enumerateContainer(.server(server.id))
        let mods = try child("mods", in: rootItems)
        let jars = try await engine.enumerateContainer(mods.id)
        let jar = try child("a.jar", in: jars)
        let anchor = try await engine.currentAnchor()

        fs.write("/srv/mods/b.jar", "BB")
        fs.write("/srv/mods/a.jar", "AAAAAAAA")
        fs.delete("/srv/server.properties")

        guard case .row(let modsRow) = mods.id else { return XCTFail() }
        let changedMods = try await engine.scanDirectory(modsRow)
        XCTAssertTrue(changedMods)
        try await engine.refresh([.server(server.id)])

        let changes = try await drain(from: anchor)
        let updatedNames = Set(changes.updated.map(\.filename))
        XCTAssertTrue(updatedNames.contains("b.jar"))
        XCTAssertTrue(updatedNames.contains("a.jar"))
        let newJar = try child("a.jar", in: changes.updated)
        XCTAssertEqual(newJar.id, jar.id, "identity must survive a content change")
        XCTAssertNotEqual(newJar.contentVersion, jar.contentVersion)
        let props = try child("server.properties", in: rootItems)
        XCTAssertEqual(changes.deleted, [props.id])
        XCTAssertFalse(changes.moreComing)

        // Nothing new: an immediate rescan finds no changes.
        let again = try await engine.scanDirectory(modsRow)
        XCTAssertFalse(again)
        let quiet = try await drain(from: changes.anchor)
        XCTAssertTrue(quiet.updated.isEmpty && quiet.deleted.isEmpty)
    }

    func test_signalIsCoalescedAfterChanges() async throws {
        _ = try await engine.enumerateContainer(.server(server.id))
        let before = signaler.workingSetSignals
        fs.write("/srv/new1.txt", "1")
        try await engine.refresh([.server(server.id)])
        fs.write("/srv/new2.txt", "2")
        try await engine.refresh([.server(server.id)])
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(signaler.workingSetSignals, before + 1)
    }

    func test_workingSetEnumerationPagesThroughEverything() async throws {
        let rootItems = try await engine.enumerateContainer(.server(server.id))
        _ = try await engine.enumerateContainer(try child("mods", in: rootItems).id)
        var all: [SyncItem] = []
        var cursor: Int64?
        var pages = 0
        repeat {
            let page = try await engine.workingSetPage(after: cursor, limit: 1)
            all += page.items
            cursor = page.nextCursor
            pages += 1
        } while cursor != nil && pages < 20
        XCTAssertEqual(Set(all.map(\.filename)), ["Survival", "mods", "server.properties", "a.jar"])
        XCTAssertEqual(all.filter { $0.id == .server(server.id) }.count, 1)
    }

    func test_garbageAnchorExpires() async throws {
        do {
            _ = try await engine.changes(since: Data([1, 2, 3]), limit: 10)
            XCTFail("expected expiry")
        } catch let error as SyncError {
            XCTAssertEqual(error, .syncAnchorExpired)
        }
        let otherStore = try MetadataStore(url: nil)
        let foreign = try otherStore.currentAnchor().encoded
        do {
            _ = try await engine.changes(since: foreign, limit: 10)
            XCTFail("expected expiry")
        } catch let error as SyncError {
            XCTAssertEqual(error, .syncAnchorExpired)
        }
    }

    // MARK: - Local changes reach the server, without echo

    func test_createFileUploadsAndDoesNotEcho() async throws {
        _ = try await engine.enumerateContainer(.server(server.id))
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("hello".utf8).write(to: local)
        let created = try await engine.createItem(
            .init(parentID: .server(server.id), filename: "notes.txt", kind: .file, contents: local, mayAlreadyExist: false),
            progress: nil).item
        XCTAssertEqual(fs.text("/srv/notes.txt"), "hello")
        XCTAssertEqual(created.parentID, .server(server.id))
        XCTAssertEqual(created.size, 5)

        let anchor = try await engine.currentAnchor()
        try await engine.refresh([.server(server.id)])
        let changes = try await drain(from: anchor)
        XCTAssertTrue(changes.updated.isEmpty, "own upload echoed back: \(changes.updated.map(\.filename))")
        let fetched = try await engine.item(for: created.id)
        XCTAssertEqual(fetched.contentVersion, created.contentVersion)
    }

    func test_createDirectoryAdoptsExisting() async throws {
        _ = try await engine.enumerateContainer(.server(server.id))
        fs.mkdir("/srv/world")
        let created = try await engine.createItem(
            .init(parentID: .server(server.id), filename: "world", kind: .directory, contents: nil, mayAlreadyExist: false),
            progress: nil).item
        XCTAssertEqual(created.kind, .directory)
        XCTAssertTrue(fs.exists("/srv/world"))
    }

    func test_createFileCollisionUnlessReimport() async throws {
        _ = try await engine.enumerateContainer(.server(server.id))
        fs.write("/srv/clash.txt", "server copy")
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("local".utf8).write(to: local)
        do {
            _ = try await engine.createItem(
                .init(parentID: .server(server.id), filename: "clash.txt", kind: .file, contents: local, mayAlreadyExist: false),
                progress: nil)
            XCTFail("expected collision")
        } catch let error as SyncError {
            XCTAssertEqual(error, .filenameCollision)
        }
        XCTAssertEqual(fs.text("/srv/clash.txt"), "server copy")

        // A reimport with different bytes and no date to go by: keep both.
        let adopted = try await engine.createItem(
            .init(parentID: .server(server.id), filename: "clash.txt", kind: .file, contents: local, mayAlreadyExist: true),
            progress: nil)
        XCTAssertEqual(adopted.item.filename, "clash.txt")
        XCTAssertTrue(adopted.shouldFetchContent, "the local copy must be replaced by the server's")
        XCTAssertEqual(fs.text("/srv/clash.txt"), "server copy", "reimport must not overwrite")
        let conflicts = fs.childNames("/srv").filter { $0.hasPrefix("clash (conflict ") }
        XCTAssertEqual(conflicts.count, 1, "\(fs.childNames("/srv"))")
        XCTAssertEqual(conflicts.first.flatMap { fs.text("/srv/\($0)") }, "local")
    }

    func test_reimportOfIdenticalFileAdoptsIt() async throws {
        _ = try await engine.enumerateContainer(.server(server.id))
        let adopted = try await engine.createItem(
            .init(parentID: .server(server.id), filename: "server.properties", kind: .file,
                  contents: try tempFile("motd=hi"), mayAlreadyExist: true),
            progress: nil)
        XCTAssertFalse(adopted.shouldFetchContent)
        XCTAssertEqual(fs.childNames("/srv"), ["mods", "server.properties"])
    }

    func test_reimportOfOlderLocalCopyRefreshesWithoutConflict() async throws {
        _ = try await engine.enumerateContainer(.server(server.id))
        let adopted = try await engine.createItem(
            .init(parentID: .server(server.id), filename: "server.properties", kind: .file,
                  contents: try tempFile("motd=old"), mayAlreadyExist: true,
                  contentModificationDate: Date(timeIntervalSince1970: 1_000)),
            progress: nil)
        XCTAssertTrue(adopted.shouldFetchContent)
        XCTAssertEqual(fs.childNames("/srv"), ["mods", "server.properties"], "a stale copy is not a conflict")
        XCTAssertEqual(fs.text("/srv/server.properties"), "motd=hi")
    }

    func test_finderJunkAndUmbrellaRootAreExcluded() async throws {
        for (parent, name) in [(SyncItemID.server(server.id), ".DS_Store"), (.server(server.id), "._a.jar"), (.root, "stray.txt")] {
            do {
                _ = try await engine.createItem(
                    .init(parentID: parent, filename: name, kind: .file, contents: nil, mayAlreadyExist: false), progress: nil)
                XCTFail("\(name) should be excluded")
            } catch let error as SyncError {
                XCTAssertEqual(error, .excludedFromSync)
            }
        }
        XCTAssertFalse(fs.exists("/srv/.DS_Store"))
    }

    func test_renameKeepsIdentityAndDoesNotEcho() async throws {
        let rootItems = try await engine.enumerateContainer(.server(server.id))
        let props = try child("server.properties", in: rootItems)
        let mods = try child("mods", in: rootItems)
        _ = try await engine.enumerateContainer(mods.id)
        let result = try await engine.modifyItem(
            .init(id: props.id, baseContentVersion: props.contentVersion, newParentID: mods.id,
                  newFilename: "old.properties", contents: nil),
            progress: nil)
        XCTAssertEqual(result.item.id, props.id)
        XCTAssertEqual(result.item.parentID, mods.id)
        XCTAssertEqual(result.item.filename, "old.properties")
        XCTAssertTrue(fs.exists("/srv/mods/old.properties"))
        XCTAssertFalse(fs.exists("/srv/server.properties"))

        let anchor = try await engine.currentAnchor()
        try await engine.refresh([.server(server.id), mods.id])
        let changes = try await drain(from: anchor)
        XCTAssertTrue(changes.updated.isEmpty && changes.deleted.isEmpty)
    }

    func test_moveBetweenServersIsUndoneAndExplained() async throws {
        let log = LockedBox(IssueLog())
        let hooks = SyncEngineHooks(
            issue: { issue in log.mutate { $0.issues.append(issue) } },
            issueResolved: { _, path in log.mutate { $0.resolved.append(path) } })
        engine = try makeEngine(domain: .umbrella, hooks: hooks)
        let otherFS = FakeRemoteFS()
        let other = SyncServer.test("Creative")
        try await engine.configure(servers: [server, other], fileSystems: [server.id: fs, other.id: otherFS])
        let props = try child("server.properties", in: try await engine.enumerateContainer(.server(server.id)))
        _ = try await engine.enumerateContainer(.server(other.id))

        let result = try await engine.modifyItem(
            .init(id: props.id, baseContentVersion: props.contentVersion, newParentID: .server(other.id),
                  newFilename: nil, contents: nil),
            progress: nil)
        XCTAssertEqual(result.item.parentID, .server(server.id), "returning the old parent makes the system undo the move")
        XCTAssertTrue(fs.exists("/srv/server.properties"))
        XCTAssertEqual(otherFS.childNames("/"), [])
        XCTAssertEqual(log.value.issues.map(\.kind), [.rename])
        XCTAssertEqual(log.value.resolved, [], "the explanation must stay visible")
    }

    func test_renameOntoExistingNameIsCollision() async throws {
        let rootItems = try await engine.enumerateContainer(.server(server.id))
        let props = try child("server.properties", in: rootItems)
        do {
            _ = try await engine.modifyItem(
                .init(id: props.id, baseContentVersion: nil, newParentID: nil, newFilename: "mods", contents: nil),
                progress: nil)
            XCTFail("expected collision")
        } catch let error as SyncError {
            XCTAssertEqual(error, .filenameCollision)
        }
        XCTAssertEqual(fs.text("/srv/server.properties"), "motd=hi")
    }

    func test_editUploadsContent() async throws {
        let rootItems = try await engine.enumerateContainer(.server(server.id))
        let props = try child("server.properties", in: rootItems)
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("motd=edited".utf8).write(to: local)
        let result = try await engine.modifyItem(
            .init(id: props.id, baseContentVersion: props.contentVersion, newParentID: nil, newFilename: nil, contents: local),
            progress: nil)
        XCTAssertFalse(result.shouldFetchContent)
        XCTAssertEqual(fs.text("/srv/server.properties"), "motd=edited")
        XCTAssertNotEqual(result.item.contentVersion, props.contentVersion)
    }

    func test_editOverNewerServerVersionKeepsBoth() async throws {
        let rootItems = try await engine.enumerateContainer(.server(server.id))
        let props = try child("server.properties", in: rootItems)
        fs.write("/srv/server.properties", "motd=from-server")
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("motd=from-mac".utf8).write(to: local)

        let result = try await engine.modifyItem(
            .init(id: props.id, baseContentVersion: props.contentVersion, newParentID: nil, newFilename: nil, contents: local),
            progress: nil)
        XCTAssertTrue(result.shouldFetchContent)
        XCTAssertEqual(fs.text("/srv/server.properties"), "motd=from-server", "server version must survive")
        let conflict = fs.childNames("/srv").first { $0.hasPrefix("server (conflict ") && $0.hasSuffix(").properties") }
        let conflictName = try XCTUnwrap(conflict)
        XCTAssertEqual(fs.text("/srv/" + conflictName), "motd=from-mac")
    }

    // MARK: - Before configuration

    func test_unconfiguredEngineRefusesRetryablyInsteadOfReportingNothing() async throws {
        let fresh = try makeEngine(domain: .umbrella)
        for call in ["root", "workingSet", "item"] {
            do {
                switch call {
                case "root": _ = try await fresh.enumerateContainer(.root)
                case "workingSet": _ = try await fresh.workingSetPage(after: nil, limit: 100)
                default: _ = try await fresh.item(for: .server(server.id))
                }
                XCTFail("\(call): an unconfigured engine must not answer")
            } catch let error as SyncError {
                guard case .serverUnreachable = error else { return XCTFail("\(call): \(error)") }
            }
        }
        let resolvedBefore = signaler.errorResolvedSignals
        try await fresh.configure(servers: [server], fileSystems: [server.id: fs])
        let items = try await fresh.enumerateContainer(.root)
        XCTAssertEqual(items.map(\.filename), ["Survival"])
        for _ in 0..<100 where signaler.errorResolvedSignals == resolvedBefore {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(signaler.errorResolvedSignals, resolvedBefore, "the system's backoff must be lifted")
    }

    func test_configuringWithNoServersIsStillConfigured() async throws {
        let fresh = try makeEngine(domain: .umbrella)
        try await fresh.configure(servers: [], fileSystems: [:])
        let items = try await fresh.enumerateContainer(.root)
        XCTAssertEqual(items, [])
    }

    // MARK: - Sync issues

    private struct IssueLog {
        var issues: [SyncIssue] = []
        var resolved: [String] = []
    }

    private func engineRecordingIssues() async throws -> LockedBox<IssueLog> {
        let log = LockedBox(IssueLog())
        let hooks = SyncEngineHooks(
            issue: { issue in log.mutate { $0.issues.append(issue) } },
            issueResolved: { _, path in log.mutate { $0.resolved.append(path) } })
        engine = try makeEngine(domain: .umbrella, hooks: hooks)
        try await engine.configure(servers: [server], fileSystems: [server.id: fs])
        return log
    }

    private func tempFile(_ text: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(text.utf8).write(to: url)
        return url
    }

    func test_conflictCopyIsReportedAsIssue() async throws {
        let log = try await engineRecordingIssues()
        let props = try child("server.properties", in: try await engine.enumerateContainer(.server(server.id)))
        fs.write("/srv/server.properties", "motd=from-server")
        _ = try await engine.modifyItem(
            .init(id: props.id, baseContentVersion: props.contentVersion, newParentID: nil, newFilename: nil,
                  contents: try tempFile("motd=from-mac")),
            progress: nil)
        XCTAssertEqual(log.value.issues.map(\.kind), [.conflict])
        XCTAssertEqual(log.value.issues.first?.path, "/srv/server.properties")
        XCTAssertTrue(log.value.issues.first?.reason.contains("(conflict ") ?? false)
        XCTAssertEqual(log.value.resolved, [], "a conflict must not clear its own issue")
    }

    func test_permissionDeniedUploadIsReportedThenResolvedOnRetry() async throws {
        let log = try await engineRecordingIssues()
        _ = try await engine.enumerateContainer(.server(server.id))
        fs.mode = .readOnly
        let request = SyncEngine.CreateRequest(parentID: .server(server.id), filename: "new.txt", kind: .file,
                                               contents: try tempFile("x"), mayAlreadyExist: false)
        do {
            _ = try await engine.createItem(request, progress: nil)
            XCTFail("expected permissionDenied")
        } catch let error as SyncError {
            guard case .permissionDenied = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(log.value.issues.map(\.kind), [.upload])
        XCTAssertEqual(log.value.issues.first?.path, "/srv/new.txt")
        XCTAssertEqual(log.value.issues.first?.filename, "new.txt")

        fs.mode = .online
        _ = try await engine.createItem(request, progress: nil)
        XCTAssertEqual(log.value.resolved, ["/srv/new.txt"])
    }

    func test_offlineFailuresAreNotIssues() async throws {
        let log = try await engineRecordingIssues()
        _ = try await engine.enumerateContainer(.server(server.id))
        fs.mode = .offline
        let request = SyncEngine.CreateRequest(parentID: .server(server.id), filename: "later.txt", kind: .file,
                                               contents: try tempFile("x"), mayAlreadyExist: false)
        do {
            _ = try await engine.createItem(request, progress: nil)
            XCTFail("expected serverUnreachable")
        } catch let error as SyncError {
            guard case .serverUnreachable = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(log.value.issues, [], "offline shows as server health; the system retries")
    }

    func test_renameFailureIsReportedAgainstOldPath() async throws {
        let log = try await engineRecordingIssues()
        let props = try child("server.properties", in: try await engine.enumerateContainer(.server(server.id)))
        fs.mode = .readOnly
        do {
            _ = try await engine.modifyItem(
                .init(id: props.id, baseContentVersion: nil, newParentID: nil, newFilename: "renamed.properties", contents: nil),
                progress: nil)
            XCTFail("expected permissionDenied")
        } catch is SyncError {}
        XCTAssertEqual(log.value.issues.map(\.kind), [.rename])
        XCTAssertEqual(log.value.issues.first?.path, "/srv/server.properties")
    }

    // MARK: - Delete

    func test_deleteSemantics() async throws {
        let rootItems = try await engine.enumerateContainer(.server(server.id))
        let mods = try child("mods", in: rootItems)
        do {
            try await engine.deleteItem(mods.id, baseContentVersion: nil, recursive: false)
            XCTFail("expected directoryNotEmpty")
        } catch let error as SyncError {
            XCTAssertEqual(error, .directoryNotEmpty)
        }
        XCTAssertTrue(fs.exists("/srv/mods/a.jar"))

        try await engine.deleteItem(mods.id, baseContentVersion: nil, recursive: true)
        XCTAssertFalse(fs.exists("/srv/mods"))
        do {
            _ = try await engine.item(for: mods.id)
            XCTFail("row should be gone")
        } catch let error as SyncError {
            XCTAssertEqual(error, .noSuchItem)
        }

        // Deleting something unknown, or already gone, succeeds.
        try await engine.deleteItem(.row(999_999), baseContentVersion: nil, recursive: false)
        let props = try child("server.properties", in: rootItems)
        fs.delete("/srv/server.properties")
        try await engine.deleteItem(props.id, baseContentVersion: props.contentVersion, recursive: false)
    }

    func test_serverFolderCannotBeDeleted() async throws {
        do {
            try await engine.deleteItem(.server(server.id), baseContentVersion: nil, recursive: true)
            XCTFail("expected rejection")
        } catch let error as SyncError {
            guard case .deletionRejected = error else { return XCTFail("\(error)") }
        }
        XCTAssertTrue(fs.exists("/srv/mods"))
    }

    func test_deleteOfFileChangedOnServerIsRejected() async throws {
        let rootItems = try await engine.enumerateContainer(.server(server.id))
        let props = try child("server.properties", in: rootItems)
        fs.write("/srv/server.properties", "motd=newer")
        do {
            try await engine.deleteItem(props.id, baseContentVersion: props.contentVersion, recursive: false)
            XCTFail("expected rejection")
        } catch let error as SyncError {
            guard case .deletionRejected = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(fs.text("/srv/server.properties"), "motd=newer")
    }

    func test_protectedPathDeleteIsRejectedAndReported() async throws {
        let reported = LockedBox<[String]>([])
        let hooks = SyncEngineHooks(
            protectionReason: { _, path in path.hasSuffix("/mods") ? "Mods are protected" : nil },
            protectedDeleteAttempted: { _, path, _ in reported.mutate { $0.append(path) } })
        engine = try makeEngine(domain: .umbrella, hooks: hooks)
        try await engine.configure(servers: [server], fileSystems: [server.id: fs])
        let rootItems = try await engine.enumerateContainer(.server(server.id))
        let mods = try child("mods", in: rootItems)
        do {
            try await engine.deleteItem(mods.id, baseContentVersion: nil, recursive: true)
            XCTFail("expected rejection")
        } catch let error as SyncError {
            XCTAssertEqual(error, .deletionRejected(reason: "Mods are protected"))
        }
        XCTAssertTrue(fs.exists("/srv/mods/a.jar"))
        XCTAssertEqual(reported.value, ["/srv/mods"])
    }

    // MARK: - Fetch

    func test_fetchContentsDownloadsAndReportsVersion() async throws {
        let rootItems = try await engine.enumerateContainer(.server(server.id))
        let props = try child("server.properties", in: rootItems)
        fs.write("/srv/server.properties", "motd=changed")
        let dir = FileManager.default.temporaryDirectory
        let (url, item) = try await engine.fetchContents(props.id, into: dir, progress: nil)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "motd=changed")
        XCTAssertEqual(item.id, props.id)
        XCTAssertEqual(item.size, 12)
        XCTAssertNotEqual(item.contentVersion, props.contentVersion)
    }

    func test_fetchOfVanishedFileIsNoSuchItem() async throws {
        let rootItems = try await engine.enumerateContainer(.server(server.id))
        let props = try child("server.properties", in: rootItems)
        fs.delete("/srv/server.properties")
        do {
            _ = try await engine.fetchContents(props.id, into: FileManager.default.temporaryDirectory, progress: nil)
            XCTFail("expected noSuchItem")
        } catch let error as SyncError {
            XCTAssertEqual(error, .noSuchItem)
        }
    }

    func test_fetchWhileOfflineExplainsInPlainWords() async throws {
        let rootItems = try await engine.enumerateContainer(.server(server.id))
        let props = try child("server.properties", in: rootItems)
        fs.mode = .offline
        do {
            _ = try await engine.fetchContents(props.id, into: FileManager.default.temporaryDirectory, progress: nil)
            XCTFail("expected unreachable")
        } catch SyncError.serverUnreachable(let message) {
            XCTAssertTrue(message.contains("“server.properties” isn't on this Mac yet"), message)
            XCTAssertTrue(message.contains("Survival can't be reached"), message)
        }
    }

    // MARK: - Health

    func test_offlineRefusesTheOldListing() async throws {
        let rootItems = try await engine.enumerateContainer(.server(server.id))
        XCTAssertFalse(rootItems.isEmpty)
        let initialFolder = try await engine.item(for: .server(server.id))
        XCTAssertEqual(initialFolder.serverHealth, .connected)
        XCTAssertNil(initialFolder.decoration, "a working server shows no badge")

        fs.mode = .offline
        clock.advance(10)
        do {
            _ = try await engine.enumerateContainer(.server(server.id))
            XCTFail("an old listing must not be shown as current")
        } catch SyncError.serverUnreachable(let message) {
            XCTAssertTrue(message.contains("Survival can't be reached right now"), message)
            XCTAssertTrue(message.contains("what's in “Survival”"), "the server's folder is named, not its remote path: \(message)")
            XCTAssertTrue(message.contains("Try Connecting Now"), message)
        }
        let offlineFolder = try await engine.item(for: .server(server.id))
        XCTAssertEqual(offlineFolder.decoration, .offline)
        XCTAssertNotEqual(offlineFolder.metadataVersion, initialFolder.metadataVersion)
        let status = await engine.status(of: server.id)
        XCTAssertEqual(status?.health, .offline)
    }

    func test_signInProblemRefusesTheOldListing() async throws {
        _ = try await engine.enumerateContainer(.server(server.id))
        fs.mode = .authFailure
        clock.advance(10)
        do {
            _ = try await engine.enumerateContainer(.server(server.id))
            XCTFail("expected notAuthenticated")
        } catch SyncError.notAuthenticated(let message) {
            XCTAssertTrue(message.contains("Sign In"), message)
        }
    }

    // MARK: - Locks

    func test_signInProblemLocksTheServerAtOnce() async throws {
        _ = try await engine.enumerateContainer(.server(server.id))
        var targets = await engine.lockTargets()
        XCTAssertEqual(targets, [])
        fs.mode = .authFailure
        clock.advance(10)
        _ = try? await engine.enumerateContainer(.server(server.id))
        targets = await engine.lockTargets()
        XCTAssertEqual(targets, [.server(server.id)])
    }

    func test_offlineLocksTheServerAfterTheDelay() async throws {
        _ = try await engine.enumerateContainer(.server(server.id))
        fs.mode = .offline
        clock.advance(10)
        _ = try? await engine.enumerateContainer(.server(server.id))
        clock.advance(SyncEngine.offlineLockDelay - 1)
        var targets = await engine.lockTargets()
        XCTAssertEqual(targets, [], "a blip doesn't lock")
        clock.advance(1)
        targets = await engine.lockTargets()
        XCTAssertEqual(targets, [.server(server.id)])

        fs.mode = .online
        clock.advance(10)
        _ = try await engine.enumerateContainer(.server(server.id))
        targets = await engine.lockTargets()
        XCTAssertEqual(targets, [], "unlocked once the server answers")
    }

    func test_overdueFolderIsLockedUntilItLists() async throws {
        let rootItems = try await engine.enumerateContainer(.server(server.id))
        let mods = try child("mods", in: rootItems)
        _ = try await engine.enumerateContainer(mods.id)
        guard case .row(let modsRow) = mods.id else { return XCTFail() }
        // Every listing of mods fails (say the folder became unreadable),
        // while the server itself keeps answering.
        fs.failList = ["/srv/mods": RemoteError.permissionDenied(path: "/srv/mods")]
        clock.advance(3 * 3600)
        try? await engine.scanDirectory(modsRow)
        _ = try await engine.enumerateContainer(.server(server.id))
        let targets = await engine.lockTargets()
        XCTAssertTrue(targets.contains(mods.id), "\(targets)")
        XCTAssertFalse(targets.contains(.server(server.id)), "the server root listed fine")

        fs.failList = [:]
        try await engine.scanDirectory(modsRow)
        let after = await engine.lockTargets()
        XCTAssertFalse(after.contains(mods.id))
    }

    func test_offlineUnlistedFolderThrowsUnreachable() async throws {
        let rootItems = try await engine.enumerateContainer(.server(server.id))
        let mods = try child("mods", in: rootItems)
        fs.mode = .offline
        do {
            _ = try await engine.enumerateContainer(mods.id)
            XCTFail("expected unreachable")
        } catch let error as SyncError {
            guard case .serverUnreachable = error else { return XCTFail("\(error)") }
        }
        fs.mode = .online
        clock.advance(10)
        _ = try await engine.enumerateContainer(mods.id)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(signaler.errorResolvedSignals, 2, "one from the first configure, one from recovering")
        let folder = try await engine.item(for: .server(server.id))
        XCTAssertEqual(folder.serverHealth, .connected)
        XCTAssertNil(folder.decoration)
    }

    func test_authFailureDecoratesSignInProblem() async throws {
        fs.mode = .authFailure
        do {
            _ = try await engine.enumerateContainer(.server(server.id))
            XCTFail("expected auth error")
        } catch let error as SyncError {
            guard case .notAuthenticated = error else { return XCTFail("\(error)") }
        }
        let folder = try await engine.item(for: .server(server.id))
        XCTAssertEqual(folder.decoration, .signInProblem)
    }

    func test_newProcessRestoresLastStatusWhenSettingsMatch() async throws {
        let lastContact = clock.now.addingTimeInterval(-600)
        let restored = ServerSyncStatus(health: .signInProblem, message: "rejected", lastContact: lastContact,
                                        watchedFolders: 4, updatedAt: clock.now.addingTimeInterval(-60),
                                        settingsFingerprint: server.settingsFingerprint)
        let relaunched = try makeEngine(domain: .umbrella)
        try await relaunched.configure(servers: [server], fileSystems: [server.id: fs],
                                       restoredStatuses: [server.id: restored])
        let folder = try await relaunched.item(for: .server(server.id))
        XCTAssertEqual(folder.serverHealth, .signInProblem)
        let status = await relaunched.status(of: server.id)
        XCTAssertEqual(status?.lastContact, lastContact)
        XCTAssertEqual(status?.message, "rejected")
        XCTAssertEqual(status?.watchedFolders, 0, "counted by this process, not restored")
        XCTAssertEqual(status?.settingsFingerprint, server.settingsFingerprint)

        _ = try await relaunched.enumerateContainer(.server(server.id))
        let after = try await relaunched.item(for: .server(server.id))
        XCTAssertEqual(after.serverHealth, .connected, "the first answer from the server replaces it")
    }

    func test_newProcessIgnoresStatusFromOtherSettings() async throws {
        let restored = ServerSyncStatus(health: .signInProblem, message: "rejected",
                                        settingsFingerprint: "old password")
        let relaunched = try makeEngine(domain: .umbrella)
        try await relaunched.configure(servers: [server], fileSystems: [server.id: fs],
                                       restoredStatuses: [server.id: restored])
        let folder = try await relaunched.item(for: .server(server.id))
        XCTAssertEqual(folder.serverHealth, .unknown)
    }

    // MARK: - Leftover upload temporaries

    func test_staleTemporaryNextToItsFileIsRemoved() async throws {
        let rootItems = try await engine.enumerateContainer(.server(server.id))
        let mods = try child("mods", in: rootItems)
        guard case .row(let modsRow) = mods.id else { return XCTFail() }
        let old = clock.now.addingTimeInterval(-SyncEngine.staleTemporaryAge - 60)
        fs.write("/srv/mods/.a.jar.moor-upload-1a2b3c4d", "partial", modifiedAt: old)
        // The file it was for is missing: possibly the only copy.
        fs.write("/srv/mods/.gone.jar.moor-upload-5e6f7a8b", "only copy", modifiedAt: old)
        // Recent: maybe an upload still in progress.
        fs.write("/srv/mods/.a.jar.moor-upload-9c0d1e2f", "writing", modifiedAt: clock.now.addingTimeInterval(-60))
        try await engine.scanDirectory(modsRow)
        for _ in 0..<100 where fs.childNames("/srv/mods").contains(".a.jar.moor-upload-1a2b3c4d") {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(fs.childNames("/srv/mods"), [".a.jar.moor-upload-9c0d1e2f", ".gone.jar.moor-upload-5e6f7a8b", "a.jar"])
    }

    // MARK: - Configuration

    func test_removingServerDeletesItsFolder() async throws {
        _ = try await engine.enumerateContainer(.server(server.id))
        let anchor = try await engine.currentAnchor()
        try await engine.configure(servers: [], fileSystems: [:])
        let changes = try await drain(from: anchor)
        XCTAssertTrue(changes.deleted.contains(.server(server.id)))
        XCTAssertGreaterThanOrEqual(changes.deleted.count, 3)
        let root = try await engine.enumerateContainer(.root)
        XCTAssertTrue(root.isEmpty)
    }

    func test_renamingServerUpdatesFolderName() async throws {
        let anchor = try await engine.currentAnchor()
        var renamed = server!
        renamed.displayName = "Creative"
        try await engine.configure(servers: [renamed], fileSystems: [server.id: fs])
        let changes = try await drain(from: anchor)
        XCTAssertEqual(changes.updated.map(\.filename), ["Creative"])
        XCTAssertEqual(changes.updated.first?.id, .server(server.id))
    }

    func test_scanDuringFolderRenameDoesNotDeleteIt() async throws {
        let rootItems = try await engine.enumerateContainer(.server(server.id))
        let mods = try child("mods", in: rootItems)
        _ = try await engine.enumerateContainer(mods.id)
        let anchor = try await engine.currentAnchor()
        guard case .row(let modsRow) = mods.id else { return XCTFail() }

        // The rename lands on the server after the scan was started but
        // before its listing is taken, so the listing fails with notFound.
        let engine = self.engine!
        let fired = LockedBox(false)
        fs.beforeList = { path in
            guard path == "/srv/mods", !fired.value else { return }
            fired.mutate { $0 = true }
            _ = try? await engine.modifyItem(
                .init(id: mods.id, baseContentVersion: nil, newParentID: nil, newFilename: "plugins", contents: nil),
                progress: nil)
        }
        try await engine.scanDirectory(modsRow)
        fs.beforeList = nil

        let changes = try await drain(from: anchor)
        XCTAssertFalse(changes.deleted.contains(mods.id), "the renamed folder must survive")
        let renamed = try await engine.item(for: mods.id)
        XCTAssertEqual(renamed.filename, "plugins")
        let jars = try await engine.enumerateContainer(mods.id)
        XCTAssertEqual(jars.map(\.filename), ["a.jar"])
    }

    func test_listingTakenBeforeLocalCreateDoesNotUndoIt() async throws {
        _ = try await engine.enumerateContainer(.server(server.id))
        let anchor = try await engine.currentAnchor()
        let engine = self.engine!
        let source = try tempFile("fresh")
        let created = LockedBox<SyncItem?>(nil)
        fs.afterListSnapshot = { path in
            guard path == "/srv", created.value == nil else { return }
            let result = try? await engine.createItem(
                .init(parentID: .server(self.server.id), filename: "new.txt", kind: .file, contents: source, mayAlreadyExist: false),
                progress: nil)
            created.mutate { $0 = result?.item }
        }
        clock.advance(5)
        let items = try await engine.enumerateContainer(.server(server.id))
        fs.afterListSnapshot = nil

        let newItem = try XCTUnwrap(created.value)
        XCTAssertTrue(items.contains { $0.id == newItem.id }, "\(items.map(\.filename))")
        let changes = try await drain(from: anchor)
        XCTAssertFalse(changes.deleted.contains(newItem.id), "a stale listing must not delete a just-created file")
        _ = try await engine.item(for: newItem.id)
    }

    func test_settingsChangeLiftsBackoff() async throws {
        let before = signaler.errorResolvedSignals
        let changed = SyncServer(id: server.id, displayName: server.displayName, rootPath: server.rootPath,
                                 settingsFingerprint: "v2")
        try await engine.configure(servers: [changed], fileSystems: [server.id: fs])
        for _ in 0..<100 where signaler.errorResolvedSignals == before {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(signaler.errorResolvedSignals, before + 1)
    }

    func test_vanishedDirectoryIsRemovedOnScan() async throws {
        let rootItems = try await engine.enumerateContainer(.server(server.id))
        let mods = try child("mods", in: rootItems)
        _ = try await engine.enumerateContainer(mods.id)
        let anchor = try await engine.currentAnchor()
        fs.delete("/srv/mods")
        guard case .row(let modsRow) = mods.id else { return XCTFail() }
        try await engine.scanDirectory(modsRow)
        let changes = try await drain(from: anchor)
        XCTAssertTrue(changes.deleted.contains(mods.id))
    }

    // MARK: - Polling loop

    func test_tickPollsHotFolders() async throws {
        _ = try await engine.enumerateContainer(.server(server.id))
        fs.write("/srv/late.txt", "x")
        let anchor = try await engine.currentAnchor()
        clock.advance(5)
        await engine.tick()
        await engine.waitForScans()
        let changes = try await drain(from: anchor)
        XCTAssertEqual(changes.updated.map(\.filename), ["late.txt"])
    }

    /// The system ends an idle extension within seconds; the next process
    /// must still poll a folder the user was just in at the hot rate, not
    /// treat it as cold (5 min) for lack of in-memory activity.
    func test_aRestartedEngineStillPollsARecentlyUsedFolderOften() async throws {
        let store = try MetadataStore(url: nil)
        let clock = self.clock!
        let first = SyncEngine(domain: .umbrella, store: store, signaler: signaler, hooks: SyncEngineHooks(), clock: { clock.now })
        try await first.configure(servers: [server], fileSystems: [server.id: fs])
        _ = try await first.enumerateContainer(.server(server.id))
        await first.waitForScans()
        await first.stop()

        clock.advance(30)
        let second = SyncEngine(domain: .umbrella, store: store, signaler: signaler, hooks: SyncEngineHooks(), clock: { clock.now })
        try await second.configure(servers: [server], fileSystems: [server.id: fs])
        await second.setMaterializedContainers([.server(server.id)])
        let nextDate = await second.nextScanDate
        let next = try XCTUnwrap(nextDate)
        XCTAssertLessThanOrEqual(next, clock.now, "a folder used 30 s ago is overdue at the hot rate")

        fs.resetCalls()
        await second.tick()
        await second.waitForScans()
        XCTAssertTrue(fs.calls.contains("list /srv"), "calls: \(fs.calls)")
    }

    func test_aFolderNobodyUsedIsPolledAtTheColdRateAfterARestart() async throws {
        let store = try MetadataStore(url: nil)
        let clock = self.clock!
        let first = SyncEngine(domain: .umbrella, store: store, signaler: signaler, hooks: SyncEngineHooks(), clock: { clock.now })
        try await first.configure(servers: [server], fileSystems: [server.id: fs])
        _ = try await first.enumerateContainer(.server(server.id))
        await first.waitForScans()
        await first.stop()

        // Long after the user left: it's cold, and was listed 31 min ago.
        clock.advance(31 * 60)
        let second = SyncEngine(domain: .umbrella, store: store, signaler: signaler, hooks: SyncEngineHooks(), clock: { clock.now })
        try await second.configure(servers: [server], fileSystems: [server.id: fs])
        await second.setMaterializedContainers([.server(server.id)])
        await second.tick()
        await second.waitForScans()
        let nextDate = await second.nextScanDate
        let next = try XCTUnwrap(nextDate)
        XCTAssertEqual(next.timeIntervalSince(clock.now), 5 * 60, accuracy: 1)
    }

    func test_subfoldersOfAFolderInUseArePolledAtTheHotRate() async throws {
        let items = try await engine.enumerateContainer(.server(server.id))
        let mods = try child("mods", in: items)
        _ = try await engine.enumerateContainer(mods.id)
        await engine.setMaterializedContainers([.server(server.id), mods.id])
        await engine.waitForScans()

        // An hour later the user is back in the server folder, not in mods.
        clock.advance(3_600)
        _ = try await engine.enumerateContainer(.server(server.id))
        await engine.waitForScans()
        fs.write("/srv/mods/b.jar", "BB")
        clock.advance(5)
        fs.resetCalls()
        await engine.tick()
        await engine.waitForScans()
        XCTAssertTrue(fs.calls.contains("list /srv/mods"), "calls: \(fs.calls)")
    }

    func test_hotFoldersKeepTheExtensionAwake() async throws {
        _ = try await engine.enumerateContainer(.server(server.id))
        await engine.waitForScans()
        try await Task.sleep(for: .milliseconds(300))
        let before = signaler.workingSetSignals
        await engine.tick()
        await engine.waitForScans()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(signaler.workingSetSignals, before + 1, "a hot folder keeps the extension's requests coming")
        await engine.tick()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(signaler.workingSetSignals, before + 1, "at most one keep-alive per interval")

        // Once nothing has been touched for the hot window, the app's
        // watchdog takes over and the engine stays quiet.
        clock.advance(10 * 60)
        await engine.tick()
        await engine.waitForScans()
        try await Task.sleep(for: .milliseconds(300))
        let quiet = signaler.workingSetSignals
        clock.advance(5)
        await engine.tick()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(signaler.workingSetSignals, quiet)
    }

    func test_rescanRequestForcesScan() async throws {
        _ = try await engine.enumerateContainer(.server(server.id))
        clock.advance(1)
        fs.write("/srv/forced.txt", "x")
        let anchor = try await engine.currentAnchor()
        await engine.requestRescan(serverID: server.id, path: nil)
        await engine.tick()
        await engine.waitForScans()
        let changes = try await drain(from: anchor)
        XCTAssertEqual(changes.updated.map(\.filename), ["forced.txt"])
    }
}

/// Thread-safe box for collecting values from `@Sendable` hooks.
final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Value
    init(_ value: Value) { _value = value }
    var value: Value { lock.withLock { _value } }
    func mutate(_ body: (inout Value) -> Void) { lock.withLock { body(&_value) } }
}
