import AVFoundation
import Foundation

/// The two numbers TDLib needs for a round video note (`inputVideoNote`): its duration in
/// seconds and its `length`, the side of the square in pixels. TDLib does not read them from
/// the file, so when a send leaves them out the gateway measures the file it wrote, with
/// AVFoundation, before calling `sendMessage`.
enum VideoNoteMeasure {
    /// Telegram's limits for a video note (TDLib's `inputVideoNote`): 0 to 60 seconds, a side
    /// of 1 to 640 pixels.
    static let maxDuration = 60
    static let maxLength = 640

    /// Refuses a duration or length outside Telegram's limits (`400 invalid_request`).
    static func check(duration: Int?, length: Int?) throws {
        if let duration, duration > maxDuration { throw APIError.invalidRequest("media.duration", "video_note is at most \(maxDuration) seconds") }
        if let length, !(1...maxLength).contains(length) { throw APIError.invalidRequest("media.length", "video_note length must be 1 to \(maxLength) pixels") }
    }

    /// The duration (rounded to whole seconds) and length of the MP4 at `url`. The length is
    /// the shorter side of the picture as shown, at most 640: Telegram clips a video note to a
    /// circle, and a larger square is scaled down when played. Throws `400 invalid_request`
    /// on `media.data_base64` when the file has no video AVFoundation can read, and on
    /// `media.duration` when it is longer than a minute.
    static func measure(_ url: URL) async throws -> (duration: Int, length: Int) {
        let asset = AVURLAsset(url: url, options: [AVURLAssetOverrideMIMETypeKey: "video/mp4"])
        let unreadable = APIError.invalidRequest("media.data_base64", "video_note has no readable MP4 video")
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let (size, transform) = try? await track.load(.naturalSize, .preferredTransform),
              let time = try? await asset.load(.duration) else { throw unreadable }
        let shown = size.applying(transform)
        let side = min(abs(shown.width), abs(shown.height))
        let seconds = time.seconds
        guard side.isFinite, side >= 1, seconds.isFinite, seconds >= 0 else { throw unreadable }
        let duration = Int(seconds.rounded())
        try check(duration: duration, length: nil)
        return (duration, min(Int(side.rounded()), maxLength))
    }
}
