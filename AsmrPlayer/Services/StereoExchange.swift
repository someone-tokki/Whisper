import AVFoundation
import MediaToolbox

enum StereoExchange {
    // The tap runs on the audio thread. Never allocate or touch UI in process().
    static func swap(_ list: UnsafeMutablePointer<AudioBufferList>, frames: Int, bytesPerSample: Int) {
        guard frames > 0, bytesPerSample > 0, bytesPerSample <= 8 else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        guard !buffers.isEmpty, let first = buffers[0].mData else { return }
        let second: UnsafeMutableRawPointer
        let stride: Int
        if buffers.count == 2, buffers[0].mNumberChannels == 1, buffers[1].mNumberChannels == 1,
           let right = buffers[1].mData, Int(buffers[1].mDataByteSize) >= frames * bytesPerSample {
            second = right
            stride = bytesPerSample
        } else if buffers.count == 1 && buffers[0].mNumberChannels == 2 {
            second = first.advanced(by: bytesPerSample)
            stride = bytesPerSample * 2
        } else { return }
        guard Int(buffers[0].mDataByteSize) >= frames * stride else { return }
        if bytesPerSample == 4 {
            let left = first.assumingMemoryBound(to: UInt32.self)
            let right = second.assumingMemoryBound(to: UInt32.self)
            for i in 0..<frames {
                let j = i * (stride / 4)
                let value = left[j]
                left[j] = right[j]
                right[j] = value
            }
        } else {
            let left = first.assumingMemoryBound(to: UInt8.self)
            let right = second.assumingMemoryBound(to: UInt8.self)
            for i in 0..<frames {
                for k in 0..<bytesPerSample {
                    let j = i * stride + k
                    let value = left[j]
                    left[j] = right[j]
                    right[j] = value
                }
            }
        }
    }

    static func tap() -> MTAudioProcessingTap? {
        var callbacks = MTAudioProcessingTapCallbacks(version: 0, clientInfo: nil, init: { _, _, storage in
            let byteCount = UnsafeMutablePointer<Int>.allocate(capacity: 1)
            byteCount.initialize(to: 0)
            storage.pointee = UnsafeMutableRawPointer(byteCount)
        }, finalize: { tap in
            let count = MTAudioProcessingTapGetStorage(tap).assumingMemoryBound(to: Int.self)
            count.deinitialize(count: 1)
            count.deallocate()
        }, prepare: { tap, _, format in
            let f = format.pointee
            let planar = f.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
            let width = f.mChannelsPerFrame == 2 && f.mFormatID == kAudioFormatLinearPCM ?
                Int(f.mBytesPerFrame) / (planar ? 1 : 2) : 0
            MTAudioProcessingTapGetStorage(tap).assumingMemoryBound(to: Int.self).pointee = width
        }, unprepare: nil, process: { tap, count, _, list, written, flags in
            guard MTAudioProcessingTapGetSourceAudio(tap, count, list, flags, nil, written) == noErr else {
                written.pointee = 0
                return
            }
            let width = MTAudioProcessingTapGetStorage(tap).assumingMemoryBound(to: Int.self).pointee
            StereoExchange.swap(list, frames: written.pointee, bytesPerSample: width)
        })
        var tap: MTAudioProcessingTap?
        guard MTAudioProcessingTapCreate(nil, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tap) == noErr
        else { return nil }
        return tap
    }

    @MainActor
    static func mix(for asset: AVAsset) async -> AVAudioMix? {
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), tracks.count == 1,
              let track = tracks.first, let descriptions = try? await track.load(.formatDescriptions),
              !descriptions.isEmpty,
              descriptions.allSatisfy({ CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee.mChannelsPerFrame == 2 }),
              let tap = tap() else { return nil }
        let input = AVMutableAudioMixInputParameters(track: track)
        input.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [input]
        return mix
    }

    @MainActor
    static var usableRoute: Bool {
        let session = AVAudioSession.sharedInstance()
        let ports: [AVAudioSession.Port] = [.headphones, .builtInSpeaker, .bluetoothA2DP, .usbAudio]
        return session.outputNumberOfChannels == 2 && session.currentRoute.outputs.contains { ports.contains($0.portType) }
    }
}
