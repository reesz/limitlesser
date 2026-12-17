import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Descriptor-anchored filesystem boundary for one capture bundle.
///
/// Every fixed object is opened relative to the already pinned parent directory.
/// After construction, bundle pathnames are never used for bundle I/O.
/// Directory modes and append-only flags form a cooperative, advisory boundary:
/// they close mutation windows between identity validation and descriptor I/O, but
/// do not defend against the owning process deliberately removing those controls.
final class CaptureBundleStorage: @unchecked Sendable {
    private struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    private struct PinnedFile {
        let descriptor: Int32
        let identity: Identity
        let originalFlags: UInt32
    }

    private struct PinnedDirectory {
        let descriptor: Int32
        let identity: Identity
        let originalMode: mode_t
    }

    private struct StagedReplacement {
        let name: String
        let descriptor: Int32
        let identity: Identity
        let originalFlags: UInt32
    }

    private final class CreationTransaction: @unchecked Sendable {
        let parentDescriptor: Int32
        let stagingName: String

        private let finalName: String
        private let rootIdentity: Identity
        private var isPublished = false
        private var isClosed = false

        private init(
            parentDescriptor: Int32,
            stagingName: String,
            finalName: String,
            rootIdentity: Identity
        ) {
            self.parentDescriptor = parentDescriptor
            self.stagingName = stagingName
            self.finalName = finalName
            self.rootIdentity = rootIdentity
        }

        static func begin(parentDirectory: URL, finalName: String) throws -> CreationTransaction {
            let parentDescriptor = try CaptureBundleStorage.openDirectory(
                at: parentDirectory.path,
                reportedPath: parentDirectory.path
            )
            do {
                for _ in 0 ..< 8 {
                    let stagingName = ".pendant-capture-\(UUID().uuidString).staging"
                    let result = stagingName.withCString {
                        mkdirat(parentDescriptor, $0, mode_t(0o700))
                    }
                    if result != 0 {
                        if errno == EEXIST { continue }
                        throw CaptureBundleStorage.posixError()
                    }

                    var status = stat()
                    let statusResult = stagingName.withCString {
                        fstatat(parentDescriptor, $0, &status, AT_SYMLINK_NOFOLLOW)
                    }
                    guard statusResult == 0,
                          status.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
                        stagingName.withCString {
                            _ = unlinkat(parentDescriptor, $0, AT_REMOVEDIR)
                        }
                        throw CaptureBundleError.unsafeFilesystemObject(path: stagingName)
                    }
                    return CreationTransaction(
                        parentDescriptor: parentDescriptor,
                        stagingName: stagingName,
                        finalName: finalName,
                        rootIdentity: Identity(device: status.st_dev, inode: status.st_ino)
                    )
                }
                throw CaptureBundleError.bundleAlreadyExists
            } catch {
                Darwin.close(parentDescriptor)
                throw error
            }
        }

        func publish(rootDescriptor: Int32) throws {
            guard !isPublished, !isClosed else {
                throw CaptureBundleError.bundleClosed
            }
            try requireName(stagingName, toReference: rootDescriptor)
            let result = stagingName.withCString { stagingPath in
                finalName.withCString { finalPath in
                    renameatx_np(
                        parentDescriptor,
                        stagingPath,
                        parentDescriptor,
                        finalPath,
                        UInt32(RENAME_EXCL)
                    )
                }
            }
            guard result == 0 else {
                if errno == EEXIST { throw CaptureBundleError.bundleAlreadyExists }
                throw CaptureBundleStorage.posixError()
            }

            // The live namespace commit has happened. Any later durability error
            // must leave the complete final bundle available for recovery.
            isPublished = true
            do {
                try requireName(finalName, toReference: rootDescriptor)
                try CaptureBundleStorage.synchronizeDirectoryDescriptor(parentDescriptor)
            } catch {
                closeParent()
                throw error
            }
            closeParent()
        }

        func discardIfUnpublished() {
            guard !isPublished, !isClosed else {
                closeParent()
                return
            }
            defer { closeParent() }

            let rootDescriptor = stagingName.withCString {
                openat(
                    parentDescriptor,
                    $0,
                    O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
                )
            }
            guard rootDescriptor >= 0 else { return }
            guard (try? requireName(stagingName, toReference: rootDescriptor)) != nil else {
                Darwin.close(rootDescriptor)
                return
            }
            guard fchmod(rootDescriptor, mode_t(0o700)) == 0 else {
                Darwin.close(rootDescriptor)
                return
            }

            let topLevelFiles = CaptureBundleFile.allCases.filter {
                CaptureBundleStorage.location(for: $0).directory == nil
            }
            guard remove(files: topLevelFiles, relativeTo: rootDescriptor) else {
                Darwin.close(rootDescriptor)
                return
            }

            for directoryName in CaptureBundleStorage.directoryNames {
                let directoryDescriptor = directoryName.withCString {
                    openat(
                        rootDescriptor,
                        $0,
                        O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
                    )
                }
                if directoryDescriptor < 0 {
                    guard errno == ENOENT else {
                        Darwin.close(rootDescriptor)
                        return
                    }
                    continue
                }
                guard fchmod(directoryDescriptor, mode_t(0o700)) == 0 else {
                    Darwin.close(directoryDescriptor)
                    Darwin.close(rootDescriptor)
                    return
                }
                let files = CaptureBundleFile.allCases.filter {
                    CaptureBundleStorage.location(for: $0).directory == directoryName
                }
                let removedFiles = remove(files: files, relativeTo: directoryDescriptor)
                Darwin.close(directoryDescriptor)
                guard removedFiles else {
                    Darwin.close(rootDescriptor)
                    return
                }
                let removeDirectoryResult = directoryName.withCString {
                    unlinkat(rootDescriptor, $0, AT_REMOVEDIR)
                }
                guard removeDirectoryResult == 0 || errno == ENOENT else {
                    Darwin.close(rootDescriptor)
                    return
                }
            }

            guard (try? requireName(stagingName, toReference: rootDescriptor)) != nil else {
                Darwin.close(rootDescriptor)
                return
            }
            Darwin.close(rootDescriptor)
            let removeRootResult = stagingName.withCString {
                unlinkat(parentDescriptor, $0, AT_REMOVEDIR)
            }
            guard removeRootResult == 0 || errno == ENOENT else { return }
            try? CaptureBundleStorage.synchronizeDirectoryDescriptor(parentDescriptor)
        }

        private func remove(
            files: [CaptureBundleFile],
            relativeTo parentDescriptor: Int32
        ) -> Bool {
            for file in files {
                let name = CaptureBundleStorage.location(for: file).name
                let descriptor = name.withCString {
                    openat(parentDescriptor, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                }
                if descriptor < 0 {
                    if errno == ENOENT { continue }
                    return false
                }
                var status = stat()
                let isOwnedRegularFile = fstat(descriptor, &status) == 0
                    && status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG)
                    && status.st_nlink == 1
                guard isOwnedRegularFile,
                      fchflags(descriptor, UInt32(status.st_flags) & ~UInt32(UF_APPEND)) == 0 else {
                    Darwin.close(descriptor)
                    return false
                }
                Darwin.close(descriptor)
                let result = name.withCString { unlinkat(parentDescriptor, $0, 0) }
                guard result == 0 || errno == ENOENT else { return false }
            }
            return true
        }

        private func requireName(_ name: String, toReference descriptor: Int32) throws {
            let descriptorIdentity = try CaptureBundleStorage.directoryIdentity(
                descriptor,
                reportedPath: name
            )
            var status = stat()
            let result = name.withCString {
                fstatat(parentDescriptor, $0, &status, AT_SYMLINK_NOFOLLOW)
            }
            guard result == 0,
                  status.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
                  descriptorIdentity == rootIdentity,
                  Identity(device: status.st_dev, inode: status.st_ino) == rootIdentity else {
                throw CaptureBundleError.unsafeFilesystemObject(path: name)
            }
        }

        private func closeParent() {
            guard !isClosed else { return }
            isClosed = true
            Darwin.close(parentDescriptor)
        }

        deinit {
            discardIfUnpublished()
        }
    }

    private final class DescriptorOwner: @unchecked Sendable {
        private let lock = NSLock()
        private var descriptors: Set<Int32> = []

        func adopt(_ descriptor: Int32) {
            _ = lock.withLock { descriptors.insert(descriptor) }
        }

        func close(_ descriptor: Int32) {
            let shouldClose = lock.withLock { descriptors.remove(descriptor) != nil }
            if shouldClose { Darwin.close(descriptor) }
        }

        func closeAll() {
            let owned = lock.withLock { () -> Set<Int32> in
                defer { descriptors.removeAll() }
                return descriptors
            }
            for descriptor in owned { Darwin.close(descriptor) }
        }

        deinit {
            closeAll()
        }
    }

    private static let directoryNames = ["raw", "audio", "flash", "integrity", "diagnostics"]
    private static let appendOnlyFiles: Set<CaptureBundleFile> = [
        .events,
        .notifications,
        .writes,
        .audioFrames,
        .flashPages,
        .flashLedger,
    ]
    private static let sealedDirectoryMode = mode_t(S_IRUSR | S_IXUSR)

    private let owner: DescriptorOwner
    private let rootDescriptor: Int32
    private let rootIdentity: Identity
    private let rootOriginalMode: mode_t
    private let directoryDescriptors: [String: PinnedDirectory]
    private var files: [CaptureBundleFile: PinnedFile]
    private let creationTransaction: CreationTransaction?
    private let releaseLock = NSLock()
    private var isReleased = false
    private var isNamespaceSealed = false
    private var isAppendProtectionActive = false

    private init(
        owner: DescriptorOwner,
        rootDescriptor: Int32,
        rootIdentity: Identity,
        rootOriginalMode: mode_t,
        directoryDescriptors: [String: PinnedDirectory],
        files: [CaptureBundleFile: PinnedFile],
        creationTransaction: CreationTransaction?
    ) {
        self.owner = owner
        self.rootDescriptor = rootDescriptor
        self.rootIdentity = rootIdentity
        self.rootOriginalMode = rootOriginalMode
        self.directoryDescriptors = directoryDescriptors
        self.files = files
        self.creationTransaction = creationTransaction
    }

    static func create(parentDirectory: URL, bundleName: String) throws -> CaptureBundleStorage {
        let transaction = try CreationTransaction.begin(
            parentDirectory: parentDirectory,
            finalName: bundleName
        )
        let rootDescriptor = try openDirectory(
            relativeTo: transaction.parentDescriptor,
            name: transaction.stagingName,
            reportedPath: transaction.stagingName
        )
        let owner = DescriptorOwner()
        owner.adopt(rootDescriptor)
        do {
            try acquireRootLease(rootDescriptor)
            let rootStatus = try directoryStatus(
                rootDescriptor,
                reportedPath: transaction.stagingName
            )
            var directories: [String: PinnedDirectory] = [:]
            for name in directoryNames {
                let result = name.withCString { mkdirat(rootDescriptor, $0, mode_t(0o700)) }
                guard result == 0 else { throw posixError() }
                let descriptor = try openDirectory(
                    relativeTo: rootDescriptor,
                    name: name,
                    reportedPath: name
                )
                owner.adopt(descriptor)
                let status = try directoryStatus(descriptor, reportedPath: name)
                directories[name] = PinnedDirectory(
                    descriptor: descriptor,
                    identity: status.identity,
                    originalMode: restorableDirectoryMode(status.mode)
                )
            }

            var files: [CaptureBundleFile: PinnedFile] = [:]
            for file in CaptureBundleFile.allCases {
                let location = location(for: file)
                let parent = location.directory.flatMap { directories[$0]?.descriptor }
                    ?? rootDescriptor
                let descriptor = try createRegularFile(
                    relativeTo: parent,
                    name: location.name,
                    reportedPath: file.rawValue
                )
                owner.adopt(descriptor)
                let status = try regularStatus(descriptor, reportedPath: file.rawValue)
                files[file] = PinnedFile(
                    descriptor: descriptor,
                    identity: status.identity,
                    originalFlags: status.flags
                )
            }
            let storage = CaptureBundleStorage(
                owner: owner,
                rootDescriptor: rootDescriptor,
                rootIdentity: rootStatus.identity,
                rootOriginalMode: restorableDirectoryMode(rootStatus.mode),
                directoryDescriptors: directories,
                files: files,
                creationTransaction: transaction
            )
            try storage.applyProtectionToPinnedObjects()
            for directory in directories.values {
                try storage.synchronizeDirectory(directory.descriptor)
            }
            try storage.synchronizeDirectory(rootDescriptor)
            try storage.sealNamespace()
            try storage.protectAppendOnlyFiles()
            try storage.validateNamespace()
            return storage
        } catch {
            _ = flock(rootDescriptor, LOCK_UN)
            owner.closeAll()
            throw error
        }
    }

    static func open(bundleURL: URL) throws -> CaptureBundleStorage {
        let rootDescriptor = try openDirectory(at: bundleURL.path, reportedPath: ".")
        let owner = DescriptorOwner()
        owner.adopt(rootDescriptor)
        do {
            try acquireRootLease(rootDescriptor)
            let rootStatus = try directoryStatus(rootDescriptor, reportedPath: ".")
            var directories: [String: PinnedDirectory] = [:]
            for name in directoryNames {
                let descriptor = try openDirectory(
                    relativeTo: rootDescriptor,
                    name: name,
                    reportedPath: name
                )
                owner.adopt(descriptor)
                let status = try directoryStatus(descriptor, reportedPath: name)
                directories[name] = PinnedDirectory(
                    descriptor: descriptor,
                    identity: status.identity,
                    originalMode: restorableDirectoryMode(status.mode)
                )
            }

            var files: [CaptureBundleFile: PinnedFile] = [:]
            for file in CaptureBundleFile.allCases {
                let location = location(for: file)
                let parent = location.directory.flatMap { directories[$0]?.descriptor }
                    ?? rootDescriptor
                let descriptor = try openRegularFile(
                    relativeTo: parent,
                    name: location.name,
                    reportedPath: file.rawValue,
                    accessFlags: O_RDONLY
                )
                owner.adopt(descriptor)
                let status = try regularStatus(descriptor, reportedPath: file.rawValue)
                files[file] = PinnedFile(
                    descriptor: descriptor,
                    identity: status.identity,
                    originalFlags: Self.appendOnlyFiles.contains(file)
                        ? status.flags & ~UInt32(UF_APPEND)
                        : status.flags
                )
            }
            let storage = CaptureBundleStorage(
                owner: owner,
                rootDescriptor: rootDescriptor,
                rootIdentity: rootStatus.identity,
                rootOriginalMode: restorableDirectoryMode(rootStatus.mode),
                directoryDescriptors: directories,
                files: files,
                creationTransaction: nil
            )
            try storage.sealNamespace()
            try storage.protectAppendOnlyFiles()
            try storage.validateNamespace()
            return storage
        } catch {
            _ = flock(rootDescriptor, LOCK_UN)
            owner.closeAll()
            throw error
        }
    }

    func release() {
        let shouldRelease = releaseLock.withLock { () -> Bool in
            guard !isReleased else { return false }
            isReleased = true
            return true
        }
        guard shouldRelease else { return }
        try? restoreAppendOnlyFlags()
        try? restoreNamespaceModes()
        _ = flock(rootDescriptor, LOCK_UN)
        owner.closeAll()
        creationTransaction?.discardIfUnpublished()
    }

    deinit {
        release()
    }

    func writeInitial(
        _ data: Data,
        to file: CaptureBundleFile,
        synchronizer: any FileSynchronizer,
        barrier: CaptureDurabilityBarrier
    ) throws {
        try replace(
            file,
            data: data,
            synchronizer: synchronizer,
            barrier: barrier
        )
    }

    func publish() throws {
        guard !isReleased, let creationTransaction else {
            throw CaptureBundleError.bundleClosed
        }
        try validateNamespace()
        try creationTransaction.publish(rootDescriptor: rootDescriptor)
        try validateNamespace()
    }

    func openAppendHandles(for requestedFiles: [CaptureBundleFile]) throws -> [CaptureBundleFile: FileHandle] {
        var handles: [CaptureBundleFile: FileHandle] = [:]
        do {
            for file in requestedFiles {
                let pinned = try validated(file)
                let location = Self.location(for: file)
                let parent = try parentDescriptor(for: location.directory)
                let descriptor = try Self.openRegularFile(
                    relativeTo: parent,
                    name: location.name,
                    reportedPath: file.rawValue,
                    accessFlags: O_WRONLY | O_APPEND
                )
                let identity = try Self.regularIdentity(descriptor, reportedPath: file.rawValue)
                guard identity == pinned.identity else {
                    Darwin.close(descriptor)
                    throw CaptureBundleError.unsafeFilesystemObject(path: file.rawValue)
                }
                let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
                try handle.seekToEnd()
                handles[file] = handle
                _ = try validated(file)
            }
            return handles
        } catch {
            for handle in handles.values { try? handle.close() }
            throw error
        }
    }

    func validate(_ file: CaptureBundleFile) throws {
        _ = try validated(file)
    }

    func validateNamespace() throws {
        _ = try parentDescriptor(for: nil)
        for name in Self.directoryNames {
            _ = try parentDescriptor(for: name)
        }
        for file in CaptureBundleFile.allCases {
            _ = try validated(file)
        }
    }

    func prepareForManifestPublication() throws {
        try validateNamespace()
    }

    func read(_ file: CaptureBundleFile) throws -> Data {
        let pinned = try validated(file)
        let data = try Self.readAll(descriptor: pinned.descriptor)
        _ = try validated(file)
        return data
    }

    func read(_ file: CaptureBundleFile, offset: UInt64, count: Int) throws -> Data {
        let pinned = try validated(file)
        let data = try Self.read(
            descriptor: pinned.descriptor,
            offset: offset,
            count: count
        )
        _ = try validated(file)
        return data
    }

    func truncate(
        _ file: CaptureBundleFile,
        at offset: UInt64,
        synchronizer: any FileSynchronizer,
        barrier: CaptureDurabilityBarrier
    ) throws {
        guard let count = Int(exactly: offset) else { throw POSIXError(.EOVERFLOW) }
        let prefix = try read(file, offset: 0, count: count)
        guard prefix.count == count else { throw POSIXError(.EINVAL) }
        try replace(
            file,
            data: prefix,
            synchronizer: synchronizer,
            barrier: barrier
        )
    }

    func digest(_ file: CaptureBundleFile) throws -> SHA256Digest {
        let expectedByteCount = try byteCount(file)
        let result = try digest(file, prefixByteCount: expectedByteCount)
        guard try byteCount(file) == expectedByteCount else {
            throw CaptureBundleError.persistedRangeMismatch(file)
        }
        return result
    }

    func byteCount(_ file: CaptureBundleFile) throws -> UInt64 {
        let pinned = try validated(file)
        let status = try Self.regularStatus(
            pinned.descriptor,
            reportedPath: file.rawValue
        )
        guard let count = UInt64(exactly: status.byteCount) else {
            throw POSIXError(.EOVERFLOW)
        }
        _ = try validated(file)
        return count
    }

    func digest(
        _ file: CaptureBundleFile,
        prefixByteCount: UInt64
    ) throws -> SHA256Digest {
        let pinned = try validated(file)
        let initialStatus = try Self.regularStatus(
            pinned.descriptor,
            reportedPath: file.rawValue
        )
        guard let initialByteCount = UInt64(exactly: initialStatus.byteCount),
              initialByteCount >= prefixByteCount else {
            throw CaptureBundleError.persistedRangeMismatch(file)
        }
        var stream = StreamingSHA256()
        var offset: UInt64 = 0
        while offset < prefixByteCount {
            let remaining = prefixByteCount - offset
            let requestedCount = Int(min(remaining, 1_048_576))
            let chunk = try Self.read(
                descriptor: pinned.descriptor,
                offset: offset,
                count: requestedCount
            )
            guard chunk.count == requestedCount else {
                throw CaptureBundleError.persistedRangeMismatch(file)
            }
            stream.update(chunk)
            let (next, overflow) = offset.addingReportingOverflow(UInt64(chunk.count))
            guard !overflow else { throw POSIXError(.EOVERFLOW) }
            offset = next
        }
        let finalStatus = try Self.regularStatus(
            pinned.descriptor,
            reportedPath: file.rawValue
        )
        guard finalStatus.identity == initialStatus.identity,
              finalStatus.byteCount == initialStatus.byteCount else {
            throw CaptureBundleError.persistedRangeMismatch(file)
        }
        _ = try validated(file)
        return stream.finalize()
    }

    func replace(
        _ file: CaptureBundleFile,
        data: Data,
        synchronizer: any FileSynchronizer,
        barrier: CaptureDurabilityBarrier
    ) throws {
        let location = Self.location(for: file)
        try withUnsealedParent(location.directory) {
            let oldPinned = try validated(file)
            let protectsAppends = isAppendProtectionActive
                && Self.appendOnlyFiles.contains(file)
            let parent = try parentDescriptor(for: location.directory)
            let staged = try stageReplacement(
                for: file,
                data: data,
                parent: parent,
                directory: location.directory,
                synchronizer: synchronizer,
                barrier: barrier
            )
            if protectsAppends {
                try publishAppendOnlyReplacement(
                    staged,
                    over: oldPinned,
                    file: file,
                    destinationName: location.name,
                    directory: location.directory,
                    parent: parent,
                    synchronizer: synchronizer
                )
            } else {
                try publishOrdinaryReplacement(
                    staged,
                    over: oldPinned,
                    file: file,
                    destinationName: location.name,
                    directory: location.directory,
                    parent: parent
                )
            }
        }
        try validateNamespace()
    }
}

private extension CaptureBundleStorage {
    static func location(for file: CaptureBundleFile) -> (directory: String?, name: String) {
        let components = file.rawValue.split(separator: "/", omittingEmptySubsequences: true)
        if components.count == 1 {
            return (nil, String(components[0]))
        }
        return (String(components[0]), String(components[1]))
    }

    private func stageReplacement(
        for file: CaptureBundleFile,
        data: Data,
        parent: Int32,
        directory: String?,
        synchronizer: any FileSynchronizer,
        barrier: CaptureDurabilityBarrier
    ) throws -> StagedReplacement {
        let destinationName = Self.location(for: file).name
        let temporaryName = ".\(destinationName).\(UUID().uuidString).tmp"
        let descriptor = try Self.createRegularFile(
            relativeTo: parent,
            name: temporaryName,
            reportedPath: temporaryName
        )
        owner.adopt(descriptor)
        do {
            guard try parentDescriptor(for: directory) == parent else {
                throw CaptureBundleError.unsafeFilesystemObject(path: directory ?? ".")
            }
            try applyProtection(to: descriptor)
            try Self.writeAll(data, descriptor: descriptor)
            guard try parentDescriptor(for: directory) == parent else {
                throw CaptureBundleError.unsafeFilesystemObject(path: directory ?? ".")
            }
            try synchronize(descriptor, with: synchronizer, barrier: barrier)
            guard try parentDescriptor(for: directory) == parent else {
                throw CaptureBundleError.unsafeFilesystemObject(path: directory ?? ".")
            }
            try validateNamespace()
            let status = try Self.regularStatus(
                descriptor,
                reportedPath: temporaryName
            )
            return StagedReplacement(
                name: temporaryName,
                descriptor: descriptor,
                identity: status.identity,
                originalFlags: status.flags
            )
        } catch {
            _ = temporaryName.withCString { unlinkat(parent, $0, 0) }
            owner.close(descriptor)
            throw error
        }
    }

    private func publishOrdinaryReplacement(
        _ staged: StagedReplacement,
        over oldPinned: PinnedFile,
        file: CaptureBundleFile,
        destinationName: String,
        directory: String?,
        parent: Int32
    ) throws {
        var didRename = false
        do {
            _ = try validated(file)
            let result = staged.name.withCString { temporary in
                destinationName.withCString { destination in
                    renameat(parent, temporary, parent, destination)
                }
            }
            guard result == 0 else { throw Self.posixError() }
            didRename = true
            files[file] = PinnedFile(
                descriptor: staged.descriptor,
                identity: staged.identity,
                originalFlags: staged.originalFlags
            )
            owner.close(oldPinned.descriptor)
            try validateNamespace()
            guard try parentDescriptor(for: directory) == parent else {
                throw CaptureBundleError.unsafeFilesystemObject(path: directory ?? ".")
            }
            try synchronizeDirectory(parent)
            try validateNamespace()
        } catch {
            if !didRename {
                _ = staged.name.withCString { unlinkat(parent, $0, 0) }
                owner.close(staged.descriptor)
            }
            throw error
        }
    }

    private func publishAppendOnlyReplacement(
        _ staged: StagedReplacement,
        over oldPinned: PinnedFile,
        file: CaptureBundleFile,
        destinationName: String,
        directory: String?,
        parent: Int32,
        synchronizer: any FileSynchronizer
    ) throws {
        let protectedFlags = oldPinned.originalFlags | UInt32(UF_APPEND)
        var didClearOldProtection = false
        var didSwap = false
        var didCommit = false
        do {
            _ = try validated(file)
            try Self.setFlags(oldPinned.originalFlags, on: oldPinned.descriptor)
            didClearOldProtection = true
            _ = try validated(file, requireAppendProtection: false)

            try Self.swapNames(
                staged.name,
                destinationName,
                relativeTo: parent
            )
            didSwap = true
            try Self.validateRegularName(
                descriptor: staged.descriptor,
                relativeTo: parent,
                name: destinationName,
                reportedPath: file.rawValue
            )
            try Self.validateRegularName(
                descriptor: oldPinned.descriptor,
                relativeTo: parent,
                name: staged.name,
                reportedPath: staged.name
            )
            files[file] = PinnedFile(
                descriptor: staged.descriptor,
                identity: staged.identity,
                originalFlags: oldPinned.originalFlags
            )
            try Self.setFlags(protectedFlags, on: staged.descriptor)
            try validateNamespace()
            guard try parentDescriptor(for: directory) == parent else {
                throw CaptureBundleError.unsafeFilesystemObject(path: directory ?? ".")
            }
            try synchronizeDirectory(parent)
            try synchronize(
                staged.descriptor,
                with: synchronizer,
                barrier: .recoveryReplacementPublication
            )
            try validateNamespace()

            let unlinkResult = staged.name.withCString { unlinkat(parent, $0, 0) }
            guard unlinkResult == 0 else { throw Self.posixError() }
            didCommit = true
            owner.close(oldPinned.descriptor)
            try synchronizeDirectory(parent)
            try validateNamespace()
        } catch {
            let operationError = error
            guard !didCommit else { throw operationError }
            if didSwap {
                do {
                    try rollbackAppendOnlyReplacement(
                        staged,
                        to: oldPinned,
                        file: file,
                        destinationName: destinationName,
                        parent: parent
                    )
                } catch {
                    throw error
                }
            } else {
                var restorationError: Error?
                if didClearOldProtection {
                    do {
                        try Self.setFlags(protectedFlags, on: oldPinned.descriptor)
                    } catch {
                        restorationError = error
                    }
                }
                _ = staged.name.withCString { unlinkat(parent, $0, 0) }
                owner.close(staged.descriptor)
                if let restorationError { throw restorationError }
            }
            throw operationError
        }
    }

    private func rollbackAppendOnlyReplacement(
        _ staged: StagedReplacement,
        to oldPinned: PinnedFile,
        file: CaptureBundleFile,
        destinationName: String,
        parent: Int32
    ) throws {
        try Self.setFlags(staged.originalFlags, on: staged.descriptor)
        do {
            try Self.swapNames(
                staged.name,
                destinationName,
                relativeTo: parent
            )
        } catch {
            try? Self.setFlags(
                oldPinned.originalFlags | UInt32(UF_APPEND),
                on: staged.descriptor
            )
            throw error
        }
        files[file] = oldPinned
        try Self.setFlags(
            oldPinned.originalFlags | UInt32(UF_APPEND),
            on: oldPinned.descriptor
        )
        try validateNamespace()
        let unlinkResult = staged.name.withCString { unlinkat(parent, $0, 0) }
        guard unlinkResult == 0 else { throw Self.posixError() }
        owner.close(staged.descriptor)
        try synchronizeDirectory(parent)
        try validateNamespace()
    }

    static func swapNames(
        _ first: String,
        _ second: String,
        relativeTo parent: Int32
    ) throws {
        let result = first.withCString { firstName in
            second.withCString { secondName in
                renameatx_np(
                    parent,
                    firstName,
                    parent,
                    secondName,
                    UInt32(RENAME_SWAP)
                )
            }
        }
        guard result == 0 else { throw posixError() }
    }

    static func restorableDirectoryMode(_ mode: mode_t) -> mode_t {
        mode == sealedDirectoryMode ? mode | mode_t(S_IWUSR) : mode
    }

    func protectAppendOnlyFiles() throws {
        guard !isAppendProtectionActive else { return }
        var changed: [(descriptor: Int32, flags: UInt32)] = []
        do {
            for file in Self.appendOnlyFiles {
                guard let pinned = files[file] else {
                    throw CaptureBundleError.unsafeFilesystemObject(path: file.rawValue)
                }
                let status = try Self.regularStatus(
                    pinned.descriptor,
                    reportedPath: file.rawValue
                )
                let protectedFlags = pinned.originalFlags | UInt32(UF_APPEND)
                guard status.identity == pinned.identity,
                      status.flags == pinned.originalFlags || status.flags == protectedFlags else {
                    throw CaptureBundleError.unsafeFilesystemObject(path: file.rawValue)
                }
                if status.flags != protectedFlags {
                    try Self.setFlags(protectedFlags, on: pinned.descriptor)
                    changed.append((pinned.descriptor, status.flags))
                }
            }
            isAppendProtectionActive = true
        } catch {
            for item in changed.reversed() {
                _ = fchflags(item.descriptor, item.flags)
            }
            throw error
        }
    }

    func restoreAppendOnlyFlags() throws {
        guard isAppendProtectionActive else { return }
        for file in Self.appendOnlyFiles {
            guard let pinned = files[file] else {
                throw CaptureBundleError.unsafeFilesystemObject(path: file.rawValue)
            }
            try Self.setFlags(pinned.originalFlags, on: pinned.descriptor)
        }
        isAppendProtectionActive = false
    }

    func sealNamespace() throws {
        guard !isNamespaceSealed else { return }
        var changed: [(descriptor: Int32, mode: mode_t)] = []
        do {
            for directory in directoryDescriptors.values {
                try Self.setMode(Self.sealedDirectoryMode, on: directory.descriptor)
                changed.append((directory.descriptor, directory.originalMode))
            }
            try Self.setMode(Self.sealedDirectoryMode, on: rootDescriptor)
            changed.append((rootDescriptor, rootOriginalMode))
            isNamespaceSealed = true
        } catch {
            for item in changed.reversed() {
                _ = fchmod(item.descriptor, item.mode)
            }
            throw error
        }
    }

    func restoreNamespaceModes() throws {
        guard isNamespaceSealed else { return }
        for directory in directoryDescriptors.values {
            try Self.setMode(directory.originalMode, on: directory.descriptor)
        }
        try Self.setMode(rootOriginalMode, on: rootDescriptor)
        isNamespaceSealed = false
    }

    func withUnsealedParent<T>(
        _ directory: String?,
        perform operation: () throws -> T
    ) throws -> T {
        guard isNamespaceSealed else {
            throw CaptureBundleError.unsafeFilesystemObject(path: directory ?? ".")
        }
        let descriptor = try parentDescriptor(for: directory)
        let originalMode: mode_t
        if let directory {
            guard let pinned = directoryDescriptors[directory] else {
                throw CaptureBundleError.unsafeFilesystemObject(path: directory)
            }
            originalMode = pinned.originalMode
        } else {
            originalMode = rootOriginalMode
        }
        try Self.setMode(originalMode, on: descriptor)

        let operationResult: Result<T, Error>
        do {
            guard try parentDescriptor(for: directory) == descriptor else {
                throw CaptureBundleError.unsafeFilesystemObject(path: directory ?? ".")
            }
            operationResult = .success(try operation())
        } catch {
            operationResult = .failure(error)
        }

        do {
            try Self.setMode(Self.sealedDirectoryMode, on: descriptor)
            guard try parentDescriptor(for: directory) == descriptor else {
                throw CaptureBundleError.unsafeFilesystemObject(path: directory ?? ".")
            }
        } catch {
            throw error
        }
        return try operationResult.get()
    }

    static func setMode(_ mode: mode_t, on descriptor: Int32) throws {
        guard fchmod(descriptor, mode) == 0 else { throw posixError() }
    }

    static func setFlags(_ flags: UInt32, on descriptor: Int32) throws {
        guard fchflags(descriptor, flags) == 0 else { throw posixError() }
    }

    func parentDescriptor(for directory: String?) throws -> Int32 {
        guard let directory else {
            let identity = try Self.directoryIdentity(rootDescriptor, reportedPath: ".")
            guard identity == rootIdentity else {
                throw CaptureBundleError.unsafeFilesystemObject(path: ".")
            }
            return rootDescriptor
        }
        guard let pinned = directoryDescriptors[directory] else {
            throw CaptureBundleError.unsafeFilesystemObject(path: directory)
        }
        let descriptorIdentity = try Self.directoryIdentity(
            pinned.descriptor,
            reportedPath: directory
        )
        var status = stat()
        let result = directory.withCString {
            fstatat(rootDescriptor, $0, &status, AT_SYMLINK_NOFOLLOW)
        }
        guard result == 0,
              status.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              descriptorIdentity == pinned.identity,
              Identity(device: status.st_dev, inode: status.st_ino) == pinned.identity else {
            throw CaptureBundleError.unsafeFilesystemObject(path: directory)
        }
        return pinned.descriptor
    }

    private func validated(
        _ file: CaptureBundleFile,
        requireAppendProtection: Bool = true
    ) throws -> PinnedFile {
        guard !isReleased, let pinned = files[file] else {
            throw CaptureBundleError.bundleClosed
        }
        let descriptorStatus = try Self.regularStatus(
            pinned.descriptor,
            reportedPath: file.rawValue
        )
        let hasRequiredAppendProtection = !requireAppendProtection
            || !isAppendProtectionActive
            || !Self.appendOnlyFiles.contains(file)
            || descriptorStatus.flags & UInt32(UF_APPEND) != 0
        guard descriptorStatus.identity == pinned.identity,
              hasRequiredAppendProtection else {
            throw CaptureBundleError.unsafeFilesystemObject(path: file.rawValue)
        }
        let location = Self.location(for: file)
        let parent = try parentDescriptor(for: location.directory)
        var status = stat()
        let result = location.name.withCString { name in
            fstatat(parent, name, &status, AT_SYMLINK_NOFOLLOW)
        }
        guard result == 0,
              status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              status.st_nlink == 1,
              Identity(device: status.st_dev, inode: status.st_ino) == pinned.identity else {
            throw CaptureBundleError.unsafeFilesystemObject(path: file.rawValue)
        }
        return pinned
    }

    static func acquireRootLease(_ descriptor: Int32) throws {
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK { throw CaptureBundleError.bundleInUse }
            throw posixError()
        }
    }

    static func openDirectory(at path: String, reportedPath: String) throws -> Int32 {
        let descriptor = path.withCString {
            Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else {
            throw CaptureBundleError.unsafeFilesystemObject(path: reportedPath)
        }
        do {
            try validateDirectory(descriptor, reportedPath: reportedPath)
            return descriptor
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    static func openDirectory(
        relativeTo parent: Int32,
        name: String,
        reportedPath: String
    ) throws -> Int32 {
        let descriptor = name.withCString {
            openat(parent, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else {
            throw CaptureBundleError.unsafeFilesystemObject(path: reportedPath)
        }
        do {
            let descriptorIdentity = try directoryIdentity(
                descriptor,
                reportedPath: reportedPath
            )
            var status = stat()
            let result = name.withCString {
                fstatat(parent, $0, &status, AT_SYMLINK_NOFOLLOW)
            }
            guard result == 0,
                  status.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
                  Identity(device: status.st_dev, inode: status.st_ino) == descriptorIdentity else {
                throw CaptureBundleError.unsafeFilesystemObject(path: reportedPath)
            }
            return descriptor
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    static func validateDirectory(_ descriptor: Int32, reportedPath: String) throws {
        _ = try directoryIdentity(descriptor, reportedPath: reportedPath)
    }

    private static func directoryIdentity(
        _ descriptor: Int32,
        reportedPath: String
    ) throws -> Identity {
        try directoryStatus(descriptor, reportedPath: reportedPath).identity
    }

    private static func directoryStatus(
        _ descriptor: Int32,
        reportedPath: String
    ) throws -> (identity: Identity, mode: mode_t) {
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              status.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            throw CaptureBundleError.unsafeFilesystemObject(path: reportedPath)
        }
        return (
            Identity(device: status.st_dev, inode: status.st_ino),
            status.st_mode & mode_t(0o7777)
        )
    }

    static func createRegularFile(
        relativeTo parent: Int32,
        name: String,
        reportedPath: String
    ) throws -> Int32 {
        let descriptor = name.withCString {
            openat(
                parent,
                $0,
                O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                mode_t(0o600)
            )
        }
        guard descriptor >= 0 else { throw posixError() }
        do {
            try validateRegularName(
                descriptor: descriptor,
                relativeTo: parent,
                name: name,
                reportedPath: reportedPath
            )
            return descriptor
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    static func openRegularFile(
        relativeTo parent: Int32,
        name: String,
        reportedPath: String,
        accessFlags: Int32
    ) throws -> Int32 {
        let descriptor = name.withCString {
            openat(parent, $0, accessFlags | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else {
            throw CaptureBundleError.unsafeFilesystemObject(path: reportedPath)
        }
        do {
            try validateRegularName(
                descriptor: descriptor,
                relativeTo: parent,
                name: name,
                reportedPath: reportedPath
            )
            return descriptor
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    private static func regularIdentity(
        _ descriptor: Int32,
        reportedPath: String
    ) throws -> Identity {
        try regularStatus(descriptor, reportedPath: reportedPath).identity
    }

    private static func regularStatus(
        _ descriptor: Int32,
        reportedPath: String
    ) throws -> (identity: Identity, flags: UInt32, byteCount: off_t) {
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              status.st_nlink == 1 else {
            throw CaptureBundleError.unsafeFilesystemObject(path: reportedPath)
        }
        return (
            Identity(device: status.st_dev, inode: status.st_ino),
            status.st_flags,
            status.st_size
        )
    }

    static func validateRegularName(
        descriptor: Int32,
        relativeTo parent: Int32,
        name: String,
        reportedPath: String
    ) throws {
        let descriptorIdentity = try regularIdentity(
            descriptor,
            reportedPath: reportedPath
        )
        var status = stat()
        let result = name.withCString {
            fstatat(parent, $0, &status, AT_SYMLINK_NOFOLLOW)
        }
        guard result == 0,
              status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              status.st_nlink == 1,
              Identity(device: status.st_dev, inode: status.st_ino) == descriptorIdentity else {
            throw CaptureBundleError.unsafeFilesystemObject(path: reportedPath)
        }
    }

    static func readAll(descriptor: Int32) throws -> Data {
        var result = Data()
        var offset: UInt64 = 0
        while true {
            let chunk = try read(descriptor: descriptor, offset: offset, count: 1_048_576)
            guard !chunk.isEmpty else { return result }
            result.append(chunk)
            let (next, overflow) = offset.addingReportingOverflow(UInt64(chunk.count))
            guard !overflow else { throw POSIXError(.EOVERFLOW) }
            offset = next
        }
    }

    static func read(descriptor: Int32, offset: UInt64, count: Int) throws -> Data {
        guard count >= 0, let signedOffset = off_t(exactly: offset) else {
            throw POSIXError(.EOVERFLOW)
        }
        var data = Data(count: count)
        var total = 0
        try data.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            while total < count {
                let amount = pread(
                    descriptor,
                    base.advanced(by: total),
                    count - total,
                    signedOffset + off_t(total)
                )
                if amount > 0 {
                    total += amount
                } else if amount == 0 {
                    break
                } else if errno != EINTR {
                    throw posixError()
                }
            }
        }
        if total < count { data.removeSubrange(total ..< data.count) }
        return data
    }

    static func writeAll(_ data: Data, descriptor: Int32) throws {
        var total = 0
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            while total < data.count {
                let amount = pwrite(
                    descriptor,
                    base.advanced(by: total),
                    data.count - total,
                    off_t(total)
                )
                if amount > 0 {
                    total += amount
                } else if amount < 0, errno == EINTR {
                    continue
                } else {
                    throw posixError()
                }
            }
        }
    }

    func synchronize(
        _ descriptor: Int32,
        with synchronizer: any FileSynchronizer,
        barrier: CaptureDurabilityBarrier
    ) throws {
        let duplicate = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
        guard duplicate >= 0 else { throw Self.posixError() }
        let handle = FileHandle(fileDescriptor: duplicate, closeOnDealloc: true)
        defer { try? handle.close() }
        try synchronizer.synchronize(handle, at: barrier)
    }

    func synchronizeDirectory(_ descriptor: Int32) throws {
        try Self.synchronizeDirectoryDescriptor(descriptor)
    }

    static func synchronizeDirectoryDescriptor(_ descriptor: Int32) throws {
        guard fsync(descriptor) == 0 else {
            if errno == EINVAL || errno == ENOTSUP { return }
            throw Self.posixError()
        }
    }

    func applyProtectionToPinnedObjects() throws {
        try applyProtection(to: rootDescriptor)
        for directory in directoryDescriptors.values {
            try applyProtection(to: directory.descriptor)
        }
        for pinned in files.values { try applyProtection(to: pinned.descriptor) }
    }

    func applyProtection(to descriptor: Int32) throws {
        #if os(iOS) || os(tvOS) || os(watchOS)
        let path = try Self.currentPath(descriptor)
        try Self.requirePath(path, toName: descriptor)
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: path
        )
        try Self.requirePath(path, toName: descriptor)
        #else
        _ = descriptor
        #endif
    }

    static func currentPath(_ descriptor: Int32) throws -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard fcntl(descriptor, F_GETPATH, &buffer) == 0 else {
            throw posixError()
        }
        let end = buffer.firstIndex(of: 0) ?? buffer.endIndex
        return String(
            decoding: buffer[..<end].map { UInt8(bitPattern: $0) },
            as: UTF8.self
        )
    }

    static func requirePath(_ path: String, toName descriptor: Int32) throws {
        var descriptorStatus = stat()
        guard fstat(descriptor, &descriptorStatus) == 0 else {
            throw posixError()
        }
        var pathStatus = stat()
        let result = path.withCString { lstat($0, &pathStatus) }
        guard result == 0,
              pathStatus.st_mode & mode_t(S_IFMT)
                == descriptorStatus.st_mode & mode_t(S_IFMT),
              pathStatus.st_dev == descriptorStatus.st_dev,
              pathStatus.st_ino == descriptorStatus.st_ino else {
            throw CaptureBundleError.unsafeFilesystemObject(path: path)
        }
    }

    static func posixError() -> Error {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}
