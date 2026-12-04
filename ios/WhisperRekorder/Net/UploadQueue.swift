import Foundation
import Network
import Observation
import Synchronization

/// A recording made (or imported) on this phone.
nonisolated struct LocalRecording: Codable, Identifiable, Hashable, Sendable {
    enum State: String, Codable, Sendable { case local, uploading, uploaded }

    var id: UUID
    var title: String
    var created: String
    var duration: Double
    var fileName: String
    var state: State = .local
    var base: String?
    var attempts = 0
    var nextAttempt: Date?
    var lastError: String?
    var audioDeleted = false
    /// meta `source`: "iphone" (mic), "system" or "both" (broadcast), "import"
    var source: String?

    var fileURL: URL { Paths.recordings.appending(path: fileName) }
    var createdDate: Date { Format.parseCreated(created) ?? .now }
}

/// Every recording is queued and uploaded via `POST /v1/recordings` whenever the hub is reachable.
/// Uploads run in a background URLSession (pinning enforced in its delegate), retry with backoff
/// and survive app restarts.
@Observable
final class UploadQueue {
    static let shared = UploadQueue()

    private(set) var items: [LocalRecording] = []
    private(set) var onWiFi = true
    private(set) var networkAvailable = true
    /// Bytes sent / total per item while uploading.
    private(set) var progress: [UUID: Double] = [:]

    var wifiOnly: Bool {
        didSet { UserDefaults.standard.set(wifiOnly, forKey: "wifiOnly"); pump() }
    }
    var saveStorage: Bool {
        didSet { UserDefaults.standard.set(saveStorage, forKey: "saveStorage"); if saveStorage { purgeUploadedAudio() } }
    }

    private let connection = HubConnection.shared
    private let uploader = BackgroundUploader.shared
    private let monitor = NWPathMonitor()
    private var timer: Task<Void, Never>?
    private var pumping = false

    private init() {
        wifiOnly = UserDefaults.standard.bool(forKey: "wifiOnly")
        saveStorage = UserDefaults.standard.bool(forKey: "saveStorage")
        items = Paths.readJSON([LocalRecording].self, from: Paths.queueFile) ?? []
        monitor.pathUpdateHandler = { path in
            let wifi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            let ok = path.status == .satisfied
            Task { @MainActor in
                let changed = UploadQueue.shared.onWiFi != wifi || UploadQueue.shared.networkAvailable != ok
                UploadQueue.shared.onWiFi = wifi
                UploadQueue.shared.networkAvailable = ok
                if changed && ok {
                    await HubConnection.shared.refresh()
                    UploadQueue.shared.pump()
                }
            }
        }
        monitor.start(queue: .global(qos: .utility))
        uploader.onFinish = { id, status, body, error in
            Task { @MainActor in UploadQueue.shared.deliver(id: id, status: status, body: body, error: error) }
        }
        uploader.onProgress = { id, fraction in
            Task { @MainActor in UploadQueue.shared.progress[id] = fraction }
        }
        reconcile()
    }

    private func save() { Paths.writeJSON(items, to: Paths.queueFile) }

    var pending: [LocalRecording] { items.filter { $0.state != .uploaded } }

    func item(base: String) -> LocalRecording? { items.first { $0.base == base } }

    func stage(_ item: LocalRecording) -> RecordingStage {
        switch item.state {
        case .local: .local
        case .uploading: .uploading
        case .uploaded: .onServer
        }
    }

    // MARK: Adding / removing

    func add(fileName: String, title: String, created: Date, duration: Double, source: String = "iphone") {
        var item = LocalRecording(id: UUID(), title: title.isEmpty ? "Aufnahme" : title, created: Format.isoNow(created),
                                  duration: duration, fileName: fileName)
        item.source = source
        items.insert(item, at: 0)
        save()
        pump()
    }

    func remove(_ id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        if items[i].state == .uploading { uploader.cancel(id) }
        try? FileManager.default.removeItem(at: items[i].fileURL)
        items.remove(at: i)
        save()
    }

    func rename(_ id: UUID, title: String) {
        guard let i = items.firstIndex(where: { $0.id == id }), items[i].state == .local else { return }
        items[i].title = title
        save()
    }

    /// "Speicher sparen": drop the audio of recordings that are safely on the hub.
    func purgeUploadedAudio() {
        var changed = false
        for i in items.indices where items[i].state == .uploaded && !items[i].audioDeleted {
            try? FileManager.default.removeItem(at: items[i].fileURL)
            items[i].audioDeleted = true
            changed = true
        }
        if changed { save() }
    }

    // MARK: Uploading

    /// Starts the retry timer (foreground) and tries pending uploads.
    func start() {
        pump()
        guard timer == nil else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                self?.pump()
            }
        }
    }

    func stopTimer() {
        timer?.cancel()
        timer = nil
    }

    /// Upload everything that is due now (ignores backoff).
    func retryNow() {
        for i in items.indices where items[i].state == .local { items[i].nextAttempt = nil }
        pump()
    }

    func pump() {
        guard !pumping, connection.isPaired, networkAvailable else { return }
        if wifiOnly && !onWiFi { return }
        let due = items.filter { $0.state == .local && ($0.nextAttempt ?? .distantPast) <= .now }
        guard !due.isEmpty, !items.contains(where: { $0.state == .uploading }) else { return }
        pumping = true
        Task {
            defer { self.pumping = false }
            do {
                let client = try await self.connection.client()
                guard let next = self.items.first(where: { $0.state == .local && ($0.nextAttempt ?? .distantPast) <= .now }) else { return }
                try self.startUpload(next, client: client)
            } catch {
                self.connection.reportFailure(error)
            }
        }
    }

    private func startUpload(_ item: LocalRecording, client: HubClient) throws {
        guard let i = items.firstIndex(where: { $0.id == item.id }) else { return }
        guard FileManager.default.fileExists(atPath: item.fileURL.path) else {
            items[i].lastError = "Audiodatei fehlt"
            items[i].nextAttempt = .distantFuture
            save()
            return
        }
        let boundary = "WhisperRekorder-\(UUID().uuidString)"
        let body = Paths.uploads.appending(path: "\(item.id.uuidString).body")
        try Self.writeMultipart(item, boundary: boundary, to: body)
        var request = try client.request("POST", "recordings", timeout: 120)
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.allowsCellularAccess = !wifiOnly
        uploader.upload(request, bodyFile: body, id: item.id, fingerprint: connection.config?.fingerprint ?? "")
        items[i].state = .uploading
        items[i].lastError = nil
        progress[item.id] = 0
        save()
    }

    nonisolated static func writeMultipart(_ item: LocalRecording, boundary: String, to url: URL) throws {
        let meta: [String: Any] = ["title": item.title, "created": item.created, "source": item.source ?? "iphone",
                                   "duration_seconds": (item.duration * 10).rounded() / 10]
        let metaJSON = try JSONSerialization.data(withJSONObject: meta, options: [.withoutEscapingSlashes])
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let out = try FileHandle(forWritingTo: url)
        defer { try? out.close() }
        func w(_ s: String) throws { try out.write(contentsOf: Data(s.utf8)) }
        try w("--\(boundary)\r\nContent-Disposition: form-data; name=\"meta\"\r\nContent-Type: application/json\r\n\r\n")
        try out.write(contentsOf: metaJSON)
        try w("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"audio\"; filename=\"\(item.fileName)\"\r\nContent-Type: audio/mp4\r\n\r\n")
        let input = try FileHandle(forReadingFrom: item.fileURL)
        defer { try? input.close() }
        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty { try out.write(contentsOf: chunk) }
        try w("\r\n--\(boundary)--\r\n")
    }

    func deliver(id: UUID, status: Int, body: Data, error: String?) {
        try? FileManager.default.removeItem(at: Paths.uploads.appending(path: "\(id.uuidString).body"))
        progress[id] = nil
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        if error == nil, (200..<300).contains(status), let r = try? JSONDecoder().decode(CreateRecordingResponse.self, from: body) {
            items[i].state = .uploaded
            items[i].base = r.base
            items[i].lastError = nil
            if saveStorage {
                try? FileManager.default.removeItem(at: items[i].fileURL)
                items[i].audioDeleted = true
            }
            save()
            Task { await LibraryStore.shared.refreshNow() }
            pump()
            return
        }
        items[i].state = .local
        items[i].attempts += 1
        let delay = min(600, 15 * pow(2, Double(min(items[i].attempts, 6))))
        items[i].nextAttempt = .now.addingTimeInterval(delay)
        if status == 401 {
            items[i].lastError = HubError.unauthorized.localizedDescription
        } else if let error {
            items[i].lastError = error
            HubConnection.shared.reportFailure(HubError.unreachable)
        } else {
            items[i].lastError = "Serverfehler \(status)"
        }
        save()
    }

    /// After a relaunch: items marked "uploading" without a live task go back to the queue.
    private func reconcile() {
        uploader.liveTaskIDs { ids in
            Task { @MainActor in
                let queue = UploadQueue.shared
                for i in queue.items.indices where queue.items[i].state == .uploading && !ids.contains(queue.items[i].id) {
                    queue.items[i].state = .local
                }
                queue.save()
                queue.pump()
            }
        }
    }

    // MARK: DEBUG import (simulator tests)

    /// Audio files dropped into Application Support/WhisperRekorder/Import are queued like recordings.
    func importInbox() async {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: Paths.importInbox, includingPropertiesForKeys: nil)) ?? []
        for file in files where ["m4a", "aac", "caf", "wav", "mp3"].contains(file.pathExtension.lowercased())
            && !file.lastPathComponent.hasPrefix("dictation-test") {
            await importFile(file, move: true)
        }
    }

    /// Copies (or moves) an audio file into the recordings folder and queues it.
    func importFile(_ file: URL, move: Bool) async {
        let fm = FileManager.default
        let name = "\(UUID().uuidString).\(file.pathExtension.lowercased())"
        let dest = Paths.recordings.appending(path: name)
        do {
            if move { try fm.moveItem(at: file, to: dest) } else { try fm.copyItem(at: file, to: dest) }
        } catch { return }
        let duration = await AudioInfo.duration(dest)
        let created = (try? file.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .now
        add(fileName: name, title: file.deletingPathExtension().lastPathComponent, created: created, duration: duration, source: "import")
    }
}

/// Background URLSession for uploads. Pinning is enforced here too.
nonisolated final class BackgroundUploader: NSObject, URLSessionDataDelegate, Sendable {
    static let shared = BackgroundUploader()
    static let identifier = "io.whisperdictation.recorder.upload"

    private struct State {
        var bodies: [Int: Data] = [:]
        var fingerprint = ""
        var completion: (@Sendable () -> Void)?
        var onFinish: (@Sendable (UUID, Int, Data, String?) -> Void)?
        var onProgress: (@Sendable (UUID, Double) -> Void)?
    }
    private let state = Mutex(State())
    private let sessionBox = Mutex<URLSession?>(nil)

    var onFinish: (@Sendable (UUID, Int, Data, String?) -> Void)? {
        get { state.withLock { $0.onFinish } }
        set { state.withLock { $0.onFinish = newValue } }
    }
    var onProgress: (@Sendable (UUID, Double) -> Void)? {
        get { state.withLock { $0.onProgress } }
        set { state.withLock { $0.onProgress = newValue } }
    }

    override init() {
        super.init()
        state.withLock { $0.fingerprint = HubConfig.load()?.fingerprint ?? "" }
    }

    private var session: URLSession {
        sessionBox.withLock { box in
            if let s = box { return s }
            let c = URLSessionConfiguration.background(withIdentifier: Self.identifier)
            c.sessionSendsLaunchEvents = true
            c.isDiscretionary = false
            c.urlCache = nil
            c.httpCookieStorage = nil
            c.httpShouldSetCookies = false
            c.urlCredentialStorage = nil
            c.timeoutIntervalForResource = 6 * 3600
            c.tlsMinimumSupportedProtocolVersion = .TLSv12
            let s = URLSession(configuration: c, delegate: self, delegateQueue: nil)
            box = s
            return s
        }
    }

    /// Called from the app delegate when iOS relaunches us for finished background uploads.
    func attach(completion: @escaping @Sendable () -> Void) {
        state.withLock { $0.completion = completion }
        _ = session
    }

    func upload(_ request: URLRequest, bodyFile: URL, id: UUID, fingerprint: String) {
        state.withLock { $0.fingerprint = fingerprint }
        let task = session.uploadTask(with: request, fromFile: bodyFile)
        task.taskDescription = id.uuidString
        task.resume()
    }

    func cancel(_ id: UUID) {
        session.getAllTasks { tasks in tasks.filter { $0.taskDescription == id.uuidString }.forEach { $0.cancel() } }
    }

    func liveTaskIDs(_ handler: @escaping @Sendable (Set<UUID>) -> Void) {
        session.getAllTasks { tasks in handler(Set(tasks.compactMap { $0.taskDescription.flatMap(UUID.init(uuidString:)) })) }
    }

    // MARK: URLSession delegate

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let fp = state.withLock { $0.fingerprint }
        let (d, c) = HubSecurity.evaluate(challenge, fingerprint: fp)
        completionHandler(d, c)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let fp = state.withLock { $0.fingerprint }
        let (d, c) = HubSecurity.evaluate(challenge, fingerprint: fp)
        completionHandler(d, c)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        state.withLock { $0.bodies[dataTask.taskIdentifier, default: Data()].append(data) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        guard let id = task.taskDescription.flatMap(UUID.init(uuidString:)), totalBytesExpectedToSend > 0 else { return }
        let cb = state.withLock { $0.onProgress }
        cb?(id, Double(totalBytesSent) / Double(totalBytesExpectedToSend))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let body = state.withLock { $0.bodies.removeValue(forKey: task.taskIdentifier) } ?? Data()
        guard let id = task.taskDescription.flatMap(UUID.init(uuidString:)) else { return }
        let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        var message: String?
        if let error = error as? URLError {
            message = HubClient.map(error).localizedDescription
        } else if let error {
            message = error.localizedDescription
        }
        let cb = state.withLock { $0.onFinish }
        if let cb {
            cb(id, status, body, message)
        } else {
            // App relaunched in the background before the queue exists: persist the result directly.
            Self.persistResult(id: id, status: status, body: body, error: message)
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let completion = state.withLock { s -> (@Sendable () -> Void)? in
            let c = s.completion
            s.completion = nil
            return c
        }
        DispatchQueue.main.async { completion?() }
    }

    private static func persistResult(id: UUID, status: Int, body: Data, error: String?) {
        Task { @MainActor in UploadQueue.shared.deliver(id: id, status: status, body: body, error: error) }
    }
}
