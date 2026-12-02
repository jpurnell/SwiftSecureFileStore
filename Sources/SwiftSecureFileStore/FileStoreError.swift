/// Why an operation on a secure path was refused. Every case names the path, never its contents.
public enum FileStoreError: Error, Equatable, Sendable {
    /// The path was relative, or climbed upwards; secure paths are named absolutely.
    case unsafePath(String)
    /// The path could not be read: it is not there, or it could not be opened or decoded.
    case unreadable(String)
    /// The path is a symbolic link, whatever it points to.
    case symbolicLink(String)
    /// A directory where a file was expected, or a file where a directory was.
    case wrongKind(String)
    /// The path belongs to another user.
    case notOwned(String)
    /// The path can be entered or read by group or others.
    case permissive(String)
    /// Something is already at the path. Directory creation only.
    case alreadyExists(String)
    /// The advisory lock could not be acquired, or timed out. See ``FileStoreLock``.
    case lockUnavailable(String)
    /// The atomic replace did not complete; the old file is untouched.
    case writeFailed(String)
    /// ``SecureFileStore/read(_:maxSize:)`` refused a file past its size cap.
    case tooLarge(String)
}
