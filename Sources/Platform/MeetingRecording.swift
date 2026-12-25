import Contracts
import Foundation

/// The two tracks of a meeting, being recorded into its folder as `me.mov` and `them.mov`.
@MainActor public protocol MeetingRecording: AnyObject {
    /// 30 a second, as in the dictation pill, in dBFS.
    var onLevels: ((_ me: Float, _ them: Float) -> Void)? { get set }
    var onSideLost: ((Side) -> Void)? { get set }
    var onSideBack: ((Side) -> Void)? { get set }
    /// A side's file can no longer be written. What it holds stays.
    var onWriteFailed: ((Side) -> Void)? { get set }
    /// Returns the sides that started.
    func start(in folder: URL, microphoneUID: String?) async -> Set<Side>
    /// While dictating.
    func leaveOutMicrophone(_ on: Bool)
    /// Returns the length in seconds.
    func stop() async -> Double
    /// After `stop`: how often each side had a gap of more than 50 ms, filled with silence.
    var gaps: [Side: Int] { get }
    /// After `stop`: the sides whose file couldn't be written to the end.
    var notWritten: Set<Side> { get }
}

extension MeetingRecording {
    public var gaps: [Side: Int] { [:] }
    public var notWritten: Set<Side> { [] }
}
