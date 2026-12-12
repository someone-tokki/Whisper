import Foundation

struct SubtitleCue: Identifiable, Equatable {
    let id = UUID()
    let index: Int
    let start: TimeInterval
    let end: TimeInterval
    let text: String

    func contains(_ time: TimeInterval) -> Bool {
        start <= time && time < end
    }
}

// Prefix maxima let a seek find the earliest still-active cue even when cues overlap.
struct SubtitleCursor {
    private var endBounds: [TimeInterval] = []
    private var index = 0
    private var lastTime: TimeInterval?

    init(_ cues: [SubtitleCue] = []) {
        var end = -Double.infinity
        endBounds = cues.map {
            end = max(end, $0.end)
            return end
        }
    }

    mutating func cue(at time: TimeInterval, in cues: [SubtitleCue]) -> SubtitleCue? {
        guard !cues.isEmpty, time.isFinite else { return nil }
        if let lastTime, time >= lastTime, time - lastTime <= 1 {
            while index < endBounds.count && endBounds[index] <= time { index += 1 }
        } else {
            var low = 0
            var high = endBounds.count
            while low < high {
                let middle = (low + high) / 2
                if endBounds[middle] <= time { low = middle + 1 } else { high = middle }
            }
            index = low
        }
        lastTime = time
        guard index < cues.count, cues[index].contains(time) else { return nil }
        return cues[index]
    }
}
