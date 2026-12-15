import Foundation

struct SubtitleCue: Identifiable, Equatable {
    private(set) var id = UUID()
    var index: Int
    var start: TimeInterval
    var end: TimeInterval
    let text: String
    var fileLead: Double = 0
    var inferredEnd = false
    var languages: Set<CaptionLanguage> = []
    var secondary = false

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

    mutating func active(at time: TimeInterval, in cues: [SubtitleCue]) -> [SubtitleCue] {
        guard cue(at: time, in: cues) != nil else { return [] }
        var result = [SubtitleCue]()
        var next = index
        while next < cues.count, cues[next].start <= time {
            if cues[next].contains(time) { result.append(cues[next]) }
            next += 1
        }
        return result
    }

    mutating func overlaps(start: Double, end: Double, in cues: [SubtitleCue], limit: Int) -> [SubtitleCue] {
        _ = cue(at: start, in: cues)
        var result: [SubtitleCue] = []
        var i = index
        while i < cues.count, cues[i].start < end, result.count < limit, !Task.isCancelled {
            if cues[i].end > start { result.append(cues[i]) }
            i += 1
        }
        return result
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
