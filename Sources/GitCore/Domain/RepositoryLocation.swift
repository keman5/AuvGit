import Foundation

/// Stable path identity for opening, comparing, and looking up a known repository location.
/// This does not discover a repository root or authorize access to a file.
public enum RepositoryLocation {
    public static func key(for url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    public static func matches(_ first: URL, _ second: URL) -> Bool {
        key(for: first) == key(for: second)
    }
}
