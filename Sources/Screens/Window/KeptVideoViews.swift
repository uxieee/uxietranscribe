import Contracts
import SwiftUI

/// The switch that keeps a file's video with its text: under the progress while it is transcribed, and above the text
/// afterwards while there is no copy.
struct KeepRow: View {
    let video: KeptVideo
    /// It was just pressed, so what was found is the answer to that.
    let wasPressed: Bool
    let keep: @MainActor (Bool) -> Void

    static func isOn(_ state: KeptVideo.State) -> Bool {
        [.waiting, .waitsForMeeting, .copying, .kept].contains(state)
    }

    private var title: String { "Keep the \(FilesModel.thing(video)) with the transcript" }

    /// The size before anything is copied, and that Time Machine doesn't take it.
    private var about: String {
        let size = "\(FilesModel.size(video.bytes)), left out of Time Machine"
        return video.state == .copying ? "Copying \(size)" : size
    }

    /// What stands in the way, or what it waits for.
    static func note(_ video: KeptVideo, wasPressed: Bool) -> String? {
        let thing = FilesModel.thing(video)
        return switch video.state {
        case .waitsForMeeting: "Waits for the meeting to end"
        case .noSpace: "Not enough space to keep the \(thing)."
        case .failed: "The \(thing) couldn't be kept."
        case .gone, .changed:
            wasPressed ? "The original isn't there any more." : "The \(thing) wasn't kept: the original is gone."
        default: nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 18) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).fontWeight(.medium)
                    Text(about).font(.system(size: 13)).monospacedDigit().foregroundStyle(Color.sub)
                }
                .fixedSize(horizontal: false, vertical: true)
                Toggle(title, isOn: Binding(get: { Self.isOn(video.state) }, set: { keep($0) }))
                    .toggleStyle(SwitchStyle()).labelsHidden()
            }
            if let note = Self.note(video, wasPressed: wasPressed) {
                Text(note).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.horizontal, 18).padding(.vertical, 12)
        .background(Color.side, in: .rect(cornerRadius: 14))
    }
}

/// A film over the text. A click on it plays and pauses.
struct FilmButton: View {
    let isPlaying: Bool
    let play: @MainActor () -> Void

    var body: some View {
        Button { play() } label: {
            // A film keeps its colours under the pointer: the hand, and on a page its two buttons, answer there.
            Color.clear.contentShape(.rect)
        }
        .buttonStyle(.bare)
        .accessibilityLabel(isPlaying ? "Pause" : "Play")
    }
}

/// Words that can be pressed, on the sky: in the sky's own word colour, which reads on all of it, with its fill
/// under the pointer.
private struct SkyButton: View {
    let words: String
    let action: @MainActor () -> Void

    var body: some View {
        Button { action() } label: {
            Text(words).font(.system(size: 13, weight: .medium)).foregroundStyle(Color.onSky)
                .padding(.horizontal, 10).frame(height: 30)
                .hoverFill(.skyRowHover, in: Capsule())
                .contentShape(.capsule)
        }
        .buttonStyle(.bare)
    }
}

/// The kept videos whose text isn't in the app any more, at the foot of the list. Never removed without being asked.
struct LeftOverRows: View {
    let videos: [LeftOverVideo]
    let show: @MainActor (URL) -> Void
    let remove: @MainActor (UUID) -> Void

    static func about(_ video: LeftOverVideo) -> String {
        "\(video.hasPicture ? "Video" : "Recording") without a transcript"
    }

    @ViewBuilder private func buttons(_ video: LeftOverVideo) -> some View {
        SkyButton(words: "Show in Finder") { show(video.url) }
        SkyButton(words: "Remove") { remove(video.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Color.ink.opacity(0.1).frame(height: 1).padding(.horizontal, 13).padding(.vertical, 6)
            ForEach(videos) { video in
                VStack(alignment: .leading, spacing: 1) {
                    Text(video.url.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Group {
                        Text(Self.about(video))
                        Text(FilesModel.size(video.bytes)).monospacedDigit()
                        if video.notRemoved { Text("It couldn't be removed.") }
                    }
                    .font(.system(size: 12.5)).foregroundStyle(Color.onSky)
                    // Side by side, and one under the other where the list is too narrow for both.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 2) { buttons(video) }
                        VStack(alignment: .leading, spacing: 0) { buttons(video) }
                    }
                    // The words of the first stand in line with those above.
                    .padding(.leading, -10)
                    .padding(.top, 2)
                }
                .padding(.horizontal, 13).padding(.vertical, 9)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("\(video.url.lastPathComponent), \(Self.about(video))")
            }
        }
    }
}
