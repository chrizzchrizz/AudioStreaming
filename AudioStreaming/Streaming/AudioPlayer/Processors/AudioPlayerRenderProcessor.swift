//
//  Created by Dimitrios Chatzieleftheriou on 18/06/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//
//  Inspired by Thong Nguyen's StreamingKit. All rights reserved.
//

import AVFoundation
import OSLog

final class AudioPlayerRenderProcessor: NSObject {
    /// The AVAudioEngine's `AVAudioEngineManualRenderingBlock` render block from manual rendering
    var renderBlock: AVAudioEngineManualRenderingBlock?

    /// A block that notifies if the audio entry has finished playing
    var audioFinishedPlaying: ((_ entry: AudioEntry?) -> Void)?

    /// Whether running out of audio while rendering sets `.rebuffering`, and waits to refill after it.
    /// The renderer output handles underruns itself, when they're heard.
    var reportsUnderruns = true

    private let playerContext: AudioPlayerContext
    private let rendererContext: AudioRendererContext
    private let outputAudioFormat: AudioStreamBasicDescription

    // Render thread only. Used by the renderer output to place events on its timeline.
    /// Frames of real audio copied (not silence)
    private var copiedFramesCount: Int64 = 0
    /// Input frames provided so far in the current `render` call
    private var inputFramesInCurrentRender: Int64 = 0
    /// Where, in the current render, the entry reported by `audioFinishedPlaying` ends
    private(set) var finishedEntryFrameOffset: Int64 = 0
    /// Whether the render may stop at a blend's start until the next entry has decoded the whole
    /// blend, instead of the entry before fading out alone. Called where the render runs; `nil`
    /// never waits (RemoteIO renders what is heard at once).
    var canWaitForBlend: (() -> Bool)?

    /// The blend the render is in (render thread)
    private var blendPhase = BlendPhase.none

    private enum BlendPhase {
        case none
        /// Mixing `blend.from`'s last frames with `blend.to`'s first; `to` is the playing entry
        case blending(PendingBlend, done: Int, resetCount: Int)
        /// `blend.to` was not ready: `from` fades out alone, `to` follows gapless
        case fadingAlone(PendingBlend, done: Int, resetCount: Int)
    }

    /// The entry and gain applied last, so a gain change of the same entry ramps instead of jumping
    /// (the entry's serial, not a weak reference: no side table is made on the render thread)
    private var gainEntry: UInt64?
    private var appliedGain: Float = 1

    init(playerContext: AudioPlayerContext,
         rendererContext: AudioRendererContext,
         outputAudioFormat: AudioStreamBasicDescription)
    {
        self.playerContext = playerContext
        self.rendererContext = rendererContext
        self.outputAudioFormat = outputAudioFormat
    }

    /// Provides data to the audio engine
    ///
    /// - parameter inNumberFrames: An `AVAudioFrameCount` provided by the `AudioEngine` instance
    /// - returns An optional `UnsafePointer` of `AudioBufferList`
    func inRender(inNumberFrames: AVAudioFrameCount) -> UnsafePointer<AudioBufferList>? {
        if rendererContext.rerendering.value {
            // the player sets up rendering a blend again: nothing yet
            rendererContext.inOutAudioBufferList[0].mBuffers.mDataByteSize = 0
            inputFramesInCurrentRender += Int64(inNumberFrames)
            return UnsafePointer(rendererContext.inOutAudioBufferList)
        }
        if let rendered = renderAroundBlend(inNumberFrames: inNumberFrames) {
            return rendered
        }
        return renderEntries(inNumberFrames: inNumberFrames)
    }

    /// Renders the entries' frames one after the other (gapless), from the start of the output buffer.
    private func renderEntries(inNumberFrames: AVAudioFrameCount) -> UnsafePointer<AudioBufferList>? {
        let renderFrameBase = inputFramesInCurrentRender
        defer { inputFramesInCurrentRender += Int64(inNumberFrames) }
        playerContext.entriesLock.lock()
        let playingEntry = playerContext.audioPlayingEntry
        let readingEntry = playerContext.audioReadingEntry
        playerContext.entriesLock.unlock()
        let isMuted = playerContext.muted.value
        let state = playerContext.internalState

        rendererContext.lock.lock()
        var waitForBuffer = false
        let audioBuffer = rendererContext.audioBuffer
        var bufferList = rendererContext.inOutAudioBufferList[0]
        let bufferContext = rendererContext.bufferContext
        let frameSizeInBytes = bufferContext.sizeInBytes
        let used = bufferContext.frameUsedCount
        let start = bufferContext.frameStartIndex
        #if DEBUG
        assert(start < bufferContext.totalFrameCount,
               "frameStartIndex (\(start)) >= totalFrameCount (\(bufferContext.totalFrameCount)) - logic error!")
        assert(used <= bufferContext.totalFrameCount,
               "frameUsedCount (\(used)) > totalFrameCount (\(bufferContext.totalFrameCount)) - logic error!")
        #endif
        let end = (bufferContext.frameStartIndex + bufferContext.frameUsedCount) % bufferContext.totalFrameCount
        let signal = rendererContext.waiting.value && used < bufferContext.totalFrameCount / 2

        if let playingEntry = playingEntry {
            playingEntry.lock.lock()
            let framesState = playingEntry.framesState
            playingEntry.lock.unlock()

            if state == .waitingForData {
                var requiredFramesToStart = rendererContext.framesRequiredToStartPlaying
                if framesState.lastFrameQueued >= 0 {
                    requiredFramesToStart = min(requiredFramesToStart, Double(playingEntry.framesState.lastFrameQueued))
                }

                if readingEntry === playingEntry, framesState.queued < Int(requiredFramesToStart)
                {
                    waitForBuffer = true
                }
            } else if state == .rebuffering, reportsUnderruns {
                // (the renderer output decides itself when to resume after a stall)
                var requiredFramesToStart = rendererContext.framesRequiredAfterRebuffering
                if framesState.lastFrameQueued >= 0 {
                    requiredFramesToStart = min(requiredFramesToStart, Double(framesState.lastFrameQueued - framesState.queued))
                }
                if used < Int(requiredFramesToStart) {
                    waitForBuffer = true
                }
            } else if state == .waitingForDataAfterSeek {
                var requiredFramesToStart = 1024
                if framesState.lastFrameQueued >= 0 {
                    requiredFramesToStart = min(requiredFramesToStart, framesState.lastFrameQueued - framesState.queued)
                }
                if used < requiredFramesToStart {
                    waitForBuffer = true
                }
            }
        }
        rendererContext.lock.unlock()

        var totalFramesCopied: UInt32 = 0
        if used > 0 && !waitForBuffer && playingEntry != nil && state.contains(.running) && state != .paused {
            if end > start {
                let framesToCopy = min(inNumberFrames, used)
                bufferList.mBuffers.mNumberChannels = 2
                bufferList.mBuffers.mDataByteSize = frameSizeInBytes * framesToCopy

                if isMuted {
                    if let mData = bufferList.mBuffers.mData {
                        memset(mData, 0, Int(bufferList.mBuffers.mDataByteSize))
                    }
                } else {
                    if let mDataBuffer = audioBuffer.mData {
                        memcpy(bufferList.mBuffers.mData, mDataBuffer + Int(start * frameSizeInBytes), Int(bufferList.mBuffers.mDataByteSize))
                    }
                }
                totalFramesCopied = framesToCopy

                rendererContext.lock.lock()
                #if DEBUG
                if totalFramesCopied > bufferContext.frameUsedCount {
                    Logger.debug("Buffer race: tried to consume %d frames but only %d available (reset likely occurred)",
                                 category: .audioRendering,
                                 args: totalFramesCopied, bufferContext.frameUsedCount)
                }
                #endif
                bufferContext.frameStartIndex = (bufferContext.frameStartIndex + totalFramesCopied) % bufferContext.totalFrameCount
                if totalFramesCopied <= bufferContext.frameUsedCount {
                    bufferContext.frameUsedCount -= totalFramesCopied
                } else {
                    bufferContext.frameUsedCount = 0
                }
                rendererContext.lock.unlock()

            } else {
                let frameToCopy: UInt32
                if start < bufferContext.totalFrameCount {
                    frameToCopy = min(inNumberFrames, bufferContext.totalFrameCount - start)
                } else {
                    #if DEBUG
                    Logger.debug("Buffer race: start index %d >= totalFrameCount %d (reset likely occurred)",
                                 category: .audioRendering,
                                 args: start, bufferContext.totalFrameCount)
                    #endif
                    frameToCopy = 0
                }
                bufferList.mBuffers.mNumberChannels = 2
                bufferList.mBuffers.mDataByteSize = frameSizeInBytes * frameToCopy

                if isMuted {
                    if let mData = bufferList.mBuffers.mData {
                        memset(mData, 0, Int(bufferList.mBuffers.mDataByteSize))
                    }
                } else {
                    if let mDataBuffer = audioBuffer.mData {
                        memcpy(bufferList.mBuffers.mData, mDataBuffer + Int(start * frameSizeInBytes), Int(bufferList.mBuffers.mDataByteSize))
                    }
                }

                var moreFramesToCopy: UInt32 = 0
                let delta = inNumberFrames - frameToCopy
                if delta > 0 {
                    moreFramesToCopy = min(delta, end)
                    bufferList.mBuffers.mNumberChannels = 2
                    bufferList.mBuffers.mDataByteSize += frameSizeInBytes * moreFramesToCopy
                    if let ioBufferData = bufferList.mBuffers.mData {
                        if isMuted {
                            memset(ioBufferData + Int(frameToCopy * frameSizeInBytes), 0, Int(frameSizeInBytes * moreFramesToCopy))
                        } else {
                            if let mDataBuffer = audioBuffer.mData {
                                memcpy(ioBufferData + Int(frameToCopy * frameSizeInBytes), mDataBuffer, Int(frameSizeInBytes * moreFramesToCopy))
                            }
                        }
                    }
                }
                totalFramesCopied = frameToCopy + moreFramesToCopy

                rendererContext.lock.lock()
                #if DEBUG
                if totalFramesCopied > bufferContext.frameUsedCount {
                    Logger.debug("Buffer race: tried to consume %d frames but only %d available (reset likely occurred)",
                                 category: .audioRendering,
                                 args: totalFramesCopied, bufferContext.frameUsedCount)
                }
                #endif
                bufferContext.frameStartIndex = (bufferContext.frameStartIndex + totalFramesCopied) % bufferContext.totalFrameCount
                if totalFramesCopied <= bufferContext.frameUsedCount {
                    bufferContext.frameUsedCount -= totalFramesCopied
                } else {
                    bufferContext.frameUsedCount = 0
                }
                rendererContext.lock.unlock()
            }

            if playerContext.internalState != .playing {
                playerContext.setInternalState(to: .playing, when: { state -> Bool in
                    state.contains(.running) && state != .paused
                })
            }
        }

        copiedFramesCount += Int64(totalFramesCopied)

        if totalFramesCopied < inNumberFrames {
            let delta = inNumberFrames - totalFramesCopied
            if let mData = bufferList.mBuffers.mData {
                memset(mData + Int(totalFramesCopied * frameSizeInBytes), 0, Int(delta * frameSizeInBytes))
            }

            if reportsUnderruns,
               !(playingEntry == nil || state == .waitingForDataAfterSeek || state == .waitingForData || state == .rebuffering)
            {
                if playerContext.internalState != .rebuffering {
                    playerContext.setInternalState(to: .rebuffering, when: { state -> Bool in
                        state.contains(.running) && state != .paused
                    })
                }
            } else if state == .waitingForDataAfterSeek {
                if totalFramesCopied == 0 {
                    rendererContext.waitingForDataAfterSeekFrameCount.write { $0 += Int32(inNumberFrames - totalFramesCopied) }
                    if rendererContext.waitingForDataAfterSeekFrameCount.value > Int(rendererContext.framesRequiredForDataAfterSeekPlaying) {
                        if playerContext.internalState != .playing {
                            playerContext.setInternalState(to: .playing) { state -> Bool in
                                state.contains(.running) && state != .playing
                            }
                        }
                    }
                } else {
                    rendererContext.waitingForDataAfterSeekFrameCount.write { $0 = 0 }
                }
            }
        }

        guard let currentPlayingEntry = playingEntry else {
            return nil
        }
        currentPlayingEntry.lock.lock()

        var extraFramesPlayedNotAssigned = 0
        var framesPlayedForCurrent = Int(totalFramesCopied)

        if currentPlayingEntry.framesState.lastFrameQueued >= 0 {
            let playedFrames = currentPlayingEntry.framesState.lastFrameQueued - currentPlayingEntry.framesState.played
            framesPlayedForCurrent = min(playedFrames, framesPlayedForCurrent)
        }

        currentPlayingEntry.framesState.played += Int(framesPlayedForCurrent)
        extraFramesPlayedNotAssigned = Int(totalFramesCopied) - framesPlayedForCurrent
        let currentGain = currentPlayingEntry.gainLocked

        let lastFramePlayed = currentPlayingEntry.framesState.played == currentPlayingEntry.framesState.lastFrameQueued

        currentPlayingEntry.lock.unlock()
        let gainSamples = isMuted ? nil : bufferList.mBuffers.mData?.assumingMemoryBound(to: Float.self)
        applyGain(currentGain, of: currentPlayingEntry, to: gainSamples, at: 0, frames: framesPlayedForCurrent)
        var lastGain = currentGain
        var lastGainEntry = currentPlayingEntry
        if signal || lastFramePlayed {
            playerContext.entriesLock.lock()
            let entry = playerContext.audioPlayingEntry
            playerContext.entriesLock.unlock()
            if lastFramePlayed, playingEntry === entry {
                var assignedFrames = Int64(framesPlayedForCurrent)
                finishedEntryFrameOffset = renderFrameBase + assignedFrames
                audioFinishedPlaying?(playingEntry)

                while extraFramesPlayedNotAssigned > 0 {
                    playerContext.entriesLock.lock()
                    let newEntry = playerContext.audioPlayingEntry
                    playerContext.entriesLock.unlock()
                    if let newEntry = newEntry {
                        var framesPlayedForCurrent = extraFramesPlayedNotAssigned

                        newEntry.lock.lock()
                        let framesState = newEntry.framesState
                        if newEntry.framesState.lastFrameQueued > 0 {
                            framesPlayedForCurrent = min(framesState.lastFrameQueued - framesState.played, framesPlayedForCurrent)
                        }

                        newEntry.framesState.played += framesPlayedForCurrent
                        assignedFrames += Int64(framesPlayedForCurrent)
                        let newGain = newEntry.gainLocked
                        applyGain(newGain, of: newEntry, to: gainSamples,
                                  at: Int(assignedFrames) - framesPlayedForCurrent, frames: framesPlayedForCurrent)
                        lastGain = newGain
                        lastGainEntry = newEntry

                        if framesState.played == framesState.lastFrameQueued {
                            newEntry.lock.unlock()
                            finishedEntryFrameOffset = renderFrameBase + assignedFrames
                            audioFinishedPlaying?(newEntry)
                        } else {
                            newEntry.lock.unlock()
                        }

                        extraFramesPlayedNotAssigned -= framesPlayedForCurrent

                    } else {
                        break
                    }
                }
            }
            if rendererContext.waiting.value {
                rendererContext.packetsSemaphore.signal()
            }
        }

        // frames not assigned to an entry yet take the last one's gain
        if extraFramesPlayedNotAssigned > 0 {
            applyGain(lastGain, of: lastGainEntry, to: gainSamples,
                      at: Int(totalFramesCopied) - extraFramesPlayedNotAssigned, frames: extraFramesPlayedNotAssigned)
        }

        rendererContext.inOutAudioBufferList[0].mBuffers.mData = bufferList.mBuffers.mData
        rendererContext.inOutAudioBufferList[0].mBuffers.mDataByteSize = bufferList.mBuffers.mDataByteSize
        rendererContext.inOutAudioBufferList[0].mBuffers.mNumberChannels = outputAudioFormat.mChannelsPerFrame

        return UnsafePointer(rendererContext.inOutAudioBufferList)
    }

    // MARK: Blends

    /// The frames of `entry` not rendered yet; `nil` while it is still read.
    private func framesLeft(of entry: AudioEntry) -> Int? {
        entry.lock.withLock {
            let state = entry.framesState
            return state.lastFrameQueued >= 0 ? state.lastFrameQueued - state.played : nil
        }
    }

    /// The blend waiting for the playing entry's end. Drops a phase whose entries no longer play or
    /// whose audio was reset, and blends that can no longer start.
    private func currentBlend(playing: AudioEntry?) -> PendingBlend? {
        let (pending, resetCount) = rendererContext.lock.withLock { (rendererContext.pendingBlends, rendererContext.resetCount) }
        switch blendPhase {
        case let .blending(blend, _, reset):
            if reset != resetCount || playing !== blend.to { blendPhase = .none }
        case let .fadingAlone(blend, _, reset):
            if reset != resetCount || playing !== blend.from { blendPhase = .none }
        case .none:
            break
        }
        guard !pending.isEmpty else { return nil }
        // a blend whose `to` plays (the change came without it), or whose `from` played to its end
        func isStale(_ blend: PendingBlend) -> Bool {
            if let to = blend.to, to === playing { return true }
            guard blend.from !== playing else { return false }
            return blend.from.lock.withLock {
                let state = blend.from.framesState
                return state.lastFrameQueued >= 0 && state.played >= state.lastFrameQueued
            }
        }
        var current: PendingBlend?
        var hasStale = false
        for blend in pending {
            if isStale(blend) {
                hasStale = true
            } else if current == nil, blend.from === playing {
                current = blend
            }
        }
        if hasStale {
            // (rare: allocating here is fine)
            rendererContext.lock.withLock { rendererContext.pendingBlends.removeAll(where: isStale) }
        }
        return current
    }

    private func clearPendingBlend(_ blend: PendingBlend) {
        rendererContext.lock.withLock {
            rendererContext.pendingBlends.removeAll { $0 === blend }
        }
    }

    /// Renders around a blend: the frames before its start, the mix of both entries, the entry before
    /// fading out alone, and after it the frames of the entries as usual.
    ///
    /// - Returns: `nil` when no blend is near: the entries render as usual.
    private func renderAroundBlend(inNumberFrames: AVAudioFrameCount) -> UnsafePointer<AudioBufferList>? {
        // (`.waitingForData` also while the next entry starts reading: the blend goes on then)
        let state = playerContext.internalState
        guard state.contains(.running), state != .paused else { return nil }
        let playing = playerContext.entriesLock.withLock { playerContext.audioPlayingEntry }
        let pending = currentBlend(playing: playing)
        if case .none = blendPhase {
            guard let pending, let left = framesLeft(of: pending.from), left > 0,
                  left <= pending.frames + Int(inNumberFrames)
            else { return nil }
        }

        let bufferContext = rendererContext.bufferContext
        let frameSize = Int(bufferContext.sizeInBytes)
        let channels = Int(outputAudioFormat.mChannelsPerFrame)
        let total = Int(bufferContext.totalFrameCount)
        guard let outRaw = rendererContext.inOutAudioBufferList[0].mBuffers.mData,
              let ring = rendererContext.audioBuffer.mData?.assumingMemoryBound(to: Float.self)
        else { return nil }
        let out = outRaw.assumingMemoryBound(to: Float.self)
        let isMuted = playerContext.muted.value
        let frameCount = Int(inNumberFrames)
        let renderFrameBase = inputFramesInCurrentRender
        var written = 0
        /// Whether the rest is rendered as usual (no blend left), not left silent (waiting)
        var continuesAsUsual = true

        // the frames at the start of the buffer, and how many there are
        func ringState() -> (start: Int, used: Int) {
            rendererContext.lock.withLock { (Int(bufferContext.frameStartIndex), Int(bufferContext.frameUsedCount)) }
        }
        func consume(_ frames: Int) {
            rendererContext.lock.withLock {
                bufferContext.frameStartIndex = UInt32((Int(bufferContext.frameStartIndex) + frames) % total)
                bufferContext.frameUsedCount -= UInt32(min(frames, Int(bufferContext.frameUsedCount)))
            }
        }
        func play(_ frames: Int, of entry: AudioEntry) {
            entry.lock.withLock { entry.framesState.played += frames }
        }
        /// Copies `frames` from the start of the buffer to the output at `offset`, times `level(frame)` and the gain
        func copy(_ frames: Int, to offset: Int, gain: Float, level: (Int) -> Float) {
            let start = ringState().start
            for frame in 0 ..< frames {
                let source = ((start + frame) % total) * channels
                let target = (offset + frame) * channels
                let factor = gain * level(frame)
                for channel in 0 ..< channels {
                    out[target + channel] = ring[source + channel] * factor
                }
            }
        }

        /// Keeps the `frames` at the start of the buffer in `tail`
        func keep(_ frames: Int, in tail: BlendTail) {
            let start = ringState().start
            let count = min(frames, tail.frames) * channels
            let first = min(count, (total - start) * channels)
            tail.samples.update(from: ring + start * channels, count: first)
            if first < count {
                (tail.samples + first).update(from: ring, count: count - first)
            }
        }

        renderLoop: while written < frameCount {
            switch blendPhase {
            case .none:
                guard let blend = pending, playing === blend.from, let left = framesLeft(of: blend.from) else {
                    break renderLoop
                }
                if left > blend.frames {
                    // before the blend's start
                    let frames = min(frameCount - written, left - blend.frames)
                    copy(frames, to: written, gain: 1) { _ in 1 }
                    applyGain(blend.from.gain, of: blend.from, to: isMuted ? nil : out, at: written, frames: frames)
                    consume(frames)
                    play(frames, of: blend.from)
                    written += frames
                    continue renderLoop
                }
                let reset = rendererContext.lock.withLock { rendererContext.resetCount }
                if blend.replaysTail, blend.waitsForNext, canWaitForBlend?() == true {
                    // rendering a blend again: the next entry may still come
                    continuesAsUsual = false
                    break renderLoop
                }
                guard left == blend.frames, let to = blend.to else {
                    // no entry to blend into, or rendered past the blend's start (it was planned late):
                    // the rest fades out alone
                    clearPendingBlend(blend)
                    blendPhase = .fadingAlone(blend, done: blend.frames - min(left, blend.frames), resetCount: reset)
                    continue renderLoop
                }
                let (_, used) = ringState()
                // the next entry's own frames, not those of one after it (in the buffer after the
                // entry before, or, replaying its tail, at the start)
                let toFramesInBuffer = blend.replaysTail ? used : used - left
                let toIsReady = toFramesInBuffer >= blend.frames && to.lock.withLock { to.framesState.queued >= blend.frames }
                if toIsReady {
                    if !blend.replaysTail, let tail = blend.tail {
                        keep(blend.frames, in: tail)
                        rendererContext.lock.withLock { tail.isFilled = true }
                    }
                    clearPendingBlend(blend)
                    blendPhase = .blending(blend, done: 0, resetCount: reset)
                    // the change is heard at the blend's start
                    finishedEntryFrameOffset = renderFrameBase + Int64(written)
                    audioFinishedPlaying?(blend.from)
                } else if canWaitForBlend?() == true {
                    // the renderer output waits for the next entry; nothing is rendered past here
                    continuesAsUsual = false
                    break renderLoop
                } else {
                    Logger.debug("the next entry is not ready for the blend: fading out alone", category: .audioRendering)
                    clearPendingBlend(blend)
                    blendPhase = .fadingAlone(blend, done: 0, resetCount: reset)
                }

            case let .blending(blend, done, reset):
                guard let to = blend.to else {
                    blendPhase = .none
                    break renderLoop
                }
                let frames = min(frameCount - written, blend.frames - done)
                let (start, _) = ringState()
                let fromGain = blend.from.gain
                let toGain = to.gain
                // the entry before from the buffer, or from its kept tail (then `to` is at the start)
                let tail = blend.replaysTail ? blend.tail?.samples : nil
                let fadingSource = tail ?? ring
                for frame in 0 ..< frames {
                    let levels = Self.blendLevels(at: done + frame, frames: blend.frames, fadeInFrames: blend.fadeInFrames)
                    let fading = tail != nil ? (done + frame) * channels : ((start + frame) % total) * channels
                    let coming = ((start + (tail != nil ? 0 : blend.frames) + frame) % total) * channels
                    let target = (written + frame) * channels
                    for channel in 0 ..< channels {
                        out[target + channel] = fadingSource[fading + channel] * fromGain * levels.fadingOut
                            + ring[coming + channel] * toGain * levels.fadingIn
                    }
                }
                // the frames at the start are used (the entry before's, or `to`'s replaying a tail);
                // `to`'s mixed frames after the entry before's are skipped at the end
                consume(frames)
                play(frames, of: to)
                written += frames
                if done + frames == blend.frames {
                    if tail == nil { consume(blend.frames) }
                    blendPhase = .none
                    // `to` goes on at its gain
                    applyGain(toGain, of: to, to: nil, at: 0, frames: 1)
                    break renderLoop
                } else {
                    blendPhase = .blending(blend, done: done + frames, resetCount: reset)
                }

            case let .fadingAlone(blend, done, reset):
                let frames = min(frameCount - written, blend.frames - done)
                let level = { (frame: Int) in
                    Self.blendLevels(at: done + frame, frames: blend.frames, fadeInFrames: blend.fadeInFrames).fadingOut
                }
                if blend.replaysTail, let tail = blend.tail {
                    let gain = blend.from.gain
                    for frame in 0 ..< frames {
                        let factor = gain * level(frame)
                        for channel in 0 ..< channels {
                            out[(written + frame) * channels + channel] = tail.samples[(done + frame) * channels + channel] * factor
                        }
                    }
                } else {
                    copy(frames, to: written, gain: blend.from.gain, level: level)
                    consume(frames)
                }
                play(frames, of: blend.from)
                written += frames
                if done + frames == blend.frames {
                    blendPhase = .none
                    finishedEntryFrameOffset = renderFrameBase + Int64(written)
                    audioFinishedPlaying?(blend.from)
                    break renderLoop
                } else {
                    blendPhase = .fadingAlone(blend, done: done + frames, resetCount: reset)
                }
            }
        }

        if isMuted, written > 0 {
            memset(outRaw, 0, written * frameSize)
        }
        if written > 0 {
            copiedFramesCount += Int64(written)
            if playerContext.internalState != .playing {
                playerContext.setInternalState(to: .playing) { state in
                    state.contains(.running) && state != .paused
                }
            }
            if rendererContext.waiting.value {
                rendererContext.packetsSemaphore.signal()
            }
        }

        if written < frameCount, continuesAsUsual {
            // the rest as usual, after what was written
            inputFramesInCurrentRender = renderFrameBase + Int64(written)
            rendererContext.inOutAudioBufferList[0].mBuffers.mData = outRaw + written * frameSize
            let copiedBefore = copiedFramesCount
            _ = renderEntries(inNumberFrames: AVAudioFrameCount(frameCount - written))
            // (the frames it copied: its byte size stays as it was when it copies none)
            let rest = Int(min(Int64(frameCount - written), copiedFramesCount - copiedBefore))
            rendererContext.inOutAudioBufferList[0].mBuffers.mData = outRaw
            rendererContext.inOutAudioBufferList[0].mBuffers.mDataByteSize = UInt32((written + rest) * frameSize)
        } else {
            if written < frameCount {
                memset(outRaw + written * frameSize, 0, (frameCount - written) * frameSize)
            }
            rendererContext.inOutAudioBufferList[0].mBuffers.mDataByteSize = UInt32(written * frameSize)
        }
        rendererContext.inOutAudioBufferList[0].mBuffers.mNumberChannels = outputAudioFormat.mChannelsPerFrame
        inputFramesInCurrentRender = renderFrameBase + Int64(frameCount)
        return UnsafePointer(rendererContext.inOutAudioBufferList)
    }

    /// The levels at `frame` of a blend: the entry before goes out on a cosine over the whole blend,
    /// the next one comes in on a sine over its fade-in (equal power when both are as long).
    static func blendLevels(at frame: Int, frames: Int, fadeInFrames: Int) -> (fadingIn: Float, fadingOut: Float) {
        let fraction = min(max(Double(frame) / Double(max(frames, 1)), 0), 1)
        let fadeIn = min(Double(frame) / Double(max(fadeInFrames, 1)), 1)
        return (Float(sin(fadeIn * .pi / 2)), Float(cos(fraction * .pi / 2)))
    }

    /// Multiplies the copied frames of `entry` with its gain. A gain change of the entry it applied to
    /// last ramps over these frames, so it doesn't click; a new entry starts at its gain.
    private func applyGain(_ gain: Float, of entry: AudioEntry, to samples: UnsafeMutablePointer<Float>?,
                           at frame: Int, frames: Int)
    {
        guard frames > 0, frame >= 0 else { return }
        let from = entry.serial == gainEntry ? appliedGain : gain
        gainEntry = entry.serial
        appliedGain = gain
        guard let samples else { return }
        let channels = Int(outputAudioFormat.mChannelsPerFrame)
        Self.scale(samples + frame * channels, frames: frames, channels: channels, from: from, to: gain)
    }

    /// Scales interleaved frames by a gain going linearly from `from` to `to`.
    static func scale(_ samples: UnsafeMutablePointer<Float>, frames: Int, channels: Int, from: Float, to: Float) {
        guard from != 1 || to != 1 else { return }
        let step = (to - from) / Float(frames)
        for frame in 0 ..< frames {
            let gain = from + step * Float(frame + 1)
            let base = frame * channels
            for channel in 0 ..< channels {
                samples[base + channel] *= gain
            }
        }
    }

    func render(
        inNumberFrames: UInt32,
        ioData: UnsafeMutablePointer<AudioBufferList>,
        flags _: UnsafeMutablePointer<AudioUnitRenderActionFlags>
    ) -> OSStatus {
        var status = noErr
        inputFramesInCurrentRender = 0

        rendererContext.inOutAudioBufferList[0].mBuffers.mData = ioData.pointee.mBuffers.mData
        rendererContext.inOutAudioBufferList[0].mBuffers.mDataByteSize = ioData.pointee.mBuffers.mDataByteSize
        rendererContext.inOutAudioBufferList[0].mBuffers.mNumberChannels = outputAudioFormat.mChannelsPerFrame

        let renderStatus = renderBlock?(inNumberFrames, rendererContext.inOutAudioBufferList, &status)

        // Regardless of the returned status code, the output buffer's
        // `mDataByteSize` field will indicate the amount of PCM data bytes
        // rendered by the engine
        let bytesTotal = rendererContext.inOutAudioBufferList[0].mBuffers.mDataByteSize

        if bytesTotal == 0 {
            guard let renderStatus = renderStatus else { return noErr }
            switch renderStatus {
            case .success:
                return noErr
            case .insufficientDataFromInputNode:
                return noErr
            case .cannotDoInCurrentContext:
                Logger.error("cannotDoInCurrentContext", category: .audioRendering)
                return 0
            case .error:
                Logger.error("generic error", category: .audioRendering)
                return 0
            @unknown default:
                Logger.error("unknown error", category: .audioRendering)
                return 0
            }
        }
        return status
    }

    /// Renders the engine's output into `ioData`, for the renderer output.
    /// Returns the frames rendered and how many are real audio (not silence).
    func renderOutput(
        inNumberFrames: UInt32,
        ioData: UnsafeMutablePointer<AudioBufferList>
    ) -> (rendered: UInt32, content: UInt32) {
        let copiedBefore = copiedFramesCount
        var flags = AudioUnitRenderActionFlags()
        _ = render(inNumberFrames: inNumberFrames, ioData: ioData, flags: &flags)
        let content = UInt32(clamping: copiedFramesCount - copiedBefore)
        let bytesRendered = rendererContext.inOutAudioBufferList[0].mBuffers.mDataByteSize
        guard outputAudioFormat.mBytesPerFrame > 0 else { return (0, content) }
        return (min(inNumberFrames, bytesRendered / outputAudioFormat.mBytesPerFrame), content)
    }

    /// The decoded audio ready to render, so the renderer output renders only full buffers.
    /// `playingEntryFramesLeft` is `nil` until the playing entry is fully decoded.
    ///
    /// Around a blend: the frames of the next entry mixed into the end of the one before are not
    /// counted twice, the entry before ends at the blend's start, and while the next entry is not
    /// ready and the render may wait, nothing past the blend's start is renderable.
    func renderableAudio() -> (availableFrames: UInt32, hasPlayingEntry: Bool, playingEntryFramesLeft: Int?) {
        // a decoder waiting at a hold checks again whether it may still wait (the output asks here
        // also while it renders nothing)
        if rendererContext.decoderHolds.value, rendererContext.waiting.value {
            rendererContext.decoderHolds.write { $0 = false }
            rendererContext.packetsSemaphore.signal()
        }
        let playingEntry = playerContext.entriesLock.withLock { playerContext.audioPlayingEntry }
        let available = Int(rendererContext.lock.withLock { rendererContext.bufferContext.frameUsedCount })
        guard let playingEntry else { return (UInt32(available), false, nil) }
        // setting up rendering a blend again: nothing to render yet
        guard !rendererContext.rerendering.value else { return (0, true, nil) }
        let framesLeft = framesLeft(of: playingEntry)
        let blend = currentBlend(playing: playingEntry)
        switch blendPhase {
        case let .blending(running, _, _):
            // (replaying a tail, `to`'s frames are only at the start of the buffer)
            return (UInt32(max(0, available - (running.replaysTail ? 0 : running.frames))), true, framesLeft)
        case let .fadingAlone(running, done, _):
            return (UInt32(running.replaysTail ? running.frames - done : available), true, framesLeft)
        case .none:
            if let blend, blend.replaysTail {
                // the entry before is all in the tail: blend at once, wait for `to`, or fade out alone
                let left = framesLeft ?? 0
                if let to = blend.to, available >= blend.frames, to.lock.withLock(body: { to.framesState.queued >= blend.frames }) {
                    return (UInt32(available), true, 0)
                }
                if blend.to != nil || blend.waitsForNext, canWaitForBlend?() == true {
                    return (0, true, 0)
                }
                return (UInt32(left), true, left)
            }
            guard let blend, let to = blend.to, let left = framesLeft, left >= blend.frames else {
                return (UInt32(available), true, framesLeft)
            }
            let beforeStart = left - blend.frames
            if available - left >= blend.frames, to.lock.withLock(body: { to.framesState.queued >= blend.frames }) {
                return (UInt32(max(0, available - blend.frames)), true, beforeStart)
            }
            if canWaitForBlend?() == true {
                return (UInt32(min(available, beforeStart)), true, beforeStart)
            }
            return (UInt32(available), true, framesLeft)
        }
    }
}
