import Foundation

/// What an AI (or a test) can reach in an open project. The app's session implements it,
/// so models go through the same edit operations and undo stack as the interface.
@MainActor public protocol EditorHost: AnyObject {
    var project: Project { get }
    var playhead: MediaTime { get }
    var selection: Set<UUID> { get }
    @discardableResult func edit<T>(_ name: String, _ body: (inout Project) throws -> T) throws -> T
    func undo() -> Bool
    /// Transcribes any dialogue that has no transcript yet.
    func ensureTranscripts() async throws
    func audioLevels() async throws -> [UUID: AudioLevels]
    /// The finished picture at `time`, with captions, text and effects.
    func frameJPEG(at time: MediaTime, maxSide: Int) async throws -> Data
    func freezeFrame(clip: UUID, at time: MediaTime, duration: MediaTime) async throws
}
