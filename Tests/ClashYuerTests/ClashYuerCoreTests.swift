import AppKit
import ClashYuerHelperProtocol
import Darwin
import Foundation
import Observation
import Synchronization
import XCTest

@testable import ClashYuerKit

final class ClashYuerCoreTests: XCTestCase {
    func testStorageSavePermissionsCorruptRecoveryAndInlineCleanup() throws {
        let storage = makeTempStorage()
        var state = storage.loadStateWithNotice().data
        XCTAssertFalse(state.settings.controller.secret.isEmpty)

        state.settings.proxy.listeners.mixed.number = 7899
        let sub = Subscription(
            name: "Test Sub", kind: .local, inlineOverrideYAML: "mode: direct\n",
            selectedNodes: ["Proxy": "HK-01"])
        state.subscriptions = [sub]
        state.selectedSubscriptionID = sub.id
        try storage.saveState(state)

        state.settings.proxy.allowLAN = true
        try storage.saveState(state)

        try storage.writeSubscriptionBody("mode: rule\n", id: sub.id)
        let oid = UUID()
        try storage.writeOverrideBody("mode: rule\n", id: oid)
        for url in [
            storage.stateFileURL, storage.subscriptionFileURL(id: sub.id), storage.overrideFileURL(id: oid),
        ] {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            XCTAssertEqual(try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue & 0o777, 0o600)
        }

        // Corrupt primary state.json -> preserves state.corrupt-*.json, recovers from .bak, and keeps .bak intact
        try Data("{corrupt-json-snapshot".utf8).write(to: storage.stateFileURL)
        let recovered = storage.loadStateWithNotice()
        XCTAssertNotNil(recovered.recoveryNotice)
        XCTAssertEqual(recovered.data.settings.proxy.listeners.mixed.number, 7899)
        try storage.saveState(recovered.data)
        let bakText = try String(contentsOf: storage.backupFileURL, encoding: .utf8)
        XCTAssertFalse(bakText.contains("corrupt-json-snapshot"))

        // Async debounced save does not resurrect deleted subscription inline override file
        let inlineURL = storage.inlineOverrideFileURL(subscriptionID: sub.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: inlineURL.path))
        storage.saveStateAsync(recovered.data)
        storage.deleteSubscriptionBody(id: sub.id)
        storage.flushPendingSavesSync()
        XCTAssertFalse(FileManager.default.fileExists(atPath: inlineURL.path))

        for (version, records) in [(998, "[]"), (999, "{}")] {
            let future = Data(
                #"{"schemaVersion":\#(version),"subscriptions":\#(records),"futureOnly":"keep"}"#.utf8)
            try future.write(to: storage.backupFileURL)
            try FileManager.default.removeItem(at: storage.stateFileURL)
            try storage.saveState(storage.loadStateWithNotice().data)
            let archive = "state.schema-v\(version)-\(AppStorage.sha256Hex(future)).json"
            XCTAssertEqual(try Data(contentsOf: storage.rootURL.appendingPathComponent(archive)), future)
        }

        // Transient POSIX read error latches suppressStateWrites to protect state.json
        if geteuid() != 0 {
            let storage = makeTempStorage()
            try storage.saveState(state)
            try storage.saveState(state)
            let files = [storage.stateFileURL, storage.backupFileURL]
            for url in files { XCTAssertEqual(chmod(url.path, 0o000), 0) }
            _ = storage.loadStateWithNotice()
            for url in files { XCTAssertEqual(chmod(url.path, 0o600), 0) }
            XCTAssertThrowsError(try storage.saveState(PersistedData()))
            let reloaded = AppStorage(rootURL: storage.rootURL).loadStateWithNotice().data
            XCTAssertEqual(reloaded.subscriptions.map(\.name), [sub.name])
            let broken = Data("{unfinished".utf8)
            try broken.write(to: storage.stateFileURL)
            let originalBackup = try Data(contentsOf: storage.backupFileURL)
            XCTAssertEqual(chmod(storage.rootURL.path, 0o500), 0)
            defer { _ = chmod(storage.rootURL.path, 0o700) }
            let protected = storage.loadStateWithNotice()
            XCTAssertTrue(protected.recoveryNotice?.contains("Could not move corrupt state.json") == true)
            XCTAssertEqual(protected.data.subscriptions.map(\.name), [sub.name])
            XCTAssertThrowsError(try storage.saveState(PersistedData()))
            XCTAssertEqual(try Data(contentsOf: storage.stateFileURL), broken)
            XCTAssertEqual(try Data(contentsOf: storage.backupFileURL), originalBackup)
            XCTAssertEqual(chmod(storage.rootURL.path, 0o700), 0)
            XCTAssertEqual(chmod(storage.backupFileURL.path, 0o000), 0)
            // The first launch quarantines the primary. On the next launch only the backup remains.
            for _ in 0..<2 {
                XCTAssertTrue(
                    storage.loadStateWithNotice().recoveryNotice?.contains("Could not read state.json.bak")
                        == true)
                XCTAssertFalse(FileManager.default.fileExists(atPath: storage.stateFileURL.path))
            }
            XCTAssertEqual(chmod(storage.backupFileURL.path, 0o600), 0)
            XCTAssertThrowsError(try storage.saveState(PersistedData()))
            XCTAssertEqual(try Data(contentsOf: storage.backupFileURL), originalBackup)
            XCTAssertEqual(storage.loadStateWithNotice().data.subscriptions.map(\.name), [sub.name])
        }
    }

    @MainActor
    func testRejectedSubscriptionWritesRestoreMetadataBodyAndRunningCore() async throws {
        let writes = DispatchQueue(label: "test.delete-confirmation")
        let storage = makeTempStorage(writes: writes)
        let state = AppState(storage: storage)
        defer { Task { @MainActor in await state.shutdown() } }
        try await state.installMockCoreOnFreePorts()
        let originalYAML = "rules: ['MATCH,DIRECT']"
        storage.flushPendingSavesSync()
        let generation = storage.confirmedSaveGenerationForTesting
        let newLanguage: AppLanguage = state.language == .english ? .simplifiedChinese : .english
        writes.suspend()
        let adding = Task { try await state.addLocalSubscription(name: "Original", yaml: originalYAML) }
        do {
            defer { writes.resume() }
            try await assertEventually(
                storage.confirmedSaveGenerationForTesting != generation, attempts: 500, intervalMS: 10)
            XCTAssertNil(state.selectedSubscriptionID)
            XCTAssertTrue(state.subscriptions.isEmpty)
            expectEqual(await state.restartCore(showErrorToast: false) != nil, true)
            XCTAssertFalse(state.coreState.isRunning)
            state.settings.general.language = newLanguage
            state.saveData()
        }
        try await adding.value
        storage.flushPendingSavesSync()
        let committed = AppStorage(rootURL: storage.rootURL).loadStateWithNotice().data
        XCTAssertEqual(committed.subscriptions.map(\.name), ["Original"])
        XCTAssertEqual(committed.settings.general.language, newLanguage)
        var original = try XCTUnwrap(state.selectedSubscription)
        original.inlineOverrideYAML = "ipv6: true"
        try await state.updateSubscription(original)
        let pid = try XCTUnwrap(state.coreState.runningInfo?.pid)
        var candidate = original
        candidate.name = "Candidate"
        candidate.inlineOverrideYAML = ""
        for directory in [storage.rootURL, storage.overridesDir] where geteuid() != 0 {
            XCTAssertEqual(chmod(directory.path, 0o500), 0)
            let concurrentSave = expectation(description: "Debounced candidate snapshot was queued")
            withObservationTracking {
                _ = state.subscriptions
            } onChange: {
                Task { @MainActor in
                    XCTAssertEqual(state.selectedSubscription?.name, "Candidate")
                    state.saveData()
                    concurrentSave.fulfill()
                }
            }
            do {
                try await state.updateSubscription(candidate, localYAML: "rules: ['MATCH,REJECT']")
                XCTFail("The save must report the unwritable directory")
            } catch { XCTAssertTrue(error is AppError) }
            await fulfillment(of: [concurrentSave], timeout: 2)
            XCTAssertEqual(chmod(directory.path, 0o700), 0)
            XCTAssertEqual(state.coreState.runningInfo?.pid, pid)
            XCTAssertEqual(state.selectedSubscription?.name, original.name)
            XCTAssertEqual(try storage.readSubscriptionBody(id: original.id), originalYAML)
            storage.flushPendingSavesSync()
            let reopened = AppStorage(rootURL: storage.rootURL)
            let loaded = try XCTUnwrap(reopened.loadStateWithNotice().data.subscriptions.first)
            XCTAssertEqual(loaded.name, original.name)
            XCTAssertEqual(loaded.inlineOverrideYAML, original.inlineOverrideYAML)
        }
        _ = await state.stopCore()
        let marker = storage.rootURL.appendingPathComponent(".delete-subscription-" + original.id.uuidString)
        try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
        let failure = try await quitDuringCommit(state, writes: writes) {
            await state.deleteSubscription(original.id)
        }
        XCTAssertNotNil(failure)
        try FileManager.default.removeItem(at: marker)
        let reopened = AppState(storage: storage)
        XCTAssertEqual(reopened.selectedSubscriptionID, original.id)
        XCTAssertEqual(reopened.selectedSubscription?.inlineOverrideYAML, original.inlineOverrideYAML)
        XCTAssertEqual(try storage.readSubscriptionBody(id: original.id), originalYAML)
        guard geteuid() != 0 else { return }
        XCTAssertEqual(chmod(storage.subscriptionsDir.path, 0o500), 0)
        let deletionError = await reopened.deleteSubscription(original.id)
        XCTAssertEqual(chmod(storage.subscriptionsDir.path, 0o700), 0)
        XCTAssertNil(deletionError)
        XCTAssertEqual(try storage.readSubscriptionBody(id: original.id), originalYAML)
        XCTAssertTrue(AppStorage(rootURL: storage.rootURL).loadStateWithNotice().data.subscriptions.isEmpty)
        XCTAssertThrowsError(try storage.readSubscriptionBody(id: original.id))
    }

    func testUnreadableInlineOverrideSurvivesSaveAndBackupSurvivesFailedRestore() async throws {
        let storage = makeTempStorage()
        var state = storage.loadStateWithNotice().data
        let sub = Subscription(name: "Protected", kind: .local, inlineOverrideYAML: "mode: direct")
        state.subscriptions = [sub]
        try storage.saveState(state)
        let inline = storage.inlineOverrideFileURL(subscriptionID: sub.id)
        let unreadable = Data([0xFF])
        try unreadable.write(to: inline)
        let loaded = storage.loadStateWithNotice()
        XCTAssertNotNil(loaded.recoveryNotice)
        XCTAssertThrowsError(try storage.requireReadableInlineOverride(for: sub.id))
        try storage.saveState(loaded.data)
        XCTAssertEqual(try Data(contentsOf: inline), unreadable)

        let absent = try await storage.writeSubscriptionWithBackupAsync(yaml: "candidate", id: sub.id)
        try await storage.restoreSubscriptionBackupAsync(absent, id: sub.id)
        XCTAssertThrowsError(try storage.readSubscriptionBody(id: sub.id))
        try storage.writeSubscriptionBody("original", id: sub.id)
        let backup = try await storage.writeSubscriptionWithBackupAsync(yaml: "candidate", id: sub.id)
        let target = storage.subscriptionFileURL(id: sub.id)
        try FileManager.default.removeItem(at: target)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        do {
            try await storage.restoreSubscriptionBackupAsync(backup, id: sub.id)
            XCTFail("A directory cannot be replaced by the backup file")
        } catch {
            guard case .file(let saved) = backup else { return XCTFail("Missing recovery copy") }
            XCTAssertEqual(try String(contentsOf: saved, encoding: .utf8), "original")
        }
        do {
            _ = try await storage.writeSubscriptionWithBackupAsync(yaml: "new", id: sub.id)
            XCTFail("A non-regular source cannot be safely backed up")
        } catch { XCTAssertTrue(error is AppError) }
    }

    @MainActor
    func testMissingOverrideCanBeDeletedOrRepairedAndRolledBack() async throws {
        let storage = makeTempStorage()
        let state = AppState(storage: storage)
        let item = OverrideItem(name: "Missing")
        state.applyNormalizedOverrides([item], explicitGlobalIDs: [])
        let draft = OverridesDraftModel()
        draft.loadIfNeeded(from: state)
        draft.deleteFromLibrary(item.id)
        let deletion = try await draft.stage(into: state)
        XCTAssertTrue(state.overrides.isEmpty)
        try await deletion.rollback()
        let file = storage.overrideFileURL(id: item.id)
        XCTAssertEqual(state.overrides.map(\.id), [item.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertThrowsError(try draft.yamlForEditing(id: item.id, storage: storage)) { error in
            guard case AppError.notFound? = error as? AppError else { return XCTFail("\(error)") }
        }

        draft.reset(from: state)
        draft.upsertOverride(id: item.id, name: item.name, yaml: "mode: direct")
        for original in [nil, ""] as [String?] {
            if let original { try storage.writeOverrideBody(original, id: item.id) }
            let repair = try await draft.stage(into: state)
            XCTAssertEqual(try storage.readRequiredOverrideBody(id: item.id), "mode: direct")
            try await repair.rollback()
            XCTAssertEqual(try? storage.readRequiredOverrideBody(id: item.id), original)
            XCTAssertEqual(FileManager.default.fileExists(atPath: file.path), original != nil)
        }
        let reader = OverridesDraftModel()
        XCTAssertEqual(try reader.yamlForEditing(id: item.id, storage: storage), "")
        let corrupt = Data([0xff])
        try corrupt.write(to: file)
        XCTAssertThrowsError(try reader.yamlForEditing(id: item.id, storage: storage)) { error in
            guard case AppError.storage? = error as? AppError else { return XCTFail("\(error)") }
        }
        do {
            _ = try await draft.stage(into: state)
            XCTFail("A body that cannot be backed up must be preserved")
        } catch AppError.storage {
            XCTAssertEqual(try Data(contentsOf: file), corrupt)
        }
    }

    @MainActor
    func testDiscardAndShutdownRestoreStagedOverrideBeforeSavingState() async throws {
        enum End { case failure, discard, shutdown }
        for end in [End.failure, .discard, .shutdown] {
            let storage = makeTempStorage()
            let state = AppState(storage: storage)
            if end != .shutdown { try await state.installMockCoreOnFreePorts() }
            let library = ["restored", "anchor", "unbound", "added"].map { OverrideItem(name: $0) }
            let ids = library.map(\.id)
            state.applyNormalizedOverrides(library, explicitGlobalIDs: [ids[0]])
            for item in library {
                try storage.writeOverrideBody("hosts: {\(item.name).test: 127.0.0.1}", id: item.id)
            }
            let originalRefs = end == .discard ? [ids[0], ids[2]] : [ids[1], ids[0], ids[2]]
            try await state.addLocalSubscription(
                name: "Local", yaml: MockMihomoBinary.subscription(nodes: ["Node"]),
                enabledOverrideIDs: originalRefs)
            let oldSettings = state.settings
            state.coreOps.lastSyncedSettings = oldSettings
            let staged = expectation(description: "Override deletion staged")
            let finished = expectation(description: "Settings save returned")
            var resume: CheckedContinuation<Void, Never>?
            state.coreOps.startSettingsWindowSave {
                defer { finished.fulfill() }
                do {
                    let remaining = library.dropFirst().map { OverrideDraftItem(id: $0.id, name: $0.name) }
                    let change = try await OverridesDraftModel.stageCommit(
                        into: state, library: remaining, editedYAMLByID: [:], globalIDs: [])
                    await withCheckedContinuation {
                        resume = $0
                        staged.fulfill()
                    }
                    let error = await state.saveSettingsAndSyncCore(
                        applying: { settings in
                            if end == .failure {
                                settings.controller.port = 0
                            } else {
                                settings.proxy.allowLAN.toggle()
                            }
                        }, fromSettingsWindow: true
                    ) {
                        do {
                            try await change.rollback()
                            return (nil, nil)
                        } catch { return (error.localizedDescription, nil) }
                    }
                    XCTAssertNotNil(error)
                } catch {
                    XCTFail(error.localizedDescription)
                    staged.fulfill()
                }
            }
            await fulfillment(of: [staged], timeout: 5)
            var edit = try XCTUnwrap(state.selectedSubscription)
            edit.enabledOverrideIDs = end == .discard ? [ids[3]] : [ids[3], ids[1]]
            try await state.updateSubscription(edit)
            let saved = AppStorage(rootURL: storage.rootURL).loadStateWithNotice().data
            XCTAssertEqual(saved.subscriptions.first?.enabledOverrideIDs, edit.enabledOverrideIDs)
            if end == .discard { state.saveData() }
            var close: Task<Void, Never>?
            if end != .failure {
                close = Task {
                    if end == .shutdown {
                        await state.shutdown()
                    } else {
                        await state.coreOps.discardSettingsWindowSaveAndWait()
                    }
                }
                for _ in 0..<200 where !state.coreOps.discardSettingsWindowSaveRequested {
                    await Task.yield()
                }
                XCTAssertTrue(state.coreOps.discardSettingsWindowSaveRequested)
            }
            resume?.resume()
            await fulfillment(of: [finished], timeout: 10)
            await close?.value
            storage.flushPendingSavesSync()
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let restored = try decoder.decode(
                PersistedData.self, from: Data(contentsOf: storage.stateFileURL))
            let expectedRefs = end == .discard ? [ids[0], ids[3]] : [ids[3], ids[1], ids[0]]
            XCTAssertEqual(restored.subscriptions.first?.enabledOverrideIDs, expectedRefs)
            XCTAssertEqual(restored.globalOverrideIDs, [ids[0]])
            XCTAssertEqual(restored.overrides.map(\.name), library.map(\.name))
            XCTAssertTrue(try storage.readRequiredOverrideBody(id: ids[0]).contains("restored.test"))
            XCTAssertEqual(restored.settings, oldSettings)
            if end != .shutdown {
                guard case .failed = state.coreState else {
                    XCTFail("The core loaded a staged override that was not committed")
                    await state.shutdown()
                    continue
                }
                expectEqual(await state.coreManager.session() == nil, true)
                expectEqual(await state.startCore(showErrorToast: false), nil)
                let runtime = try String(contentsOf: storage.runtimeConfigURL, encoding: .utf8)
                XCTAssertTrue(runtime.contains("restored.test") && runtime.contains("added.test"))
                XCTAssertFalse(runtime.contains("unbound.test"))
                await state.shutdown()
            }
        }
    }

    @MainActor
    func testSubscriptionEditorRebasesOriginalBindingListWhenSaving() async throws {
        let state = AppState(storage: makeTempStorage())
        let library = ["Restored", "Unbound", "Deleted", "Added"].map { OverrideItem(name: $0) }
        let ids = library.map(\.id)
        state.applyNormalizedOverrides(library, explicitGlobalIDs: [])
        try await state.addLocalSubscription(
            name: "Local", yaml: "rules: []", enabledOverrideIDs: [ids[1], ids[2]])
        var form = try XCTUnwrap(state.selectedSubscription)
        let originalBindings = form.enabledOverrideIDs
        form.enabledOverrideIDs = [ids[2], ids[3]]
        state.applyNormalizedOverrides(library.filter { $0.id != ids[2] }, explicitGlobalIDs: [])
        state.subscriptions[0].enabledOverrideIDs = [ids[0], ids[1]]
        try await state.updateSubscription(form, originalBindingIDs: originalBindings)
        let disk = AppStorage(rootURL: state.storage.rootURL).loadStateWithNotice().data
        XCTAssertEqual(disk.subscriptions.first?.enabledOverrideIDs, [ids[0], ids[3]])
    }

    func testStandardSystemProxyUsesItsOwnPersistedSettings() throws {
        let storage = makeTempStorage()
        let oldScript = storage.rootURL.appendingPathComponent("proxy.pac")
        var initial = storage.loadStateWithNotice().data
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldScript.path))
        let existingScript = Data("// existing user script".utf8)
        try existingScript.write(to: oldScript)

        let sub = Subscription(name: "Preserved", kind: .local)
        initial.subscriptions = [sub]
        initial.selectedSubscriptionID = sub.id
        initial.settings.general.appearance = .dark
        try storage.saveState(initial)
        var document = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: storage.stateFileURL)) as? [String: Any])
        var settings = try XCTUnwrap(document["settings"] as? [String: Any])
        settings.removeValue(forKey: "standardSystemProxy")

        for mode in ["pac", "manual"] {
            settings["systemProxy"] = ["mode": mode, "enabled": true, "bypass": ["legacy.example"]]
            document["settings"] = settings
            try JSONSerialization.data(withJSONObject: document).write(to: storage.stateFileURL)
            let loaded = storage.loadStateWithNotice().data
            XCTAssertEqual(loaded.settings.systemProxy, SystemProxySettings())
            XCTAssertEqual(loaded.settings.general.appearance, .dark)
            XCTAssertEqual(loaded.subscriptions.map(\.id), [sub.id])
            XCTAssertEqual(loaded.selectedSubscriptionID, sub.id)
        }

        initial.settings.systemProxy = .init(enabled: true, bypass: ["current.example"])
        try storage.saveState(initial)
        let persisted = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: storage.stateFileURL)) as? [String: Any])
        let persistedSettings = try XCTUnwrap(persisted["settings"] as? [String: Any])
        XCTAssertNil(persistedSettings["systemProxy"])
        XCTAssertNotNil(persistedSettings["standardSystemProxy"])
        XCTAssertEqual(storage.loadStateWithNotice().data.settings.systemProxy, initial.settings.systemProxy)
        XCTAssertEqual(try Data(contentsOf: oldScript), existingScript)
    }

    func testLegacyJSONUpgradeAndLossyDecode() throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let fixture = try XCTUnwrap(
            Bundle.module.url(forResource: "Fixtures/LegacyState", withExtension: "json"))
        try FileManager.default.copyItem(at: fixture, to: storage.stateFileURL)
        let loaded = storage.loadStateWithNotice()
        XCTAssertTrue(loaded.recoveryNotice?.contains("3 duplicate record ID(s)") == true)
        XCTAssertEqual(loaded.data.installations.map(\.binaryPath), ["/first"])
        XCTAssertEqual(loaded.data.overrides.map(\.name), ["First"])
        XCTAssertEqual(loaded.data.settings.general.appearance, .system)
        XCTAssertEqual(loaded.data.settings.general.language, .english)
        XCTAssertEqual(loaded.data.settings.tun.stack, .mixed)
        XCTAssertEqual(loaded.data.settings.proxy.listeners.mixed.number, 7897)
        XCTAssertEqual(loaded.data.subscriptions.map(\.name), ["Old Sub"])
        XCTAssertEqual(loaded.data.subscriptions.first?.effectiveAutoUpdateIntervalMinutes, 120)

        let fields = HelperProxyFields(
            http: .init(enabled: true, host: "127.0.0.1", port: 7890), bypass: ["localhost"])
        let bytes = try JSONEncoder().encode(HelperCommand.setSystemProxy(fields))
        guard case .setSystemProxy(let decoded) = try JSONDecoder().decode(HelperCommand.self, from: bytes)
        else { return XCTFail("Unexpected decoded command") }
        XCTAssertEqual(decoded, fields)
    }

    @MainActor
    func testSettingsValidationZeroListenerSafeguardsAndTerminalCommands() async throws {
        XCTAssertNoThrow(try AppSettings().validate())
        XCTAssertEqual(ControllerSettings().allowedOrigins, [])

        let invalidSettings: [(inout AppSettings) -> Void] = [
            { $0.proxy.listeners.mixed = ListenerPort(number: $0.controller.port, enabled: true) },
            { $0.controller = ControllerSettings(allowLAN: true, secret: "") },
            {
                $0.proxy.ipv6 = true
                $0.tun.mtu = 1000
            },
            { $0.tun.device = "utun32768" }, { $0.tun.routeExclude = ["not-a-cidr"] },
            { $0.general.latencyConcurrency = 0 },
            { $0.general.latencyTestURL = "ftp://bad.example" },
        ]
        for apply in invalidSettings {
            var settings = AppSettings()
            apply(&settings)
            XCTAssertThrowsError(try settings.validate())
        }
        var badBypass = AppSettings()
        badBypass.systemProxy.bypass = (0..<257).map { "host-\($0).local" }
        XCTAssertEqual(badBypass.collectValidationEntries().first?.fieldKey, "systemProxyBypass")

        // Zero-listener safeguards
        let none = ListenerSettings(
            mixed: .init(number: 7890, enabled: false),
            http: .init(number: 7891, enabled: false),
            socks: .init(number: 7892, enabled: false))
        let storage = makeTempStorage()
        let netManager = SystemNetworkManager()
        do {
            try await netManager.applySystemProxy(
                settings: SystemProxySettings(enabled: true), listeners: none)
            XCTFail("Expected manual system proxy to fail without listeners")
        } catch {}

        let state = AppState(storage: storage)
        state.settings.systemProxy.enabled = true
        state.settings.proxy.listeners = none
        await state.saveSettingsAndSyncCore()
        XCTAssertFalse(state.settings.systemProxy.enabled)

        // Terminal proxy commands & LAN IPv4 detection
        let mixed = ListenerSettings(mixed: .init(number: 7890, enabled: true))
        XCTAssertEqual(
            AppSettings.terminalProxyCommand(for: mixed, host: "127.0.0.1", shell: .fish),
            "set -gx https_proxy http://127.0.0.1:7890; set -gx http_proxy http://127.0.0.1:7890; set -gx all_proxy socks5://127.0.0.1:7890"
        )
        XCTAssertEqual(
            AppSettings.terminalProxyCommand(for: mixed, host: "192.168.1.23", shell: .powerShell),
            "$env:HTTP_PROXY=\"http://192.168.1.23:7890\"; $env:HTTPS_PROXY=\"http://192.168.1.23:7890\"; $env:ALL_PROXY=\"socks5://192.168.1.23:7890\""
        )
        XCTAssertTrue(AppSettings.isLANIPv4("192.168.1.100"))
        XCTAssertFalse(AppSettings.isLANIPv4("198.18.0.1"))
    }

    func testSourceFetcherHeadersUserAgentAndSSRFGuards() {
        let usage = SourceFetcher.parseUsageHeader(
            "upload=1024; download=2048; total=1048576; expire=1893456000")
        XCTAssertEqual(usage?.uploadBytes, 1024)
        XCTAssertEqual(usage?.downloadBytes, 2048)
        XCTAssertNil(
            SourceFetcher.parseUsageHeader("upload=1e30; download=NaN; total=99999999999999999999999"))

        XCTAssertEqual(SourceFetcher.parseUpdateIntervalHeader("12"), 720)
        XCTAssertEqual(SourceFetcher.parseUpdateIntervalHeader("999999999999999999"), 43200)
        XCTAssertNil(SourceFetcher.parseWebsiteHeader("javascript:alert(1)"))
        XCTAssertEqual(
            SourceFetcher.parseSuggestedName(
                "attachment; filename=\"fallback.yaml\"; filename*=UTF-8''%E4%B8%AD%E6%96%87.YAML"),
            "中文")
        XCTAssertEqual(
            SourceFetcher.parseSuggestedName("attachment; filename=\"ClashPro.yaml\"; filename*=UTF-8''"),
            "ClashPro")

        XCTAssertEqual(SourceFetcher.defaultUserAgent(coreVersion: nil), "clash.meta/v1.19 (ClashYuer)")
        XCTAssertEqual(
            SourceFetcher.defaultUserAgent(coreVersion: "v1.19.34"), "clash.meta/v1.19.34 (ClashYuer)")
        XCTAssertEqual(
            SourceFetcher.extractHTTPErrorDetail(from: Data(#"{"detail":"token expired"}"#.utf8)),
            "token expired")
        XCTAssertNil(
            SourceFetcher.extractHTTPErrorDetail(from: Data("<!DOCTYPE html><html></html>".utf8)))

        let socksOnly = ListenerSettings(
            mixed: .init(number: 7890, enabled: false),
            http: .init(number: 7891, enabled: false),
            socks: .init(number: 7892, enabled: true))
        let dict = SourceFetcher.resolvedProxyDictionary(
            proxyRoute: .currentCore, runningListeners: socksOnly)
        XCTAssertEqual(dict[kCFNetworkProxiesSOCKSPort as String] as? Int, 7892)

        XCTAssertTrue(SourceFetcher.isStrictLoopbackHost("127.0.0.1"))
        XCTAssertFalse(SourceFetcher.isStrictLoopbackHost("192.168.1.1"))
        for blocked in [
            "localhost.", "127.1", "0177.0.0.1", "192.168.1.1", "198.18.0.2", "2002:7f00:0001::1",
        ] {
            XCTAssertTrue(SourceFetcher.isNonPublicHost(blocked), "Expected SSRF block on \(blocked)")
        }
        XCTAssertFalse(SourceFetcher.isNonPublicHost("example.com"))
    }

    @MainActor
    func testDisplayFormattingLocalizationSemVerAndCoreHelpers() async throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let now = cal.date(
            from: DateComponents(year: 2026, month: 11, day: 26, hour: 12, minute: 0, second: 0))!
        XCTAssertEqual(
            SubscriptionDisplay.compactUpdatedAgoText(
                for: now.addingTimeInterval(-119), english: false, now: now, calendar: cal), "1分钟前")
        XCTAssertEqual(
            SubscriptionDisplay.compactUpdatedAgoText(
                for: now.addingTimeInterval(-(5 * 86_400 + 3600)), english: true, now: now, calendar: cal),
            "5d ago")
        XCTAssertEqual(
            SubscriptionDisplay.remainingPercent(
                for: SubscriptionUsage(uploadBytes: 1, downloadBytes: 0, totalBytes: 500_000_000)), 99)
        let extremeUsage = SubscriptionUsage(uploadBytes: .max, downloadBytes: .max, totalBytes: .max)
        XCTAssertEqual(SubscriptionDisplay.clampedUsedBytes(for: extremeUsage), .max)
        XCTAssertEqual(L10n.formatBytes(2 * 1024 * 1024 * 1024 * 1024), "2.00 TB")

        for key in ["ui.noProxyGroups", "core.installFirst", "sources.selectFirst", "toast.dnsCleared"] {
            XCTAssertNotEqual(L10n.text(key, language: .simplifiedChinese), key)
            XCTAssertNotEqual(L10n.text(key, language: .english), key)
        }

        XCTAssertTrue(CoreVersionComparator.isVersion("v1.20.0-alpha.10", newerThan: "v1.20.0-alpha.2"))
        XCTAssertTrue(CoreVersionComparator.isVersion("v1.20.0", newerThan: "v1.20.0-rc.1"))
        XCTAssertFalse(CoreVersionComparator.isVersion("not-a-version", newerThan: "v1.19.0"))

        XCTAssertEqual(POSIXSpawn.decodeWaitStatus(1 << 8), 1)
        XCTAssertEqual(POSIXSpawn.decodeWaitStatus(SIGKILL), -Int32(SIGKILL))

        // CoreOperationCoordinator aborted sync detection
        let coordinator = CoreOperationCoordinator()
        XCTAssertTrue(coordinator.tryAcquire())
        let waiter = Task { @MainActor in
            await coordinator.enqueueAndAwaitSync(
                skipIfUnchanged: true, silent: false, showErrorToast: false)
        }
        await Task.yield()
        coordinator.release()
        expectEqual(await waiter.value, CoreOperationCoordinator.abortedSyncError)
    }

    @MainActor
    func testTelemetryObservationIsolationLivePreviewIconsAndUIHelpers() async throws {
        let storage = makeTempStorage()
        try storage.ensureDirectories()
        let state = AppState(storage: storage)

        // 1. Fine-grained @Observable isolation & idle telemetry deduplication
        final class Flag: @unchecked Sendable { var fired = false }
        func observe<T>(_ value: () -> T) -> Flag {
            let flag = Flag()
            _ = withObservationTracking(value, onChange: { flag.fired = true })
            return flag
        }
        let langFlag = observe { state.language }
        state.subscriptions.append(Subscription(name: "Sub-1", kind: .local))
        XCTAssertFalse(langFlag.fired)

        let coreStateFlag = observe { state.coreState }
        state.proxySession.groups = [ProxyGroup(name: "Proxy", type: "Selector", nodes: [])]
        state.coreUpgrader.latestRelease = CoreReleaseInfo(
            version: "v1.20.0",
            asset: .init(downloadURL: URL(fileURLWithPath: "/unused"), expectedSize: 0, expectedSHA256: nil))
        XCTAssertFalse(coreStateFlag.fired)

        for _ in 0..<40 { state.telemetry.ingestTrafficSample(.zero) }
        let idleTraffic = observe { state.telemetry.traffic }
        state.telemetry.ingestTrafficSample(.zero)
        XCTAssertFalse(idleTraffic.fired)

        state.telemetry.ingestMemorySample(MemorySample(inUseBytes: 20 * 1024 * 1024, limitBytes: nil))
        let idleMem = observe { state.telemetry.memory }
        state.telemetry.ingestMemorySample(MemorySample(inUseBytes: 20 * 1024 * 1024 + 4096, limitBytes: nil))
        XCTAssertFalse(idleMem.fired)

        // 2. LogRingBuffer partial-fill reset safety & TelemetryStore log throttling / clear generation
        var ring = LogRingBuffer<Int>(capacity: 32)
        for v in 1...5 { ring.append(v) }
        ring.removeAll()
        for _ in 0..<40 {
            ring.append(0)
            XCTAssertTrue(ring.allSatisfy { $0 == 0 })
        }
        XCTAssertEqual(ring.count, 32)

        let telemetry = TelemetryStore()
        telemetry.isLogsWindowOpen = true
        for i in 0..<260 { telemetry.appendLog(.info, "entry-\(i)", source: "app", storage: storage) }
        telemetry.isLogsWindowOpen = false
        XCTAssertEqual(telemetry.effectiveLogStreamLevel(configuredLevel: .info, isRunning: true), .warning)
        telemetry.trimLogsWhenWindowClosed(keepCount: 200)
        XCTAssertEqual(telemetry.logs.count, 200)
        telemetry.appendLog(.info, "queued-core-log", source: "core", storage: storage)
        telemetry.clearDisplayedLogs()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(telemetry.logs.isEmpty)

        // 3. Bounded provider read & live unsaved draft ConfigPreviewReader
        let binURL = storage.runtimeDir.appendingPathComponent("sample.bin")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x00]).write(to: binURL)
        let binaryPreview = ConfigPreviewReader.loadBoundedProviderContent(
            url: binURL, format: nil, maxBytes: 1024, english: true)
        XCTAssertEqual(binaryPreview?.isMonospaced, false)

        state.subscriptions.removeAll()
        try await state.addLocalSubscription(
            name: "PreviewSub",
            yaml: "proxies: []\nproxy-groups: []\nrules:\n  - MATCH,DIRECT\n")
        let subID = try XCTUnwrap(state.subscriptions.first?.id)
        var draftSettings = state.settings
        draftSettings.controller.secret = "draft-secret-999"
        let livePreview = await ConfigPreviewReader.readSubscriptionPreview(
            id: subID,
            state: state,
            context: SubscriptionPreviewContext(
                inlineOverrideYAML: "+rules:\n  - DOMAIN,inline.example,DIRECT\n",
                settings: draftSettings))
        XCTAssertTrue(livePreview.compiledText.contains("draft-secret-999"))
        XCTAssertTrue(livePreview.compiledText.contains("DOMAIN,inline.example,DIRECT"))

        // 4. GroupIconCache PNG downsampling & SVG rasterization + StatusItem template image cache
        let bigRep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 256, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)!
        let pngData = try XCTUnwrap(bigRep.representation(using: .png, properties: [:]))
        let (thumb, decodedBytes) = try XCTUnwrap(
            GroupIconCache.decodeDownsampledIcon(pngData, maxPixelSize: 32))
        XCTAssertLessThanOrEqual(thumb.size.width, 32)
        XCTAssertLessThanOrEqual(decodedBytes, 32 * 32 * 8)
        let svgData = Data(
            #"<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64"><circle cx="32" cy="32" r="28"/></svg>"#
                .utf8)
        XCTAssertNotNil(GroupIconCache.decodeDownsampledIcon(svgData, maxPixelSize: 32))

        let t1 = StatusItemContentView.makeTemplateStatusImage(
            style: .iconAndSpeed, spec: ("ClashYuerRunning", 1.0), upText: "1 KB/s", downText: "2 MB/s")
        let t2 = StatusItemContentView.makeTemplateStatusImage(
            style: .iconAndSpeed, spec: ("ClashYuerRunning", 1.0), upText: "1 KB/s", downText: "2 MB/s")
        XCTAssertTrue(t1.isTemplate)
        XCTAssertTrue(t1 === t2)

        // 5. FloatingToastController Notch-safe target frame & reportError toast isolation
        state.reportError(AppError.coreProcessFailed("Settings local error"), showToast: false)
        XCTAssertNil(state.activeToast)
        let screenRect = NSRect(x: 0, y: 0, width: 1512, height: 982)
        let fullScreenFrame = FloatingToastController.targetPanelFrame(
            panelSize: NSSize(width: 260, height: 72),
            screenFrame: screenRect, visibleFrame: screenRect, topSafeInset: 38)
        XCTAssertEqual(
            fullScreenFrame.maxY - FloatingToastMetrics.topShadowPad,
            screenRect.maxY - 38 - FloatingToastMetrics.topMarginBelowMenuBar,
            accuracy: 1.0)

        // 6. CodeEditorTextView programmatic replacement clears UndoManager & respects IME marked text
        let editor = CodeEditorTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 180))
        editor.allowsUndo = true
        editor.string = String(repeating: "a", count: 80)
        editor.setSelectedRange(NSRange(location: 6, length: 40))
        NativeYAMLEditor.applyProgrammaticText("hello🔥world", to: editor)
        XCTAssertEqual(editor.selectedRange().location, 5)
        XCTAssertFalse(editor.undoManager?.canUndo == true)
        var escCount = 0
        editor.onEscape = { escCount += 1 }
        editor.setMarkedText(
            "ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: editor.selectedRange())
        editor.cancelOperation(nil)
        XCTAssertEqual(escCount, 0)
        editor.unmarkText()
        editor.cancelOperation(nil)
        XCTAssertEqual(escCount, 1)

        // 7. Scheduler parks on zero auto-update subs, enforces 5m -> 15m -> 60m backoff, & resets on success
        state.startSubscriptionScheduler()
        XCTAssertFalse(state.subscriptionScheduler.isScheduledForTesting)
        let sched = SubscriptionScheduler()
        let baseNow = Date(timeIntervalSince1970: 1_700_000_000)
        let dueSub = Subscription(
            name: "Auto", kind: .remote, url: URL(string: "https://example.invalid/s"),
            autoUpdateEnabled: true, autoUpdateIntervalMinutes: 1,
            updatedAt: baseNow.addingTimeInterval(-600))
        XCTAssertNil(sched.nextDueDate(for: Subscription(name: "Manual", kind: .local)))
        for minutes: TimeInterval in [5, 15, 60] {
            sched.recordFailure(id: dueSub.id, now: baseNow)
            XCTAssertEqual(sched.nextDueDate(for: dueSub), baseNow.addingTimeInterval(minutes * 60))
        }
        sched.recordSuccess(id: dueSub.id)
        XCTAssertEqual(sched.nextDueDate(for: dueSub), dueSub.updatedAt.addingTimeInterval(60))
        let replacementRan = expectation(description: "Replacement auto-refresh started")
        sched.start(subscriptionsProvider: { [dueSub] }, isShuttingDown: { false }) { _ in
            sched.start(subscriptionsProvider: { [dueSub] }, isShuttingDown: { false }) { _ in
                replacementRan.fulfill()
            }
        }
        await fulfillment(of: [replacementRan], timeout: 2)
        XCTAssertTrue(sched.isScheduledForTesting)
        sched.stop()

        // 8. ConfigPreviewReader rejects path-traversal provider paths & handles missing subscription IDs
        XCTAssertNotNil(
            ConfigPreviewReader.resolveSandboxedProviderURL("sample.bin", runtimeDir: storage.runtimeDir))
        XCTAssertNil(
            ConfigPreviewReader.resolveSandboxedProviderURL(
                "../../etc/passwd", runtimeDir: storage.runtimeDir))
        let missingSubPreview = await ConfigPreviewReader.readSubscriptionPreview(id: UUID(), state: state)
        XCTAssertTrue(
            missingSubPreview.compiledText.contains("not found")
                || missingSubPreview.compiledText.contains("未找到"))
    }

    @MainActor
    func testTunFailureStopsCoreAndPublishesErrorWithoutToast() async throws {
        let state = AppState(storage: makeTempStorage())
        state.helperState.testingReadyOverride = true
        var presentedErrors: [String] = []
        state.onNativeError = { _, message, _ in presentedErrors.append(message) }
        defer { Task { @MainActor in await state.shutdown() } }

        try await state.installMockCoreOnFreePorts(options: .init(failTunValidateWithConflict: true))
        try await state.addLocalSubscription(name: "TunSub", yaml: "mode: rule\nrules:\n  - MATCH,DIRECT\n")
        await state.startCore()
        let initialPID = try XCTUnwrap(state.coreState.runningInfo?.pid)
        state.dismissToast()
        let toastIDBeforeTun = state.activeToast?.id

        await state.setTunEnabled(true)
        XCTAssertEqual(state.activeToast?.id, toastIDBeforeTun)
        XCTAssertFalse(state.settings.tunEnabled)
        XCTAssertFalse(state.coreState.isRunning)
        XCTAssertNotEqual(Darwin.kill(initialPID, 0), 0)

        XCTAssertEqual(presentedErrors, [try XCTUnwrap(state.lastError)])
    }

    @MainActor
    func testCopyableNativeErrorReleasesStandaloneAndSheetAlerts() async throws {
        let activationPolicy = NSApplication.shared.activationPolicy()
        let pasteboard = NSPasteboard.withUniqueName()
        let state = AppState(storage: makeTempStorage())
        state.settings.general.language = .english
        let controller = HelperPromptController(state: state, pasteboard: pasteboard)
        let host = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 240), styleMask: [.titled, .closable],
            backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        controller.install()
        defer {
            controller.shutdown()
            host.close()
            pasteboard.releaseGlobally()
        }

        for attached in [false, true] {
            if attached { host.orderFront(nil) }
            let source = WeakWindowBox(attached ? host : nil)
            let message =
                attached
                ? String(repeating: "Validation failed at line 2.\n", count: 50) + "保留原始细节。"
                : "Core start failed.\n端口已被占用。"

            for copy in [false, true] {
                pasteboard.clearContents()
                XCTAssertTrue(pasteboard.setString("previous contents", forType: .string))
                let changeCount = pasteboard.changeCount
                NativeErrorContext.$window.withValue(source) { state.presentNativeError(message) }
                try await assertEventually(controller.panelWindow?.isVisible == true)

                weak var closedAlert: NSAlert?
                try autoreleasepool {
                    let alert = try XCTUnwrap(controller.presentedAlertForTesting)
                    closedAlert = alert
                    XCTAssertEqual(alert.window.sheetParent === host, attached)
                    XCTAssertEqual(alert.accessoryView is NSScrollView, attached)
                    let copyButton = try XCTUnwrap(alert.buttons.first { $0.title == "Copy Error" })
                    XCTAssertTrue(copyButton.keyEquivalent.isEmpty)
                    if copy {
                        copyButton.performClick(nil)
                    } else if attached {
                        host.endSheet(alert.window, returnCode: .cancel)
                    } else {
                        alert.window.close()
                    }
                }
                try await assertEventually(controller.panelWindow == nil && closedAlert == nil)
                XCTAssertNil(host.attachedSheet)
                XCTAssertEqual(pasteboard.string(forType: .string), copy ? message : "previous contents")
                if !copy { XCTAssertEqual(pasteboard.changeCount, changeCount) }
                XCTAssertEqual(NSApp.activationPolicy(), activationPolicy)
            }
        }
        let queuedErrors = ["Open alert", "Core failed", "Subscription refresh failed"]
        for message in queuedErrors { state.presentNativeError(message) }
        for message in queuedErrors {
            try XCTUnwrap(controller.presentedAlertForTesting).buttons[1].performClick(nil)
            XCTAssertEqual(pasteboard.string(forType: .string), message)
        }
        await state.shutdown()
    }

    @MainActor
    func testSubscriptionRefreshZeroFlickerInvariants() async throws {
        let storage = makeTempStorage()
        let validateLogURL = storage.rootURL.appendingPathComponent("validate-count.log")
        let server = try await TestLoopbackHTTPServer.start()
        defer { server.stop() }
        let yamlV1 = MockMihomoBinary.subscription(nodes: ["HK-01", "JP-02"])
        func serveCurrent(subscriptionUsage: String) {
            server.setRoute(
                "/sub.yaml", body: Data(yamlV1.utf8), headers: ["Subscription-Userinfo": subscriptionUsage])
        }
        serveCurrent(subscriptionUsage: "upload=100; download=200; total=10000")

        let state = AppState(storage: storage)
        defer { Task { @MainActor in await state.shutdown() } }
        try await state.installMockCoreOnFreePorts(options: .init(validateLogURL: validateLogURL))
        try await state.addRemoteSubscription(
            name: "ZeroFlickerSub", url: server.url(for: "/sub.yaml"), proxyRoute: .direct)
        let subID = try XCTUnwrap(state.subscriptions.first?.id)

        state.isPopoverVisible = true
        await state.startCore()
        let initialPID = try XCTUnwrap(state.coreState.runningInfo?.pid)
        await state.proxySession.selectProxy(group: "Proxy", proxy: "JP-02")

        try? FileManager.default.removeItem(at: validateLogURL)
        serveCurrent(subscriptionUsage: "upload=512; download=1024; total=10000")

        let busyChanged = Mutex(false)
        withObservationTracking {
            _ = state.isCoreLifecycleBusy
        } onChange: {
            busyChanged.withLock { $0 = true }
        }
        func refresh() async -> String? {
            await state.refreshSubscription(subID).error
        }
        expectEqual(await refresh(), nil)
        await Task.yield()
        XCTAssertFalse(busyChanged.withLock { $0 })
        XCTAssertEqual(state.coreState.runningInfo?.pid, initialPID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: validateLogURL.path))

        state.telemetry.memory = MemorySample(inUseBytes: 70_000_000, limitBytes: nil)
        state.telemetry.ingestTrafficSample(TrafficSample(uploadBytesPerSec: 1024, downloadBytesPerSec: 4096))
        @MainActor
        final class RestartProbe {
            var active = true
            var invalidSamples: [String] = []
            func observe(_ state: AppState) {
                guard active else { return }
                withObservationTracking {
                    if state.isCoreVisuallyActive {
                        if state.telemetry.memory.inUseBytes == 0 { invalidSamples.append("zero memory") }
                        if state.telemetry.trafficHistory.isEmpty { invalidSamples.append("empty history") }
                    }
                    if state.proxySession.groups.first(where: { $0.name == "Proxy" })?.selected == "HK-01" {
                        invalidSamples.append("selection reset")
                    }
                } onChange: { [weak self, weak state] in
                    Task { @MainActor in if let state { self?.observe(state) } }
                }
            }
        }
        let probe = RestartProbe()
        probe.observe(state)
        let yamlV2 = MockMihomoBinary.subscription(nodes: ["HK-01", "JP-02", "SG-03"])
        server.setRoute("/sub.yaml", body: Data(yamlV2.utf8))
        expectEqual(await refresh(), nil)
        await Task.yield()
        probe.active = false
        XCTAssertNotEqual(state.coreState.runningInfo?.pid, initialPID)
        XCTAssertEqual(probe.invalidSamples, [])
        XCTAssertEqual(state.proxySession.groups.first { $0.name == "Proxy" }?.selected, "JP-02")
    }
}
