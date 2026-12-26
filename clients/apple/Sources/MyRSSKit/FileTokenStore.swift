#if os(macOS)
import Darwin
import Foundation

/// Private local file credential storage for macOS, explicitly used instead of Keychain.
/// The secret is plaintext inside a private directory/file; it is never logged.
public final class FileTokenStore: TokenStore, @unchecked Sendable {
    public static var defaultURL: URL {
        let manager = FileManager.default
        let currentSupport = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let previousSandboxSupport = manager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/app.myrss.client/Data/Library/Application Support", isDirectory: true)
        let previousCredential = previousSandboxSupport
            .appendingPathComponent("MyRSS/credentials.json")
        // Preserve the current private credential file when this personal Mac
        // build becomes unsandboxed. New installs use normal Application Support.
        let support = currentSupport.path.contains("/Library/Containers/app.myrss.client/") ||
            !manager.fileExists(atPath: previousCredential.path)
            ? currentSupport : previousSandboxSupport
        return support
            .appendingPathComponent("MyRSS", isDirectory: true)
            .appendingPathComponent("credentials.json")
    }

    public let url: URL
    private let lock = NSLock()
    private struct Credential: Codable { let version: Int; let token: String }

    public init(url: URL = FileTokenStore.defaultURL) { self.url = url }

    public func readToken() throws -> String? {
        try lock.withLock {
            guard let directory = try openDirectory(create: false) else { return nil }
            defer { close(directory) }
            let file = openat(directory, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard file >= 0 else {
                if errno == ENOENT { return nil }
                throw StorageError.inaccessible
            }
            defer { close(file) }
            var info = stat()
            guard fstat(file, &info) == 0 else { throw StorageError.inaccessible }
            // A concurrent atomic replacement may unlink this already-open,
            // still-private inode. Its complete contents remain safe to read.
            try validate(info, allowUnlinked: true)
            guard info.st_size > 0, info.st_size <= 16_384 else { throw StorageError.invalidFormat }
            var bytes = [UInt8](repeating: 0, count: Int(info.st_size))
            let total = bytes.count
            var offset = 0
            while offset < total {
                let count = bytes.withUnsafeMutableBytes {
                    Darwin.read(file, $0.baseAddress!.advanced(by: offset), total - offset)
                }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw StorageError.inaccessible }
                offset += count
            }
            guard let credential = try? JSONDecoder().decode(Credential.self, from: Data(bytes)),
                  credential.version == 1,
                  let token = try? TokenValidation.validate(credential.token) else { throw StorageError.invalidFormat }
            return token
        }
    }

    public func saveToken(_ token: String) throws {
        let validated = try TokenValidation.validate(token)
        let data = try JSONEncoder().encode(Credential(version: 1, token: validated))
        guard data.count <= 16_384 else { throw StorageError.invalidFormat }
        try lock.withLock {
            guard let directory = try openDirectory(create: true) else { throw StorageError.inaccessible }
            defer { close(directory) }
            try validateDestination(directory)
            let temporary = ".credentials-\(UUID().uuidString).tmp"
            let file = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard file >= 0 else { throw StorageError.inaccessible }
            defer { close(file); unlinkat(directory, temporary, 0) }
            guard fchmod(file, 0o600) == 0 else { throw StorageError.inaccessible }
            var offset = 0
            while offset < data.count {
                let count = data.withUnsafeBytes {
                    Darwin.write(file, $0.baseAddress!.advanced(by: offset), data.count - offset)
                }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw StorageError.inaccessible }
                offset += count
            }
            guard fsync(file) == 0,
                  renameat(directory, temporary, directory, url.lastPathComponent) == 0,
                  fsync(directory) == 0 else { throw StorageError.inaccessible }
        }
    }

    public func deleteToken() throws {
        try lock.withLock {
            guard let directory = try openDirectory(create: false) else { return }
            defer { close(directory) }
            try validateDestination(directory)
            if unlinkat(directory, url.lastPathComponent, 0) != 0, errno != ENOENT { throw StorageError.inaccessible }
            guard fsync(directory) == 0 else { throw StorageError.inaccessible }
        }
    }

    private func validate(_ info: stat, allowUnlinked: Bool = false) throws {
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1 || (allowUnlinked && info.st_nlink == 0),
              info.st_mode & 0o777 == 0o600 else { throw StorageError.unsafePermissions }
    }

    private func validateDestination(_ directory: Int32) throws {
        var info = stat()
        // A concurrent rename can unlink the inode between name lookup and the
        // stat copy. It is the same safe regular-file replacement as a read of
        // an already-open inode, not an extra hard link or public file.
        if fstatat(directory, url.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0 { try validate(info, allowUnlinked: true) }
        else if errno != ENOENT { throw StorageError.inaccessible }
    }

    /// Anchor at the parent directory (Application Support or legacy container fallback)
    /// with `O_NOFOLLOW` and ownership/permission checks. The app-owned directory and file
    /// are opened relative to that descriptor, preventing symlink redirection even during atomic rename.
    private func openDirectory(create: Bool) throws -> Int32? {
        guard url.isFileURL, !["", ".", ".."].contains(url.lastPathComponent) else { throw StorageError.inaccessible }
        let privateDirectory = url.deletingLastPathComponent()
        let root = privateDirectory.deletingLastPathComponent()
        let anchor = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard anchor >= 0 else { throw StorageError.inaccessible }
        defer { close(anchor) }
        var rootInfo = stat()
        guard fstat(anchor, &rootInfo) == 0, rootInfo.st_uid == geteuid(), rootInfo.st_mode & 0o022 == 0 else {
            throw StorageError.unsafePermissions
        }
        let name = privateDirectory.lastPathComponent
        var directory = openat(anchor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if directory < 0, errno == ENOENT {
            guard create else { return nil }
            guard mkdirat(anchor, name, 0o700) == 0 || errno == EEXIST else { throw StorageError.inaccessible }
            directory = openat(anchor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard directory >= 0 else { throw StorageError.inaccessible }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == geteuid(), fchmod(directory, 0o700) == 0 else {
            close(directory)
            throw StorageError.unsafePermissions
        }
        return directory
    }

    public enum StorageError: LocalizedError {
        case inaccessible, unsafePermissions, invalidFormat
        public var errorDescription: String? {
            switch self {
            case .inaccessible: "无法访问本机凭据文件，请检查文件路径与访问权限。"
            case .unsafePermissions: "凭据文件必须属于当前用户、权限为 0600，且不能是链接。"
            case .invalidFormat: "本机凭据文件格式无效，请重新保存令牌。"
            }
        }
    }
}

public typealias PlatformTokenStore = FileTokenStore
#else
public typealias PlatformTokenStore = KeychainTokenStore
#endif
