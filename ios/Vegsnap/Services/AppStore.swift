import Foundation
import SwiftUI
import UIKit
import CryptoKit

@MainActor @Observable final class AppStore {
    let engine: CoreEngine
    let files: FileStore
    let inboxDirectory: URL?
    struct Draft: Codable { var id: String; var input: CheckInput; var photos: [String] }
    let hosted: HostedAIConnection
    let chatGPT = ChatGPTConnection()
    var switchingChatGPT = false
    var disconnectingHosted = false
    var hiddenReplies: Set<String> = []
    var settings: Settings
    var history: [SavedCheck]
    var jobs: [CheckJob]
    var draftID: String
    var draft: CheckInput
    var draftPhotos: [String]
    var selectedTab: String
    var selectedResult: SavedCheck?
    var error: String?
    var packs: [PackInfo] = []
    var catalog: [PackDescriptor] = []
    var packBusy = false
    private var tasks: [String: Task<Void, Never>] = [:]
    private var packTask: Task<Void, Never>?
    private var chatGPTTask: Task<Void, Never>?
    private var backgroundID: UIBackgroundTaskIdentifier = .invalid
    private var savedFallbackCountry: String
    /// ID of the result to check again once browser verification has finished.
    private var hostedRecheck: String?

    init(root: URL? = nil, inboxDirectory: URL? = nil) throws {
        self.inboxDirectory = inboxDirectory ?? FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.app.vegsnap.ios")
        files = try FileStore(root: root)
        engine = try CoreEngine()
        hosted = try HostedAIConnection(configuration: ServiceConfiguration.load("hosted-ai"))
        var loadedSettings: Settings = try files.read("settings.json") ?? Settings()
        // Releases before 20 MB packs saved the now frozen catalog.json default; those installs follow the weekly catalog instead.
        if loadedSettings.catalogURL == "https://github.com/D3SOX/vegsnap/releases/download/offline-data/catalog.json" { loadedSettings.catalogURL = Settings().catalogURL }
        settings = loadedSettings
        savedFallbackCountry = loadedSettings.defaultCountry
        history = try files.read("history.json") ?? []
        jobs = try files.read("queue.json") ?? []
        let saved: Draft? = try files.read("draft.json")
        draftID = saved?.id ?? UUID().uuidString
        draft = saved?.input ?? CheckInput(category: loadedSettings.defaultCategory, market: loadedSettings.defaultCountry, locale: language)
        draftPhotos = saved?.photos ?? []
        selectedTab = loadedSettings.startTab == "last" ? loadedSettings.lastTab : loadedSettings.startTab
        let completedIDs = Set(history.map(\.id))
        let pendingJobs = jobs.filter { !completedIDs.contains($0.id) }
        if pendingJobs.count != jobs.count { try files.save(pendingJobs, "queue.json") }
        jobs = pendingJobs
        // Interrupted work requires an explicit retry, so relaunch never silently resends photos.
        for i in jobs.indices where !["failed", "cancelled"].contains(jobs[i].status) { jobs[i].status = "interrupted" }
        engine.progress = { [weak self] id, stage in self?.setStatus(id, stage) }
        hiddenReplies = try files.read("hidden-replies.json") ?? []
        chatGPT.loadStatus()
        hosted.onConnected = { [weak self] in
            guard let self, let id = hostedRecheck else { return }
            hostedRecheck = nil
            // Read it again: the result may have been corrected or deleted during verification.
            if let saved = history.first(where: { $0.id == id }) { recheck(saved) }
        }
        try reloadPacks()
    }
    var locale: String { settings.language == "system" ? language : settings.language }
    func report(_ error: Error) { if !(error is CancellationError) { self.error = error.localizedDescription } }
    func saveSettings() {
        do {
            try files.save(settings, "settings.json")
            if settings.defaultCountry != savedFallbackCountry && draft.autoMarket == nil && !draftSubmitted && draft.market == savedFallbackCountry {
                draft.market = settings.defaultCountry; saveDraft()
            }
            savedFallbackCountry = settings.defaultCountry
        } catch { report(error) }
    }
    func updateProductMarket(_ id: String, market: String) throws {
        guard ProductCountry.isValid(market) else { throw AppError(L("Enter a two-letter country code.")) }
        guard !jobs.contains(where: { $0.id == id }), let index = history.firstIndex(where: { $0.id == id }) else { throw AppError(L("This result is unavailable or has a check in progress.")) }
        var next = history
        next[index].result = next[index].originalAnalysis
        next[index].communityOriginal = nil
        next[index].result.identity.market = market
        next[index].result.identity.marketSource = "manual"
        next[index].input?.market = market
        next[index].input?.autoMarket = false
        try files.save(next, "history.json")
        history = next
        if selectedResult?.id == id { selectedResult = next[index] }
    }
    func cacheCommunityResult(_ source: SavedCheck, result: CheckResult) throws {
        guard let index = history.firstIndex(where: { $0.id == source.id }),
              try history[index].communityCacheKey() == source.communityCacheKey() else { return }
        var next = history
        next[index].result = result
        next[index].communityOriginal = source.originalAnalysis
        if try result.communityCacheKey() == source.originalAnalysis.communityCacheKey() { next[index].communityOriginal = nil }
        guard try next[index].communityCacheKey() != source.communityCacheKey() else { return }
        try files.save(next, "history.json")
        history = next
        if selectedResult?.id == source.id { selectedResult = next[index] }
    }
    func saveDraft() {
        do { try files.save(Draft(id: draftID, input: draft, photos: draftPhotos), "draft.json") } catch { report(error) }
    }
    func importPhoto(for draftID: String, load: () async throws -> Data?) async throws {
        guard self.draftID == draftID else { return }
        try Task.checkCancellation()
        let data = try await load()
        try Task.checkCancellation()
        guard self.draftID == draftID, let data else { return }
        try addPhoto(data)
    }
    func addPhoto(_ data: Data) throws {
        guard draftPhotos.count < 3 else { throw AppError(L("Use at most three photos.")) }
        let clean = try PhotoProcessor.sanitize(data)
        let name = UUID().uuidString + ".jpg"
        try files.saveData(clean, name)
        do { try replaceDraft(draft, photos: draftPhotos + [name]) }
        catch { try? files.remove(name); throw error }
    }
    private func replaceDraft(_ input: CheckInput, photos: [String], id: String? = nil) throws {
        let nextID = id ?? draftID
        try files.save(Draft(id: nextID, input: input, photos: photos), "draft.json")
        draftID = nextID; draft = input; draftPhotos = photos
    }
    func removePhoto(_ name: String) {
        do { try replaceDraft(draft, photos: draftPhotos.filter { $0 != name }); cleanPhotos() }
        catch { report(error) }
    }
    func clearDraft() {
        do {
            try replaceDraft(CheckInput(category: settings.defaultCategory, market: settings.defaultCountry, locale: locale), photos: [], id: UUID().uuidString)
            cleanPhotos(); consumeInbox()
        } catch { report(error) }
    }
    var draftSubmitted: Bool { jobs.contains { $0.id == draftID } || history.contains { $0.id == draftID } }
    @discardableResult func enqueue(input supplied: CheckInput? = nil, photos suppliedPhotos: [String]? = nil, previousID: String? = nil) -> Bool {
        do {
            guard supplied != nil || !draftSubmitted else { return false }
            // Persist the identity before accepting this draft into the queue.
            if supplied == nil { try files.save(Draft(id: draftID, input: draft, photos: draftPhotos), "draft.json") }
            guard (settings.connection != "chatgpt" || !switchingChatGPT) && (settings.connection != "hosted" || !disconnectingHosted) else { return false }
            var input = supplied ?? draft; input.locale = locale
            if input.autoMarket == nil && settings.automaticCountry { input.autoMarket = true }
            if supplied != nil && input.autoMarket != false { input.market = settings.defaultCountry }
            guard ProductCountry.isValid(input.market) else { throw AppError(L("Enter a two-letter country code.")) }
            let photos = suppliedPhotos ?? draftPhotos
            guard input.hasContent || !photos.isEmpty else { return false }
            guard input.text.utf16.count <= 30_000, input.name.utf16.count <= 300, input.brand.utf16.count <= 300 else { throw AppError(L("Text exceeds the input limit.")) }
            if !input.barcode.isEmpty {
                let code: String? = try engine.call("barcode", input.barcode)
                guard let code else { throw AppError(L("Check the barcode digits and checksum.")) }; input.barcode = code
            }
            input.images = nil
            var job = CheckJob(input: input, photos: photos, settings: settings, accountID: settings.connection == "chatgpt" ? chatGPT.selectedAccount : nil)
            job.previousID = previousID
            if supplied == nil { job.id = draftID }
            let nextJobs = jobs + [job]
            try files.save(nextJobs, "queue.json"); jobs = nextJobs
            if supplied == nil { clearDraft() }
            schedule()
            return true
        } catch { report(error); return false }
    }
    func schedule() {
        for job in jobs where job.status == "queued" && tasks.count < settings.parallelChecks && !(switchingChatGPT && job.settings.connection == "chatgpt") {
            setStatus(job.id, "evaluating")
            tasks[job.id] = Task { [weak self] in await self?.run(job) }
        }
    }
    private func run(_ job: CheckJob) async {
        defer { tasks.removeValue(forKey: job.id); schedule(); endBackgroundIfIdle(); if !Task.isCancelled && job.settings.connection == "hosted" && !settings.offline { hosted.refresh() } }
        do {
            var input = job.input
            let photos = try job.photos.map { try Data(contentsOf: files.url($0)) }
            var config = job.settings
            input.autoMarket = input.autoMarket ?? config.automaticCountry
            config.offline = config.offline || settings.offline
            guard config.connection != "chatgpt" || job.accountID == chatGPT.selectedAccount else { throw AppError(L("The account changed. Start a new check.")) }
            config.aiEnabled = connectionReady(config)
            if config.connection == "chatgpt" { config.model = config.chatGPTModel }
            if config.connection == "hosted" { config.model = hosted.configuration.model ?? "" }
            if config.connection != "hosted" && config.vision { config.vision = try engine.acceptsImages(config.model, metadata: config.connection == "chatgpt" ? chatGPT.modelMetadata[config.model] : nil) }
            if config.vision { input.images = photos.map { "data:image/jpeg;base64," + $0.base64EncodedString() } }
            // A photograph-only check must reach the decision engine even with AI vision disabled.
            let photoWithoutVision = input.images == nil && !photos.isEmpty && !input.hasContent
            if photoWithoutVision { input.name = L("Photo check"); config.aiEnabled = false }
            let token: String
            if config.aiEnabled && !config.offline && !config.model.isEmpty {
                if config.connection == "chatgpt" { token = ""; config.baseUrl = "https://api.openai.com/v1" }
                else if config.connection == "hosted" { token = hosted.token }
                else { token = try Keychain.read(config.baseUrl) }
            } else { token = "" }
            var result = try await engine.check(id: job.id, input: input, settings: config, token: token)
            if !photos.isEmpty && !result.usedAI && result.outcome == .uncertain {
                do {
                    setStatus(job.id, "ocr")
                    var text = ""
                    for photo in photos {
                        try Task.checkCancellation()
                        let recognized = try await PhotoProcessor.recognize(photo, languages: config.ocrLanguages)
                        text += recognized.text + "\n"
                        if input.barcode.isEmpty, let barcode = recognized.barcode, let normalized: String = try engine.call("barcode", barcode) {
                            input.barcode = normalized
                            var local = config; local.aiEnabled = false
                            let additional = try await engine.check(id: job.id, input: input, settings: local, token: "")
                            struct Merge: Encodable { var original: CheckResult; var additional: CheckResult; var locale: String }
                            result = try engine.call("merge", Merge(original: result, additional: additional, locale: input.locale))
                        }
                    }
                    struct OCR: Encodable { var result: CheckResult; var input: CheckInput; var text: String }
                    result = try engine.call("mergeOCR", OCR(result: result, input: job.input, text: text))
                } catch is CancellationError { throw CancellationError() }
                catch {
                    try Task.checkCancellation()
                    result.warnings.append(L("Local text recognition also failed; earlier evidence has been kept."))
                }
            }
            if photoWithoutVision && result.aiStatus == "disabled" { result.aiStatus = "vision_disabled" }
            // The refused session is confirmed before the next check decides whether to use AI.
            if config.connection == "hosted" && result.aiError?.code == "authentication" { hosted.refresh() }
            if job.input.autoMarket == nil && !config.automaticCountry { result.identity.marketSource = "fallback" }
            try Task.checkCancellation()
            let name = (result.identity.name ?? job.input.name).trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { result.title = name }
            else if !job.input.text.isEmpty { result.title = String(job.input.text.prefix(80)) }
            let saved = try complete(SavedCheck(id: result.id, result: result, input: job.input, photos: job.photos), jobID: job.id)
            if selectedTab == "check" && selectedResult == nil { selectedResult = saved }
        } catch is CancellationError { setStatus(job.id, "cancelled") }
        catch {
            if Task.isCancelled { setStatus(job.id, "cancelled") }
            else { setStatus(job.id, "failed", error: error.localizedDescription) }
        }
    }
    @discardableResult func complete(_ result: SavedCheck, jobID: String) throws -> SavedCheck {
        // The core generates its own result ID; completion must retain the queue's identity.
        var saved = result; saved.id = jobID; saved.result.id = jobID
        if let previousID = jobs.first(where: { $0.id == jobID })?.previousID,
           let previous = history.first(where: { $0.id == previousID }) {
            struct Research: Encodable { var result: CheckResult; var previous: CheckResult }
            saved.result = try engine.call("retainResearch", Research(result: saved.result, previous: previous.originalAnalysis))
        }
        let nextHistory = [saved] + history.filter { $0.id != saved.id }
        try files.save(nextHistory, "history.json")
        history = nextHistory
        // A failure here leaves the job available for cleanup, without resending it.
        let nextJobs = jobs.filter { $0.id != jobID }
        try files.save(nextJobs, "queue.json")
        jobs = nextJobs
        return saved
    }
    func setStatus(_ id: String, _ status: String, error: String? = nil) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[index].status = status; jobs[index].error = error
        do { try files.save(jobs, "queue.json") } catch { report(error) }
    }
    func cancel(_ id: String) { if let task = tasks[id] { task.cancel() } else { setStatus(id, "cancelled") } }
    func retry(_ id: String) {
        if history.contains(where: { $0.id == id }) {
            let nextJobs = jobs.filter { $0.id != id }
            do { try files.save(nextJobs, "queue.json"); jobs = nextJobs } catch { report(error) }
            return
        }
        guard tasks[id] == nil, !switchingChatGPT, !disconnectingHosted, let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        var nextJobs = jobs
        nextJobs[index].settings = settings; nextJobs[index].accountID = settings.connection == "chatgpt" ? chatGPT.selectedAccount : nil
        nextJobs[index].status = "queued"; nextJobs[index].error = nil
        do { try files.save(nextJobs, "queue.json"); jobs = nextJobs; schedule() }
        catch { report(error) }
    }
    func removeJob(_ id: String) {
        cancel(id)
        let remaining = jobs.filter { $0.id != id }
        do { try files.save(remaining, "queue.json"); jobs = remaining; cleanPhotos() }
        catch { report(error) }
    }
    func delete(_ ids: Set<String>) {
        let next = history.filter { !ids.contains($0.id) }
        do { try files.save(next, "history.json"); history = next; cleanPhotos() } catch { report(error) }
    }
    func cleanPhotos() {
        let keep = Set(draftPhotos + history.flatMap(\.photos) + jobs.flatMap(\.photos))
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: files.root.path) else { return }
        for name in names where name.hasSuffix(".jpg") && !keep.contains(name) { try? files.remove(name) }
    }
    func importHistory(_ data: Data) throws {
        let imported = try HistoryTransfer.parse(data)
        var next = history
        for result in imported where !next.contains(where: { $0.id == result.id }) { next.append(SavedCheck(id: result.id, result: result, input: nil, photos: [])) }
        next = next.map { (check: $0, date: HistoryTransfer.parseDate($0.result.checkedAt) ?? .distantPast) }
            .sorted { $0.date > $1.date }.map(\.check)
        try files.save(next, "history.json"); history = next
    }
    func exportHistory() throws -> Data {
        let tooLarge = AppError(L("History is too large to export (maximum 1,000 results and 5 MB). No file was created."))
        guard history.count <= HistoryTransfer.resultLimit else { throw tooLarge }
        let data = try HistoryDocument(results: history.map(\.originalAnalysis)).jsonData()
        guard data.count <= HistoryTransfer.byteLimit else { throw tooLarge }
        return data
    }
    func enterBackground() {
        guard !tasks.isEmpty, backgroundID == .invalid else { return }
        backgroundID = UIApplication.shared.beginBackgroundTask(withName: "Finish product checks") { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.stopNetworkWork()
                self.endBackground()
            }
        }
    }
    private func endBackgroundIfIdle() { if tasks.isEmpty { endBackground() } }
    private func endBackground() { if backgroundID != .invalid { UIApplication.shared.endBackgroundTask(backgroundID); backgroundID = .invalid } }

    func connectionReady(_ config: Settings) -> Bool {
        guard !config.offline else { return false }
        switch config.connection {
        case "hosted": return hosted.ready
        case "chatgpt": return chatGPT.connected && !config.chatGPTModel.isEmpty && !switchingChatGPT
        case "api":
            struct Provider: Encodable { var baseUrl: String; var model: String }
            guard !config.model.isEmpty, (try? engine.call("provider", Provider(baseUrl: config.baseUrl, model: config.model), as: Bool.self)) == true else { return false }
            return !((try? Keychain.read(config.baseUrl)) ?? "").isEmpty || ["localhost", "127.0.0.1", "[::1]", "::1"].contains(URL(string: config.baseUrl)?.host ?? "")
        default: return false
        }
    }
    func stopConnection(_ connection: String) async {
        let ids = jobs.filter { $0.settings.connection == connection }.map(\.id)
        let running = ids.compactMap { tasks[$0] }
        for id in ids { cancel(id) }
        for task in running { await task.value }
    }
    func cancelChatGPT() { chatGPTTask?.cancel(); chatGPT.cancel() }
    func changeChatGPT(_ action: @escaping @MainActor () async throws -> Void) async {
        guard !switchingChatGPT else { return }; switchingChatGPT = true
        defer { chatGPTTask = nil; switchingChatGPT = false; chatGPT.loadStatus(); schedule() }
        let task = Task {
            await stopConnection("chatgpt")
            do { try await ChatGPTConnection.finishRefreshing(); try Task.checkCancellation(); try await action() }
            catch { if !Task.isCancelled { report(error) } }
        }
        chatGPTTask = task
        await task.value
    }
    func connectChatGPT(clientID: String? = nil, newAccount: Bool = false) async {
        guard !settings.offline else { return }
        await changeChatGPT { [self] in
            try await chatGPT.signIn(clientID: clientID, newAccount: newAccount)
            try Task.checkCancellation()
            let models = try await chatGPT.models()
            try Task.checkCancellation()
            settings.chatGPTModel = ChatGPTConnection.preferredModel(current: settings.chatGPTModel, available: models)
            saveSettings()
        }
    }
    func connectHosted(recheck id: String? = nil) {
        hostedRecheck = id; hosted.connect()
    }
    func recheck(_ saved: SavedCheck) {
        if enqueue(input: saved.input ?? saved.result.retryInput, photos: saved.photos, previousID: saved.id) {
            selectedResult = nil
            selectedTab = "check"
        }
    }
    func disconnectHosted() async {
        guard !disconnectingHosted else { return }; disconnectingHosted = true; hostedRecheck = nil
        defer { disconnectingHosted = false }
        hosted.cancel(); await stopConnection("hosted")
        do { try hosted.disconnect(offline: settings.offline) } catch { report(error) }
    }
    func hideReply(_ id: String) {
        var next = hiddenReplies; next.insert(id)
        do { try files.save(next, "hidden-replies.json"); hiddenReplies = next } catch { report(error) }
    }
    func restoreReplies() {
        do { try files.save(Set<String>(), "hidden-replies.json"); hiddenReplies = [] } catch { report(error) }
    }

    func reloadPacks() throws {
        let names: [String] = try files.read("packs.json") ?? []
        let raw = try names.map { String(decoding: try Data(contentsOf: files.url($0)), as: UTF8.self) }
        _ = try engine.callRaw("snapshots", json: "[" + raw.joined(separator: ",") + "]")
        packs = try engine.call("packs", "")
    }
    func importPack(_ data: Data) throws {
        guard data.count <= 20_000_000 else { throw AppError(L("Offline packs must be smaller than 20 MB.")) }
        let validated = try engine.callRaw("snapshot", json: String(decoding: data, as: UTF8.self))
        struct Header: Decodable { var region: String; var generatedAt: String }
        let header = try JSONDecoder().decode(Header.self, from: Data(validated.utf8))
        let name = "pack-" + Keychain.account(header.region.lowercased()) + ".json"
        var names: [String] = try files.read("packs.json") ?? []
        guard names.contains(name) || names.count < 12 else { throw AppError(L("Remove an offline pack before adding another.")) }
        // Every installed pack is kept in the engine's memory, so their total size is bounded to three maximum packs.
        let installedBytes = names.filter { $0 != name }.reduce(0) { $0 + ((((try? FileManager.default.attributesOfItem(atPath: files.url($1).path))?[.size]) as? Int) ?? 0) }
        guard installedBytes + data.count <= 60_000_000 else { throw AppError(L("Remove an offline pack before adding another.")) }
        if let old: Header = try files.read(name) {
            guard let oldDate = HistoryTransfer.parseDate(old.generatedAt), let newDate = HistoryTransfer.parseDate(header.generatedAt) else { throw AppError(L("Invalid regional pack catalog.")) }
            if oldDate > newDate { throw AppError(L("The installed pack is newer.")) }
        }
        try files.saveData(Data(validated.utf8), name)
        if !names.contains(name) { names.append(name) }; try files.save(names, "packs.json"); try reloadPacks()
    }
    func removePack(_ region: String) {
        do {
            let name = "pack-" + Keychain.account(region.lowercased()) + ".json"
            let names: [String] = try files.read("packs.json") ?? []
            try files.save(names.filter { $0 != name }, "packs.json"); try files.remove(name); try reloadPacks()
        } catch { report(error) }
    }
    func refreshCatalog() {
        guard !settings.offline, !packBusy, let url = safeURL(settings.catalogURL) else { return }
        packBusy = true
        packTask = Task {
            defer { packBusy = false }
            do {
                let data = try await Network.get(url, limit: 256_000, redirects: true)
                let doc = try JSONDecoder().decode(PackCatalog.self, from: data)
                guard doc.schemaVersion == 1, doc.packs.count <= 100, Set(doc.packs.map(\.id)).count == doc.packs.count,
                      doc.packs.allSatisfy({ safeURL($0.url) != nil && (1...20_000_000).contains($0.bytes) && (0...40_000).contains($0.products) && $0.sha256.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil && HistoryTransfer.parseDate($0.generatedAt) != nil }) else { throw AppError(L("Invalid regional pack catalog.")) }
                try Task.checkCancellation()
                catalog = doc.packs
            } catch {
                guard !Task.isCancelled, (error as? URLError)?.code != .cancelled else { return }
                report(error)
            }
        }
    }
    func downloadPack(_ pack: PackDescriptor) {
        guard !settings.offline, !packBusy, let url = safeURL(pack.url) else { return }; packBusy = true
        packTask = Task {
            defer { packBusy = false }
            do {
                let data = try await Network.get(url, limit: pack.bytes, redirects: true)
                guard data.count == pack.bytes, SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == pack.sha256 else { throw AppError(L("Pack checksum mismatch.")) }
                struct Header: Decodable { var region: String; var generatedAt: String; var products: [Product]; struct Product: Decodable {} }
                let header = try JSONDecoder().decode(Header.self, from: data)
                guard header.region == pack.region, header.generatedAt == pack.generatedAt, header.products.count == pack.products else { throw AppError(L("Invalid regional pack catalog.")) }
                try Task.checkCancellation(); try importPack(data)
            } catch {
                guard !Task.isCancelled, (error as? URLError)?.code != .cancelled else { return }
                report(error)
            }
        }
    }
    func cancelPack() { packTask?.cancel() }
    func stopNetworkWork() {
        for task in tasks.values { task.cancel() }
        for index in jobs.indices where jobs[index].status == "queued" { jobs[index].status = "interrupted" }
        cancelPack(); hosted.cancel(); cancelChatGPT()
        do { try files.save(jobs, "queue.json") } catch { report(error) }
    }
}
