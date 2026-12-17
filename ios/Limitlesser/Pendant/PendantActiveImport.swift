import Foundation
import PendantBLE
import PendantProtocol
#if canImport(Darwin)
    import Darwin
#endif

struct PendantImportTechnicalFailure: Codable, Equatable, Sendable {
    let stage: PendantImportFinalizationStage?
    let timestamp: Date
    let typeName: String
    let domain: String
    let code: Int
    let localizedMessage: String
    let reflectedMessage: String

    init(error: any Error, timestamp: Date = Date()) {
        self.timestamp = timestamp
        if case let .finalizationFailed(stage, technicalError) = error as? NonDestructivePendantImportError {
            self.stage = stage
            typeName = technicalError.typeName
            domain = technicalError.domain
            code = technicalError.code
            localizedMessage = technicalError.localizedMessage
            reflectedMessage = technicalError.reflectedMessage
        } else {
            let nsError = error as NSError
            stage = nil
            typeName = String(reflecting: type(of: error))
            domain = nsError.domain
            code = nsError.code
            localizedMessage = error.localizedDescription
            reflectedMessage = String(reflecting: error)
        }
    }
}

struct PendantImportFailureHistoryEntry: Codable, Equatable, Sendable {
    let captureID: UUID
    let bundleName: String
    let stage: PendantImportFinalizationStage?
    let timestamp: Date
    let typeName: String
    let domain: String
    let code: Int
    let localizedMessage: String
    let reflectedMessage: String

    init(active: PendantActiveImport, failure: PendantImportTechnicalFailure) {
        captureID = active.captureID
        bundleName = active.bundleName
        stage = failure.stage
        let milliseconds = (failure.timestamp.timeIntervalSince1970 * 1000).rounded()
        timestamp = Date(timeIntervalSince1970: milliseconds / 1000)
        typeName = failure.typeName
        domain = failure.domain
        code = failure.code
        localizedMessage = failure.localizedMessage
        reflectedMessage = failure.reflectedMessage
    }
}

struct PendantActiveImport: Codable, Equatable, Sendable {
    static let currentVersion = 1

    let version: Int
    let bundleName: String
    let captureID: UUID
    var peripheralIdentifier: UUID?
    var storageState: StorageState?
    var lastFailure: PendantImportTechnicalFailure?

    init(
        bundleName: String,
        captureID: UUID,
        peripheralIdentifier: UUID? = nil,
        storageState: StorageState? = nil,
        lastFailure: PendantImportTechnicalFailure? = nil
    ) {
        version = Self.currentVersion
        self.bundleName = bundleName
        self.captureID = captureID
        self.peripheralIdentifier = peripheralIdentifier
        self.storageState = storageState
        self.lastFailure = lastFailure
    }
}

enum PendantActiveImportError: Error, Equatable {
    case invalidBundleName
    case unsupportedVersion(Int)
}

protocol PendantActiveImportStoring: Sendable {
    func load() async throws -> PendantActiveImport?
    func save(_ active: PendantActiveImport) async throws
    func clear() async throws
    func bundleURL(for active: PendantActiveImport) async throws -> URL
}

protocol PendantImportFailureHistoryStoring: Sendable {
    func append(_ entry: PendantImportFailureHistoryEntry) async throws
}

actor PendantImportFailureHistoryStore: PendantImportFailureHistoryStoring {
    private let fileManager: FileManager
    private let rootDirectory: URL
    private let historyDirectory: URL

    init(rootDirectory: URL, fileManager: FileManager = .default) {
        self.rootDirectory = rootDirectory.standardizedFileURL
        self.fileManager = fileManager
        historyDirectory = self.rootDirectory.appendingPathComponent(
            "ImportFailureHistory",
            isDirectory: true
        )
    }

    func append(_ entry: PendantImportFailureHistoryEntry) throws {
        try fileManager.createDirectory(
            at: historyDirectory,
            withIntermediateDirectories: true
        )
        if try readableEntries().contains(entry) {
            return
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        let name = "\(entry.captureID.uuidString.lowercased())-\(UUID().uuidString.lowercased()).json"
        let url = historyDirectory.appendingPathComponent(name)
        try encoder.encode(entry).write(to: url, options: .atomic)
        try synchronizeFile(at: url)
        try synchronizeDirectory(historyDirectory)
        try synchronizeDirectory(rootDirectory)
    }

    func entries() throws -> [PendantImportFailureHistoryEntry] {
        guard fileManager.fileExists(atPath: historyDirectory.path) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try fileManager.contentsOfDirectory(
            at: historyDirectory,
            includingPropertiesForKeys: nil
        )
        .filter { $0.pathExtension == "json" }
        .map { try decoder.decode(PendantImportFailureHistoryEntry.self, from: Data(contentsOf: $0)) }
        .sorted { $0.timestamp < $1.timestamp }
    }

    private func readableEntries() throws -> [PendantImportFailureHistoryEntry] {
        guard fileManager.fileExists(atPath: historyDirectory.path) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try fileManager.contentsOfDirectory(
            at: historyDirectory,
            includingPropertiesForKeys: nil
        )
        .filter { $0.pathExtension == "json" }
        .compactMap { url in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? decoder.decode(PendantImportFailureHistoryEntry.self, from: data)
        }
        .sorted { $0.timestamp < $1.timestamp }
    }

    /// Reads diagnostic history without allowing one damaged entry to hide the rest.
    func historyEntries() async -> [PendantImportFailureHistoryEntry] {
        let historyDirectory = historyDirectory
        return await Task.detached(priority: .utility) {
            guard FileManager.default.fileExists(atPath: historyDirectory.path) else { return [] }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .millisecondsSince1970
            return (try? FileManager.default.contentsOfDirectory(
                at: historyDirectory,
                includingPropertiesForKeys: nil
            ))?
                .filter { $0.pathExtension == "json" }
                .compactMap { url in
                    guard let data = try? Data(contentsOf: url) else { return nil }
                    return try? decoder.decode(PendantImportFailureHistoryEntry.self, from: data)
                }
                .sorted { $0.timestamp < $1.timestamp } ?? []
        }.value
    }

    /// Returns a retained capture only when the journal entry identifies a direct,
    /// existing child of this capture root.
    func retainedBundleURL(for entry: PendantImportFailureHistoryEntry) async -> URL? {
        let rootDirectory = rootDirectory
        return await Task.detached(priority: .utility) {
            validatedRetainedBundleURL(
                rootDirectory: rootDirectory,
                captureID: entry.captureID,
                bundleName: entry.bundleName,
                requireExistingDirectory: true
            )
        }.value
    }

    private func synchronizeFile(at url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.synchronize()
    }

    private func synchronizeDirectory(_ directory: URL) throws {
        #if canImport(Darwin)
            let descriptor = directory.path.withCString {
                open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            }
            guard descriptor >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            defer { close(descriptor) }
            guard fsync(descriptor) == 0 || errno == EINVAL || errno == ENOTSUP else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        #endif
    }
}

actor PendantActiveImportSidecarStore: PendantActiveImportStoring {
    private let fileManager: FileManager
    private let rootDirectory: URL
    private let sidecarURL: URL

    init(rootDirectory: URL, fileManager: FileManager = .default) {
        self.rootDirectory = rootDirectory.standardizedFileURL
        self.fileManager = fileManager
        sidecarURL = self.rootDirectory.appendingPathComponent("active-import.json")
    }

    func load() throws -> PendantActiveImport? {
        guard fileManager.fileExists(atPath: sidecarURL.path) else { return nil }
        let active = try JSONDecoder().decode(
            PendantActiveImport.self,
            from: Data(contentsOf: sidecarURL)
        )
        _ = try validatedBundleURL(for: active)
        return active
    }

    func save(_ active: PendantActiveImport) throws {
        _ = try validatedBundleURL(for: active)
        try ensureRootDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(active).write(to: sidecarURL, options: .atomic)
        try synchronizeFile(at: sidecarURL)
        try synchronizeDirectory(rootDirectory)
    }

    func clear() throws {
        guard fileManager.fileExists(atPath: sidecarURL.path) else { return }
        try fileManager.removeItem(at: sidecarURL)
        try synchronizeDirectory(rootDirectory)
    }

    func bundleURL(for active: PendantActiveImport) throws -> URL {
        try validatedBundleURL(for: active)
    }

    /// Loads a value-only failure snapshot for presentation. A corrupt sidecar is
    /// indistinguishable from an absent failure to the history overlay.
    func failureHistoryEntry() async -> PendantImportFailureHistoryEntry? {
        let sidecarURL = sidecarURL
        let rootDirectory = rootDirectory
        return await Task.detached(priority: .utility) {
            guard let data = try? Data(contentsOf: sidecarURL),
                  let active = try? JSONDecoder().decode(PendantActiveImport.self, from: data),
                  active.version == PendantActiveImport.currentVersion,
                  let failure = active.lastFailure,
                  validatedRetainedBundleURL(
                      rootDirectory: rootDirectory,
                      captureID: active.captureID,
                      bundleName: active.bundleName,
                      requireExistingDirectory: false
                  ) != nil else {
                return nil
            }
            return PendantImportFailureHistoryEntry(active: active, failure: failure)
        }.value
    }

    private func validatedBundleURL(for active: PendantActiveImport) throws -> URL {
        guard active.version == PendantActiveImport.currentVersion else {
            throw PendantActiveImportError.unsupportedVersion(active.version)
        }
        guard let url = validatedRetainedBundleURL(
            rootDirectory: rootDirectory,
            captureID: active.captureID,
            bundleName: active.bundleName,
            requireExistingDirectory: false
        ) else {
            throw PendantActiveImportError.invalidBundleName
        }
        return url
    }

    private func ensureRootDirectory() throws {
        try fileManager.createDirectory(
            at: rootDirectory,
            withIntermediateDirectories: true
        )
    }

    private func synchronizeFile(at url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.synchronize()
    }

    private func synchronizeDirectory(_ directory: URL) throws {
        #if canImport(Darwin)
            let descriptor = directory.path.withCString {
                open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            }
            guard descriptor >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            defer { close(descriptor) }
            guard fsync(descriptor) == 0 || errno == EINVAL || errno == ENOTSUP else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        #endif
    }
}

private func validatedRetainedBundleURL(
    rootDirectory: URL,
    captureID: UUID,
    bundleName: String,
    requireExistingDirectory: Bool
) -> URL? {
    let lexicalRootDirectory = rootDirectory.standardizedFileURL
    let expectedName = captureID.uuidString.lowercased() + ".pendantcapture"
    guard bundleName == expectedName,
          bundleName == (bundleName as NSString).lastPathComponent,
          !bundleName.contains("/"),
          !bundleName.contains("\\") else {
        return nil
    }
    let url = lexicalRootDirectory.appendingPathComponent(bundleName, isDirectory: true)
        .standardizedFileURL
    guard url.deletingLastPathComponent() == lexicalRootDirectory else { return nil }
    guard requireExistingDirectory else { return url }

    let canonicalRootDirectory = lexicalRootDirectory.resolvingSymlinksInPath()
        .standardizedFileURL
    let canonicalURL = url.resolvingSymlinksInPath().standardizedFileURL
    var isDirectory: ObjCBool = false
    guard canonicalURL.isFileURL,
          canonicalURL.lastPathComponent == expectedName,
          canonicalURL.pathExtension == "pendantcapture",
          canonicalURL.deletingLastPathComponent() == canonicalRootDirectory,
          FileManager.default.fileExists(atPath: canonicalURL.path, isDirectory: &isDirectory),
          isDirectory.boolValue else {
        return nil
    }
    return canonicalURL
}
