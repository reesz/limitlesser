import Foundation
#if canImport(Darwin)
import Darwin
#endif

public enum AudioExportFormat: String, Codable, CaseIterable, Sendable {
    case wav
    case m4a

    fileprivate var ffmpegEncodingArguments: [String] {
        switch self {
        case .wav:
            ["-c:a", "pcm_s16le"]
        case .m4a:
            ["-c:a", "aac", "-b:a", "64k"]
        }
    }
}

public struct ProcessRunResult: Equatable, Sendable {
    public let exitCode: Int32

    public init(exitCode: Int32) {
        self.exitCode = exitCode
    }
}

public struct AudioExportResult: Equatable, Sendable {
    public let destination: URL
    public let packetCount: UInt64
    public let durationMilliseconds: UInt64

    public init(destination: URL, packetCount: UInt64, durationMilliseconds: UInt64) {
        self.destination = destination
        self.packetCount = packetCount
        self.durationMilliseconds = durationMilliseconds
    }
}

public protocol ProcessRunning {
    func run(executableURL: URL, arguments: [String]) throws -> ProcessRunResult
}

public enum ExecutableLocatorError: Error, Equatable, Sendable {
    case invalidExplicitExecutable(URL)
    case ffmpegNotFound
}

public struct ExecutableLocator: Sendable {
    private let path: String?

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        path = environment["PATH"]
    }

    public func locateFFmpeg(explicitURL: URL?) throws -> URL {
        if let explicitURL {
            guard let resolved = Self.resolvedExecutable(explicitURL) else {
                throw ExecutableLocatorError.invalidExplicitExecutable(explicitURL)
            }
            return resolved
        }

        for component in (path ?? "").split(separator: ":", omittingEmptySubsequences: false) {
            let directory = String(component)
            guard Self.isSafeAbsolutePathComponent(directory) else { continue }
            let candidate = URL(fileURLWithPath: directory, isDirectory: true)
                .appendingPathComponent("ffmpeg", isDirectory: false)
                .standardizedFileURL
            if let resolved = Self.resolvedExecutable(candidate) {
                return resolved
            }
        }
        throw ExecutableLocatorError.ffmpegNotFound
    }

    private static func isSafeAbsolutePathComponent(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return false }
        return !path.split(separator: "/", omittingEmptySubsequences: false)
            .contains { $0 == "." || $0 == ".." }
    }

    private static func resolvedExecutable(_ url: URL) -> URL? {
        guard url.isFileURL,
              url.path.hasPrefix("/"),
              !url.pathComponents.contains("..") else {
            return nil
        }
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path.hasPrefix("/"),
              !resolved.pathComponents.contains(".."),
              let attributes = try? FileManager.default.attributesOfItem(atPath: resolved.path),
              attributes[.type] as? FileAttributeType == .typeRegular else {
            return nil
        }
        return FileManager.default.isExecutableFile(atPath: resolved.path) ? resolved : nil
    }
}

public enum AudioExporterError: Error, Equatable, Sendable {
    case verificationFailed(VerificationReport)
    case captureStillOpen
    case destinationInsideSourceBundle(URL)
    case destinationDirectoryChanged
    case sourceChangedDuringExport
    case destinationAlreadyExists(URL)
    case processFailed(exitCode: Int32)
    case processDidNotCreateOutput
    case unsupportedPlatform
    case publishFailed(code: Int32)
}

public struct AudioExporter {
    private let verifier: BundleVerifier
    private let oggWriter: OggOpusWriter
    private let executableLocator: ExecutableLocator
    private let processRunner: any ProcessRunning
    private let fileManager: FileManager

    public init(
        processRunner: any ProcessRunning,
        verifier: BundleVerifier = BundleVerifier(),
        oggWriter: OggOpusWriter = OggOpusWriter(),
        executableLocator: ExecutableLocator = ExecutableLocator(),
        fileManager: FileManager = .default
    ) {
        self.processRunner = processRunner
        self.verifier = verifier
        self.oggWriter = oggWriter
        self.executableLocator = executableLocator
        self.fileManager = fileManager
    }

    @discardableResult
    public func export(
        bundle: URL,
        format: AudioExportFormat,
        destination: URL,
        ffmpegURL: URL? = nil
    ) throws -> AudioExportResult {
        #if canImport(Darwin)
        let sourcePinResult: Result<PinnedSourceRoot, Error> = Result {
            try PinnedSourceRoot(bundleURL: bundle)
        }
        #endif
        let snapshot: VerifiedCaptureSnapshot
        do {
            snapshot = try verifier.verifiedSnapshot(bundle)
        } catch VerifiedCaptureSnapshotError.verificationFailed(let report) {
            throw AudioExporterError.verificationFailed(report)
        }

        guard snapshot.manifest.completionState != .open else {
            throw AudioExporterError.captureStillOpen
        }
        let executable = try executableLocator.locateFFmpeg(explicitURL: ffmpegURL)

        #if canImport(Darwin)
        let sourcePin = try sourcePinResult.get()
        try sourcePin.validateStillNamed()
        let workspace = try DescriptorExportWorkspace(
            sourceIdentity: sourcePin.identity,
            destination: destination,
            format: format
        )
        let encoded = try oggWriter.encode(
            captureID: snapshot.manifest.captureID,
            packets: snapshot.opusPackets
        )
        try workspace.writeStaging(encoded)
        let locations = try workspace.locations()
        let arguments = Self.arguments(
            format: format,
            staging: locations.staging,
            temporaryDestination: locations.output
        )
        let result = try processRunner.run(executableURL: executable, arguments: arguments)
        guard result.exitCode == 0 else {
            throw AudioExporterError.processFailed(exitCode: result.exitCode)
        }
        try sourcePin.validateStillNamed()
        try workspace.publish()
        #else
        let parent = destination.deletingLastPathComponent()
        let nonce = UUID().uuidString
        let baseName = destination.lastPathComponent
        let staging = parent.appendingPathComponent(".\(baseName).\(nonce).staging.ogg")
        let temporaryDestination = parent.appendingPathComponent(
            ".\(baseName).\(nonce).partial.\(format.rawValue)"
        )
        defer {
            Self.removeIfPresent(staging, fileManager: fileManager)
            Self.removeIfPresent(temporaryDestination, fileManager: fileManager)
        }

        try oggWriter.write(
            captureID: snapshot.manifest.captureID,
            packets: snapshot.opusPackets,
            to: staging
        )
        let arguments = Self.arguments(
            format: format,
            staging: staging,
            temporaryDestination: temporaryDestination
        )
        let result = try processRunner.run(executableURL: executable, arguments: arguments)
        guard result.exitCode == 0 else {
            throw AudioExporterError.processFailed(exitCode: result.exitCode)
        }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: temporaryDestination.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            throw AudioExporterError.processDidNotCreateOutput
        }
        try Self.publishExclusively(
            temporaryDestination,
            destination: destination,
            fileManager: fileManager
        )
        #endif
        return AudioExportResult(
            destination: destination,
            packetCount: UInt64(snapshot.opusPackets.count),
            durationMilliseconds: snapshot.audioDurationMilliseconds
        )
    }

    private static func arguments(
        format: AudioExportFormat,
        staging: URL,
        temporaryDestination: URL
    ) -> [String] {
        [
            "-hide_banner", "-nostdin", "-y", "-i", staging.path,
            "-map_metadata", "-1", "-ac", "1", "-ar", "16000",
        ] + format.ffmpegEncodingArguments + [temporaryDestination.path]
    }

    #if !canImport(Darwin)
    private static func removeIfPresent(_ url: URL, fileManager: FileManager) {
        guard fileManager.fileExists(atPath: url.path) else { return }
        try? fileManager.removeItem(at: url)
    }

    private struct FileIdentity: Equatable {
        let device: UInt64
        let inode: UInt64
    }

    private static func rejectDestinationInsideSourceBundle(
        bundle: URL,
        destination: URL,
        fileManager: FileManager
    ) throws {
        let root = bundle.resolvingSymlinksInPath().standardizedFileURL
        let rootIdentity = try fileIdentity(root, fileManager: fileManager)
        var ancestor = destination.deletingLastPathComponent()
            .resolvingSymlinksInPath()
            .standardizedFileURL

        while true {
            if ancestor.path == root.path
                || (try? fileIdentity(ancestor, fileManager: fileManager)) == rootIdentity {
                throw AudioExporterError.destinationInsideSourceBundle(destination)
            }
            let parent = ancestor.deletingLastPathComponent().standardizedFileURL
            guard parent.path != ancestor.path else { break }
            ancestor = parent
        }
    }

    private static func fileIdentity(_ url: URL, fileManager: FileManager) throws -> FileIdentity {
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        guard let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber else {
            throw AudioExporterError.publishFailed(code: EINVAL)
        }
        return FileIdentity(
            device: device.uint64Value,
            inode: inode.uint64Value
        )
    }

    private static func publishExclusively(
        _ source: URL,
        destination: URL,
        fileManager: FileManager
    ) throws {
        guard !fileManager.fileExists(atPath: destination.path) else {
            throw AudioExporterError.destinationAlreadyExists(destination)
        }
        try fileManager.moveItem(at: source, to: destination)
    }
    #endif
}

#if canImport(Darwin)
private struct DescriptorIdentity: Equatable {
    let device: dev_t
    let inode: ino_t
}

private func descriptorIdentity(_ descriptor: Int32, directory: Bool) throws -> DescriptorIdentity {
    var status = stat()
    guard fstat(descriptor, &status) == 0 else {
        throw AudioExporterError.publishFailed(code: errno)
    }
    let expectedType = directory ? mode_t(S_IFDIR) : mode_t(S_IFREG)
    guard status.st_mode & mode_t(S_IFMT) == expectedType else {
        throw AudioExporterError.publishFailed(code: EINVAL)
    }
    return DescriptorIdentity(device: status.st_dev, inode: status.st_ino)
}

private final class PinnedSourceRoot {
    let identity: DescriptorIdentity
    private let descriptor: Int32
    private let bundleURL: URL

    init(bundleURL: URL) throws {
        self.bundleURL = bundleURL
        descriptor = bundleURL.path.withCString {
            open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else {
            throw AudioExporterError.sourceChangedDuringExport
        }
        do {
            identity = try descriptorIdentity(descriptor, directory: true)
        } catch {
            close(descriptor)
            throw error
        }
    }

    deinit {
        close(descriptor)
    }

    func validateStillNamed() throws {
        let current = bundleURL.path.withCString {
            open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard current >= 0 else {
            throw AudioExporterError.sourceChangedDuringExport
        }
        defer { close(current) }
        guard try descriptorIdentity(current, directory: true) == identity else {
            throw AudioExporterError.sourceChangedDuringExport
        }
    }
}

private final class DescriptorExportWorkspace {
    struct Locations {
        let staging: URL
        let output: URL
    }

    private static let stagingName = "input.ogg"

    private let requestedParentURL: URL
    private let destination: URL
    private let destinationName: String
    private let outputName: String
    private let workspaceName: String
    private let parentDescriptor: Int32
    private let workspaceDescriptor: Int32
    private let parentIdentity: DescriptorIdentity
    private let workspaceIdentity: DescriptorIdentity

    init(sourceIdentity: DescriptorIdentity, destination: URL, format: AudioExportFormat) throws {
        guard destination.isFileURL else {
            throw AudioExporterError.publishFailed(code: EINVAL)
        }
        let destinationName = destination.lastPathComponent
        guard !destinationName.isEmpty,
              destinationName != ".",
              destinationName != "..",
              !destinationName.utf8.contains(0) else {
            throw AudioExporterError.publishFailed(code: EINVAL)
        }
        let requestedParentURL = destination.deletingLastPathComponent().standardizedFileURL
        let parentDescriptor = requestedParentURL.path.withCString {
            open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        guard parentDescriptor >= 0 else {
            throw AudioExporterError.publishFailed(code: errno)
        }

        do {
            let parentIdentity = try descriptorIdentity(parentDescriptor, directory: true)
            try Self.requireOutsideSource(
                parentDescriptor: parentDescriptor,
                sourceIdentity: sourceIdentity,
                destination: destination
            )
            try Self.requireAbsent(
                name: destinationName,
                parentDescriptor: parentDescriptor,
                destination: destination
            )
            let workspace = try Self.createWorkspace(parentDescriptor: parentDescriptor)
            let workspaceIdentity: DescriptorIdentity
            do {
                workspaceIdentity = try descriptorIdentity(workspace.descriptor, directory: true)
            } catch {
                close(workspace.descriptor)
                workspace.name.withCString {
                    _ = unlinkat(parentDescriptor, $0, AT_REMOVEDIR)
                }
                throw error
            }
            self.requestedParentURL = requestedParentURL
            self.destination = destination
            self.destinationName = destinationName
            outputName = "output.\(format.rawValue)"
            workspaceName = workspace.name
            self.parentDescriptor = parentDescriptor
            workspaceDescriptor = workspace.descriptor
            self.parentIdentity = parentIdentity
            self.workspaceIdentity = workspaceIdentity
        } catch {
            close(parentDescriptor)
            throw error
        }
    }

    deinit {
        Self.unlink(Self.stagingName, from: workspaceDescriptor)
        Self.unlink(outputName, from: workspaceDescriptor)
        close(workspaceDescriptor)
        workspaceName.withCString {
            _ = unlinkat(parentDescriptor, $0, AT_REMOVEDIR)
        }
        close(parentDescriptor)
    }

    func writeStaging(_ data: Data) throws {
        let descriptor = Self.stagingName.withCString {
            openat(
                workspaceDescriptor,
                $0,
                O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                mode_t(S_IRUSR | S_IWUSR)
            )
        }
        guard descriptor >= 0 else {
            throw AudioExporterError.publishFailed(code: errno)
        }
        do {
            try data.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { return }
                var written = 0
                while written < bytes.count {
                    let amount = Darwin.write(
                        descriptor,
                        base.advanced(by: written),
                        bytes.count - written
                    )
                    if amount > 0 {
                        written += amount
                    } else if amount < 0, errno == EINTR {
                        continue
                    } else {
                        throw AudioExporterError.publishFailed(code: errno)
                    }
                }
            }
            guard fsync(descriptor) == 0 else {
                throw AudioExporterError.publishFailed(code: errno)
            }
            close(descriptor)
        } catch {
            close(descriptor)
            Self.unlink(Self.stagingName, from: workspaceDescriptor)
            throw error
        }
    }

    func locations() throws -> Locations {
        let directory = URL(fileURLWithPath: try Self.currentPath(workspaceDescriptor), isDirectory: true)
        return Locations(
            staging: directory.appendingPathComponent(Self.stagingName),
            output: directory.appendingPathComponent(outputName)
        )
    }

    func publish() throws {
        try validateNamespace()
        try validateOutput()
        try Self.requireAbsent(
            name: destinationName,
            parentDescriptor: parentDescriptor,
            destination: destination
        )
        let result = outputName.withCString { outputPath in
            destinationName.withCString { destinationPath in
                renameatx_np(
                    workspaceDescriptor,
                    outputPath,
                    parentDescriptor,
                    destinationPath,
                    UInt32(RENAME_EXCL)
                )
            }
        }
        guard result == 0 else {
            if errno == EEXIST {
                throw AudioExporterError.destinationAlreadyExists(destination)
            }
            throw AudioExporterError.publishFailed(code: errno)
        }
        do {
            try validateRequestedParent()
        } catch {
            destinationName.withCString { _ = unlinkat(parentDescriptor, $0, 0) }
            throw error
        }
    }

    private func validateNamespace() throws {
        try validateRequestedParent()
        var status = stat()
        let result = workspaceName.withCString {
            fstatat(parentDescriptor, $0, &status, AT_SYMLINK_NOFOLLOW)
        }
        guard result == 0,
              status.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              DescriptorIdentity(device: status.st_dev, inode: status.st_ino) == workspaceIdentity else {
            throw AudioExporterError.destinationDirectoryChanged
        }
    }

    private func validateRequestedParent() throws {
        let current = requestedParentURL.path.withCString {
            open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        guard current >= 0 else {
            throw AudioExporterError.destinationDirectoryChanged
        }
        defer { close(current) }
        guard try descriptorIdentity(current, directory: true) == parentIdentity else {
            throw AudioExporterError.destinationDirectoryChanged
        }
    }

    private func validateOutput() throws {
        let descriptor = outputName.withCString {
            openat(workspaceDescriptor, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else {
            throw AudioExporterError.processDidNotCreateOutput
        }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              status.st_nlink == 1 else {
            throw AudioExporterError.processDidNotCreateOutput
        }
    }

    private static func requireOutsideSource(
        parentDescriptor: Int32,
        sourceIdentity: DescriptorIdentity,
        destination: URL
    ) throws {
        var current = dup(parentDescriptor)
        guard current >= 0 else {
            throw AudioExporterError.publishFailed(code: errno)
        }
        defer { close(current) }
        while true {
            let currentIdentity = try descriptorIdentity(current, directory: true)
            if currentIdentity == sourceIdentity {
                throw AudioExporterError.destinationInsideSourceBundle(destination)
            }
            let parent = "..".withCString {
                openat(current, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard parent >= 0 else {
                throw AudioExporterError.publishFailed(code: errno)
            }
            let parentIdentity: DescriptorIdentity
            do {
                parentIdentity = try descriptorIdentity(parent, directory: true)
            } catch {
                close(parent)
                throw error
            }
            if parentIdentity == currentIdentity {
                close(parent)
                break
            }
            close(current)
            current = parent
        }
    }

    private static func requireAbsent(
        name: String,
        parentDescriptor: Int32,
        destination: URL
    ) throws {
        var status = stat()
        let result = name.withCString {
            fstatat(parentDescriptor, $0, &status, AT_SYMLINK_NOFOLLOW)
        }
        if result == 0 {
            throw AudioExporterError.destinationAlreadyExists(destination)
        }
        guard errno == ENOENT else {
            throw AudioExporterError.publishFailed(code: errno)
        }
    }

    private static func createWorkspace(parentDescriptor: Int32) throws -> (name: String, descriptor: Int32) {
        for _ in 0 ..< 8 {
            let name = ".pendant-export-\(UUID().uuidString)"
            let result = name.withCString {
                mkdirat(parentDescriptor, $0, mode_t(S_IRWXU))
            }
            if result != 0 {
                if errno == EEXIST { continue }
                throw AudioExporterError.publishFailed(code: errno)
            }
            let descriptor = name.withCString {
                openat(parentDescriptor, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard descriptor >= 0 else {
                name.withCString { _ = unlinkat(parentDescriptor, $0, AT_REMOVEDIR) }
                throw AudioExporterError.publishFailed(code: errno)
            }
            return (name, descriptor)
        }
        throw AudioExporterError.publishFailed(code: EEXIST)
    }

    private static func currentPath(_ descriptor: Int32) throws -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard fcntl(descriptor, F_GETPATH, &buffer) == 0 else {
            throw AudioExporterError.publishFailed(code: errno)
        }
        let end = buffer.firstIndex(of: 0) ?? buffer.endIndex
        return String(decoding: buffer[..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func unlink(_ name: String, from descriptor: Int32) {
        name.withCString { _ = unlinkat(descriptor, $0, 0) }
    }
}
#endif

public extension AudioExporter {
    init(
        verifier: BundleVerifier = BundleVerifier(),
        oggWriter: OggOpusWriter = OggOpusWriter(),
        executableLocator: ExecutableLocator = ExecutableLocator(),
        fileManager: FileManager = .default
    ) {
        #if os(macOS)
        self.init(
            processRunner: FoundationProcessRunner(),
            verifier: verifier,
            oggWriter: oggWriter,
            executableLocator: executableLocator,
            fileManager: fileManager
        )
        #else
        self.init(
            processRunner: UnsupportedProcessRunner(),
            verifier: verifier,
            oggWriter: oggWriter,
            executableLocator: executableLocator,
            fileManager: fileManager
        )
        #endif
    }
}

#if os(macOS)
public struct FoundationProcessRunner: ProcessRunning, Sendable {
    public init() {}

    public func run(executableURL: URL, arguments: [String]) throws -> ProcessRunResult {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        return ProcessRunResult(exitCode: process.terminationStatus)
    }
}
#else
private struct UnsupportedProcessRunner: ProcessRunning, Sendable {
    func run(executableURL: URL, arguments: [String]) throws -> ProcessRunResult {
        throw AudioExporterError.unsupportedPlatform
    }
}
#endif
