//
//  Created by Dimitrios Chatzieleftheriou on 10/06/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import AVFoundation
import CoreAudio

var maxFramesPerSlice: AVAudioFrameCount = 8192

final class AudioRendererContext {
    let waiting = Atomic<Bool>(false)
    /// Whether the decoder waits at a hold (`AudioEntryOptions.holdTime`), not for room
    let decoderHolds = Atomic<Bool>(false)

    let lock = UnfairLock()

    let bufferContext: BufferContext

    let audioBuffer: AudioBuffer
    let inOutAudioBufferList: UnsafeMutablePointer<AudioBufferList>

    let packetsSemaphore = DispatchSemaphore(value: 0)

    let framesRequiredToStartPlaying: Double
    let framesRequiredAfterRebuffering: Double
    let framesRequiredForDataAfterSeekPlaying: Double

    let waitingForDataAfterSeekFrameCount = Atomic<Int32>(0)

    private let configuration: AudioPlayerConfiguration

    /// Blends waiting for their start, in the order of their entries (under `lock`)
    var pendingBlends: [PendingBlend] = []
    /// Renderer output: the blends with a tail, to render one again after a queue change (under
    /// `lock`). Changed off the render thread only, so a tail is never freed there; cleared when the
    /// audio is dropped (an old tail no longer belongs to what is rendered).
    var keptBlends: [PendingBlend] = []
    /// Renderer output: while the player sets up rendering a blend again, nothing is rendered or decoded
    let rerendering = Atomic<Bool>(false)
    /// Counts `resetBuffers()`, so the render step drops a blend running when the audio is dropped (under `lock`)
    private(set) var resetCount = 0

    init(configuration: AudioPlayerConfiguration, outputAudioFormat: AVAudioFormat) {
        self.configuration = configuration

        let canonicalStream = outputAudioFormat.basicStreamDescription

        framesRequiredToStartPlaying = Double(canonicalStream.mSampleRate) * Double(configuration.secondsRequiredToStartPlaying)
        framesRequiredAfterRebuffering = Double(canonicalStream.mSampleRate) * Double(configuration.secondsRequiredToStartPlayingAfterBufferUnderrun)
        framesRequiredForDataAfterSeekPlaying = Double(canonicalStream.mSampleRate) * Double(configuration.gracePeriodAfterSeekInSeconds)

        let dataByteSize = Int(canonicalStream.mSampleRate * configuration.bufferSizeInSeconds) * Int(canonicalStream.mBytesPerFrame)
        inOutAudioBufferList = allocateBufferList(dataByteSize: dataByteSize)

        audioBuffer = inOutAudioBufferList[0].mBuffers

        let bufferTotalFrameCount = UInt32(dataByteSize) / canonicalStream.mBytesPerFrame

        bufferContext = BufferContext(sizeInBytes: canonicalStream.mBytesPerFrame,
                                      totalFrameCount: bufferTotalFrameCount)
    }

    func fillSilenceAudioBuffer() {
        let count = Int(bufferContext.totalFrameCount * bufferContext.sizeInBytes)
        memset(audioBuffer.mData, 0, count)
    }

    /// Deallocates buffer resources
    func clean() {
        inOutAudioBufferList.deallocate()
        audioBuffer.mData?.deallocate()
    }

    /// Resets the `BufferContext`
    func resetBuffers() {
        lock.lock(); defer { lock.unlock() }
        bufferContext.frameStartIndex = 0
        bufferContext.frameUsedCount = 0
        bufferContext.framePendingCount = 0
        pendingBlends.removeAll()
        keptBlends.removeAll()
        resetCount += 1
    }
}

/// A blend of the end of `from` with the start of `to`, which follows it in the buffer (`AudioCrossfade`).
/// Without `to`, `from` fades out alone over its last frames: it was cut for a crossfade that was taken back.
final class PendingBlend {
    let from: AudioEntry
    let to: AudioEntry?
    /// The frames the two overlap: `from`'s last ones and `to`'s first ones
    let frames: Int
    /// The frames `to` takes to reach its full level, 1…`frames`
    let fadeInFrames: Int
    /// Renderer output: `from`'s frames of the blend, unmixed and before its gain, kept when the
    /// blend starts, so it can be rendered again after a queue change
    let tail: BlendTail?
    /// `from`'s frames come from `tail`, not from the buffer (rendering the blend again)
    let replaysTail: Bool
    /// Replaying without `to`: whether the render may wait for a next entry, or fades out at once
    let waitsForNext: Bool

    init(from: AudioEntry, to: AudioEntry?, frames: Int, fadeInFrames: Int, tailChannels: Int? = nil) {
        self.from = from
        self.to = to
        self.frames = frames
        self.fadeInFrames = min(max(1, fadeInFrames), frames)
        tail = tailChannels.map { BlendTail(frames: frames, channels: $0) }
        replaysTail = false
        waitsForNext = false
    }

    /// The blend of `blend.from`'s kept tail into `to` (`nil`: it fades out alone)
    init(replaying blend: PendingBlend, tail: BlendTail, to: AudioEntry?, fadeInFrames: Int, waitsForNext: Bool = true) {
        from = blend.from
        self.to = to
        frames = blend.frames
        self.fadeInFrames = min(max(1, fadeInFrames), blend.frames)
        self.tail = tail
        replaysTail = true
        self.waitsForNext = to == nil && waitsForNext
    }
}

/// The frames of an entry's end, kept while it blends into the next one
final class BlendTail {
    let samples: UnsafeMutablePointer<Float>
    let frames: Int
    let channels: Int
    /// Whether all of `frames` were kept (under the renderer context's `lock`)
    var isFilled = false

    init(frames: Int, channels: Int) {
        self.frames = frames
        self.channels = channels
        samples = .allocate(capacity: frames * channels)
    }

    deinit {
        samples.deallocate()
    }
}

/// Allocates a buffer list
///
/// - parameter dataByteSize: An `Int` value indicating the size that the buffer will hold
/// - Returns: An `UnsafeMutablePointer<AudioBufferList>` object
private func allocateBufferList(dataByteSize: Int) -> UnsafeMutablePointer<AudioBufferList> {
    let _bufferList = AudioBufferList.allocate(maximumBuffers: 1)

    _bufferList[0].mDataByteSize = UInt32(dataByteSize)
    let alignment = MemoryLayout<UInt8>.alignment
    let mData = UnsafeMutableRawPointer.allocate(byteCount: dataByteSize, alignment: alignment)
    _bufferList[0].mData = mData
    _bufferList[0].mNumberChannels = 2

    return _bufferList.unsafeMutablePointer
}
