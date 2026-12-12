import AVFoundation
import XCTest
@testable import AudioStreaming

/// The render step blends the end of one entry into the start of the next (`AudioCrossfade`), with a
/// buffer filled by the test: the entry before is all 1.0, the next one all 0.5.
final class BlendRenderTests: XCTestCase {
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 1000, channels: 2, interleaved: true)!
    private var playerContext: AudioPlayerContext!
    private var rendererContext: AudioRendererContext!
    private var processor: AudioPlayerRenderProcessor!
    private var from: AudioEntry!
    private var to: AudioEntry!
    /// The entries reported finished, with the offset in the renders so far
    private var finished: [(entry: AudioEntry, offset: Int64)] = []
    private var rendered = 0

    override func setUp() {
        super.setUp()
        playerContext = AudioPlayerContext()
        playerContext.setInternalState(to: .playing)
        // 10 000 frames
        rendererContext = AudioRendererContext(configuration: AudioPlayerConfiguration(bufferSizeInSeconds: 10).normalizeValues(),
                                               outputAudioFormat: format)
        processor = AudioPlayerRenderProcessor(playerContext: playerContext, rendererContext: rendererContext,
                                               outputAudioFormat: format.basicStreamDescription)
        from = makeEntry("from")
        to = makeEntry("to")
        finished = []
        rendered = 0
        processor.audioFinishedPlaying = { [unowned self] entry in
            guard let entry else { return }
            finished.append((entry, processor.finishedEntryFrameOffset))
            if entry === from {
                playerContext.entriesLock.withLock { playerContext.audioPlayingEntry = to }
            }
        }
        playerContext.entriesLock.withLock { playerContext.audioPlayingEntry = from }
    }

    override func tearDown() {
        rendererContext.clean()
        super.tearDown()
    }

    private func makeEntry(_ id: String) -> AudioEntry {
        AudioEntry(source: StubAudioSource(length: 0, audioFileHint: 0), entryId: AudioEntryId(id: id), outputAudioFormat: format)
    }

    /// Fills the buffer: `fromFrames` of 1.0 read to the end, then `toFrames` of 0.5 still being read
    private func fill(fromFrames: Int, toFrames: Int) {
        let samples = rendererContext.audioBuffer.mData!.assumingMemoryBound(to: Float.self)
        for frame in 0 ..< fromFrames + toFrames {
            let value: Float = frame < fromFrames ? 1 : 0.5
            samples[frame * 2] = value
            samples[frame * 2 + 1] = value
        }
        rendererContext.bufferContext.frameStartIndex = 0
        rendererContext.bufferContext.frameUsedCount = UInt32(fromFrames + toFrames)
        from.framesState.queued = fromFrames
        from.framesState.lastFrameQueued = fromFrames
        to.framesState.queued = toFrames
    }

    /// Adds `frames` of 0.5 for the next entry after the frames in the buffer
    private func addToFrames(_ frames: Int) {
        let context = rendererContext.bufferContext
        let samples = rendererContext.audioBuffer.mData!.assumingMemoryBound(to: Float.self)
        let end = Int((context.frameStartIndex + context.frameUsedCount) % context.totalFrameCount)
        for frame in 0 ..< frames {
            let index = (end + frame) % Int(context.totalFrameCount)
            samples[index * 2] = 0.5
            samples[index * 2 + 1] = 0.5
        }
        context.frameUsedCount += UInt32(frames)
        to.framesState.queued += frames
    }

    private func plan(frames: Int, fadeIn: Int? = nil) {
        rendererContext.pendingBlends = [PendingBlend(from: from, to: to, frames: frames, fadeInFrames: fadeIn ?? frames)]
    }

    /// Renders `frames` in renders of `slice` and returns the left channel, and the bytes reported
    private func render(_ frames: Int, slice: Int = 512) -> [Float] {
        var output: [Float] = []
        var left = frames
        while left > 0 {
            let count = min(slice, left)
            var buffer = [Float](repeating: -9, count: count * 2)
            buffer.withUnsafeMutableBytes { raw in
                rendererContext.inOutAudioBufferList[0].mBuffers.mData = raw.baseAddress
                _ = processor.inRender(inNumberFrames: AVAudioFrameCount(count))
            }
            let bytes = Int(rendererContext.inOutAudioBufferList[0].mBuffers.mDataByteSize)
            let valid = bytes / 8
            output += stride(from: 0, to: valid * 2, by: 2).map { buffer[$0] }
            rendered += count
            left -= count
            if valid < count { break }
        }
        return output
    }

    private func expectedBlend(at frame: Int, frames: Int, fadeIn: Int, fromGain: Float = 1, toGain: Float = 1) -> Float {
        let levels = AudioPlayerRenderProcessor.blendLevels(at: frame, frames: frames, fadeInFrames: fadeIn)
        return 1 * fromGain * levels.fadingOut + 0.5 * toGain * levels.fadingIn
    }

    // MARK: Levels

    func testLevelsKeepThePowerOverAWholeFadeIn() {
        for frame in stride(from: 0, through: 1000, by: 100) {
            let levels = AudioPlayerRenderProcessor.blendLevels(at: frame, frames: 1000, fadeInFrames: 1000)
            XCTAssertEqual(levels.fadingIn * levels.fadingIn + levels.fadingOut * levels.fadingOut, 1, accuracy: 0.0001)
        }
        let start = AudioPlayerRenderProcessor.blendLevels(at: 0, frames: 1000, fadeInFrames: 100)
        XCTAssertEqual(start.fadingIn, 0)
        XCTAssertEqual(start.fadingOut, 1)
        let afterFadeIn = AudioPlayerRenderProcessor.blendLevels(at: 100, frames: 1000, fadeInFrames: 100)
        XCTAssertEqual(afterFadeIn.fadingIn, 1)
    }

    // MARK: Blending

    func testBlendMixesBothEndsAndChangesEntryAtItsStart() {
        fill(fromFrames: 3000, toFrames: 4000)
        plan(frames: 1000)

        let output = render(6000)

        XCTAssertEqual(output.count, 6000)
        XCTAssertEqual(output[0], 1)
        XCTAssertEqual(output[1999], 1)
        for frame in stride(from: 0, to: 1000, by: 37) {
            XCTAssertEqual(output[2000 + frame], expectedBlend(at: frame, frames: 1000, fadeIn: 1000), accuracy: 0.0001, "frame \(frame)")
        }
        XCTAssertEqual(output[3000], 0.5)
        XCTAssertEqual(output[5999], 0.5)
        // the entry before finished at the blend's start
        XCTAssertEqual(finished.count, 1)
        XCTAssertTrue(finished.first?.entry === from)
        XCTAssertEqual(finished.first?.offset, 2000)
        // the next entry played all of its frames, the mixed ones included
        XCTAssertEqual(to.framesState.played, 4000)
        XCTAssertEqual(rendererContext.bufferContext.frameUsedCount, 0)
        XCTAssertTrue(rendererContext.pendingBlends.isEmpty)
    }

    func testBlendWithAShortFadeIn() {
        fill(fromFrames: 2000, toFrames: 2000)
        plan(frames: 1000, fadeIn: 100)

        let output = render(3000, slice: 300)

        XCTAssertEqual(output[1000 + 50], expectedBlend(at: 50, frames: 1000, fadeIn: 100), accuracy: 0.0001)
        XCTAssertEqual(output[1000 + 500], expectedBlend(at: 500, frames: 1000, fadeIn: 100), accuracy: 0.0001)
    }

    func testBlendAppliesBothGains() {
        fill(fromFrames: 2000, toFrames: 2000)
        from.gain = 0.5
        to.gain = 0.25
        plan(frames: 1000)

        let output = render(3000)

        XCTAssertEqual(output[500], 0.5, accuracy: 0.0001)
        XCTAssertEqual(output[1500], expectedBlend(at: 500, frames: 1000, fadeIn: 1000, fromGain: 0.5, toGain: 0.25), accuracy: 0.0001)
        XCTAssertEqual(output[2500], 0.125, accuracy: 0.0001)
    }

    func testRenderableAudioCountsTheMixedFramesOnce() {
        fill(fromFrames: 3000, toFrames: 4000)
        plan(frames: 1000)

        let before = processor.renderableAudio()
        XCTAssertEqual(before.availableFrames, 6000)
        // the entry before ends at the blend's start
        XCTAssertEqual(before.playingEntryFramesLeft, 2000)

        _ = render(2500)
        let during = processor.renderableAudio()
        XCTAssertEqual(during.availableFrames, 3500)
    }

    // MARK: Next entry not ready

    func testFadesOutAloneWhenTheNextEntryIsNotReady() {
        fill(fromFrames: 3000, toFrames: 300)
        plan(frames: 1000)

        let output = render(3300)

        XCTAssertEqual(output.count, 3300)
        XCTAssertEqual(output[1999], 1)
        for frame in stride(from: 0, to: 1000, by: 50) {
            let fadingOut = AudioPlayerRenderProcessor.blendLevels(at: frame, frames: 1000, fadeInFrames: 1000).fadingOut
            XCTAssertEqual(output[2000 + frame], fadingOut, accuracy: 0.0001, "frame \(frame)")
        }
        // then the next entry gapless
        XCTAssertEqual(output[3000], 0.5)
        XCTAssertEqual(output[3299], 0.5)
        XCTAssertEqual(finished.first?.offset, 3000)
    }

    func testWaitsForTheNextEntryWhenTheRenderMayWait() {
        fill(fromFrames: 3000, toFrames: 300)
        plan(frames: 1000)
        processor.canWaitForBlend = { true }

        let waiting = processor.renderableAudio()
        XCTAssertEqual(waiting.availableFrames, 2000)
        XCTAssertEqual(waiting.playingEntryFramesLeft, 2000)

        XCTAssertEqual(render(2000).count, 2000)
        // nothing past the blend's start
        XCTAssertEqual(render(512).count, 0)
        XCTAssertTrue(finished.isEmpty)

        addToFrames(2000)
        let output = render(1000)
        XCTAssertEqual(output.count, 1000)
        XCTAssertEqual(output[500], expectedBlend(at: 500, frames: 1000, fadeIn: 1000), accuracy: 0.0001)
        XCTAssertEqual(finished.first?.offset, Int64(2000 + 512))
    }

    // MARK: Interruptions

    func testResetDropsARunningBlend() {
        fill(fromFrames: 3000, toFrames: 4000)
        plan(frames: 1000)
        _ = render(2500)

        rendererContext.resetBuffers()
        // the next entry goes on alone from the new audio
        fill(fromFrames: 0, toFrames: 1000)
        playerContext.entriesLock.withLock { playerContext.audioPlayingEntry = to }
        let output = render(1000)
        XCTAssertEqual(output.first, 0.5)
        XCTAssertEqual(output.last, 0.5)
    }

    func testPausedRendersNothingAndTheBlendGoesOn() {
        fill(fromFrames: 3000, toFrames: 4000)
        plan(frames: 1000)
        _ = render(2500)

        playerContext.setInternalState(to: .paused)
        _ = render(512)
        playerContext.setInternalState(to: .playing)
        let output = render(100)
        XCTAssertEqual(output[0], expectedBlend(at: 500, frames: 1000, fadeIn: 1000), accuracy: 0.0001)
    }

    func testPlannedPastItsStartTheRestFadesOutAlone() {
        fill(fromFrames: 3000, toFrames: 1000)
        from.framesState.played = 2500
        rendererContext.bufferContext.frameStartIndex = 2500
        rendererContext.bufferContext.frameUsedCount = 1500
        plan(frames: 1000)

        let output = render(1500)
        let levels = { (frame: Int) in AudioPlayerRenderProcessor.blendLevels(at: frame, frames: 1000, fadeInFrames: 1000).fadingOut }
        XCTAssertEqual(output[0], levels(500), accuracy: 0.0001)
        XCTAssertEqual(output[499], levels(999), accuracy: 0.0001)
        XCTAssertEqual(output[500], 0.5)
        XCTAssertTrue(rendererContext.pendingBlends.isEmpty)
    }

    /// A blend taken back after the entry before was cut: it fades out alone at its end
    func testWithoutANextEntryFadesOutAlone() {
        fill(fromFrames: 2000, toFrames: 500)
        rendererContext.pendingBlends = [PendingBlend(from: from, to: nil, frames: 1000, fadeInFrames: 1000)]

        let output = render(2500)
        XCTAssertEqual(output[999], 1)
        XCTAssertEqual(output[1500], AudioPlayerRenderProcessor.blendLevels(at: 500, frames: 1000, fadeInFrames: 1000).fadingOut,
                       accuracy: 0.0001)
        XCTAssertEqual(output[2000], 0.5)
        XCTAssertEqual(finished.first?.offset, 2000)
    }

    /// A next entry shorter than the blend: the frames after it belong to another entry
    func testNextEntryShorterThanTheBlendIsNotBlended() {
        fill(fromFrames: 3000, toFrames: 1500)
        // only 600 of them are the next entry's
        to.framesState.queued = 600
        plan(frames: 1000)

        let output = render(3000)
        let fadingOut = AudioPlayerRenderProcessor.blendLevels(at: 500, frames: 1000, fadeInFrames: 1000).fadingOut
        XCTAssertEqual(output[2500], fadingOut, accuracy: 0.0001)
        XCTAssertEqual(finished.first?.offset, 3000)
    }

    /// RemoteIO sets `.waitingForData` while the next entry starts reading: the blend goes on
    func testBlendGoesOnWhileTheNextEntryStartsReading() {
        fill(fromFrames: 3000, toFrames: 4000)
        plan(frames: 1000)
        _ = render(1800)
        playerContext.setInternalState(to: .waitingForData)

        let output = render(700)
        XCTAssertEqual(output[199], 1)
        XCTAssertEqual(output[600], expectedBlend(at: 400, frames: 1000, fadeIn: 1000), accuracy: 0.0001)
    }

    /// When the rest of a render after a blend has no frames, the size counts only what was written
    func testByteSizeAfterABlendWithNothingAfterIt() {
        fill(fromFrames: 2000, toFrames: 1000)
        plan(frames: 1000)
        _ = render(1000)

        var buffer = [Float](repeating: 0, count: 1500 * 2)
        buffer.withUnsafeMutableBytes { raw in
            rendererContext.inOutAudioBufferList[0].mBuffers.mData = raw.baseAddress
            rendererContext.inOutAudioBufferList[0].mBuffers.mDataByteSize = UInt32(raw.count)
            _ = processor.inRender(inNumberFrames: 1500)
        }
        XCTAssertEqual(rendererContext.inOutAudioBufferList[0].mBuffers.mDataByteSize, UInt32(1000 * 8))
    }

    func testGainThatIsNotANumberCountsAsOne() {
        from.gain = .nan
        XCTAssertEqual(from.gain, 1)
    }

    // MARK: Rendering a blend again from its tail

    /// The blend keeps the entry before's frames, unmixed, when it starts
    func testBlendKeepsTheTailOfTheEntryBefore() throws {
        fill(fromFrames: 2000, toFrames: 1500)
        // a ramp, to see the order
        let samples = rendererContext.audioBuffer.mData!.assumingMemoryBound(to: Float.self)
        for frame in 1000 ..< 2000 {
            samples[frame * 2] = Float(frame)
            samples[frame * 2 + 1] = Float(frame)
        }
        let blend = PendingBlend(from: from, to: to, frames: 1000, fadeInFrames: 1000, tailChannels: 2)
        rendererContext.pendingBlends = [blend]
        _ = render(1500)

        let tail = try XCTUnwrap(blend.tail)
        XCTAssertTrue(tail.isFilled)
        XCTAssertEqual(tail.samples[0], 1000)
        XCTAssertEqual(tail.samples[999 * 2 + 1], 1999)
    }

    /// Played again: the tail blends into the next entry's frames at the start of the buffer
    func testReplayedTailBlendsIntoTheNextEntry() {
        let tail = BlendTail(frames: 1000, channels: 2)
        tail.samples.update(repeating: 1, count: 2000)
        tail.isFilled = true
        let kept = PendingBlend(from: from, to: nil, frames: 1000, fadeInFrames: 1000)
        // only the next entry's frames are in the buffer; the entry before has its tail left
        fill(fromFrames: 0, toFrames: 2000)
        from.framesState.lastFrameQueued = 5000
        from.framesState.played = 4000
        rendererContext.pendingBlends = [PendingBlend(replaying: kept, tail: tail, to: to, fadeInFrames: 1000)]

        let output = render(1500)
        XCTAssertEqual(output.count, 1500)
        XCTAssertEqual(output[0], expectedBlend(at: 0, frames: 1000, fadeIn: 1000), accuracy: 0.0001)
        XCTAssertEqual(output[500], expectedBlend(at: 500, frames: 1000, fadeIn: 1000), accuracy: 0.0001)
        XCTAssertEqual(output[1200], 0.5)
        XCTAssertEqual(finished.first?.offset, 0)
        XCTAssertEqual(to.framesState.played, 1500)
        // the next entry's frames were used once
        XCTAssertEqual(rendererContext.bufferContext.frameUsedCount, 500)
    }

    /// Played again without a next entry: the tail fades out alone, then the entry ends
    func testReplayedTailWithoutANextEntryFadesOutAlone() {
        let tail = BlendTail(frames: 1000, channels: 2)
        tail.samples.update(repeating: 1, count: 2000)
        tail.isFilled = true
        let kept = PendingBlend(from: from, to: nil, frames: 1000, fadeInFrames: 1000)
        fill(fromFrames: 0, toFrames: 0)
        from.framesState.lastFrameQueued = 5000
        from.framesState.played = 4000
        rendererContext.pendingBlends = [PendingBlend(replaying: kept, tail: tail, to: nil, fadeInFrames: 1000)]

        let output = render(1000)
        XCTAssertEqual(output.count, 1000)
        XCTAssertEqual(output[0], 1)
        XCTAssertEqual(output[600], AudioPlayerRenderProcessor.blendLevels(at: 600, frames: 1000, fadeInFrames: 1000).fadingOut,
                       accuracy: 0.0001)
        XCTAssertEqual(finished.first?.offset, 1000)
        XCTAssertEqual(from.framesState.played, 5000)
    }

    /// While the player sets up rendering a blend again, nothing is rendered
    func testNothingIsRenderedWhileRerendering() {
        fill(fromFrames: 2000, toFrames: 1000)
        rendererContext.rerendering.write { $0 = true }
        XCTAssertTrue(render(512).isEmpty)
        XCTAssertEqual(processor.renderableAudio().availableFrames, 0)
        XCTAssertEqual(rendererContext.bufferContext.frameUsedCount, 3000)
    }

    /// A replay the next entry can't blend into fades out at once, without waiting
    func testReplayThatWaitsForNoNextEntryFadesOutAtOnce() {
        processor.canWaitForBlend = { true }
        let tail = BlendTail(frames: 1000, channels: 2)
        tail.samples.update(repeating: 1, count: 2000)
        tail.isFilled = true
        let kept = PendingBlend(from: from, to: nil, frames: 1000, fadeInFrames: 1000)
        fill(fromFrames: 0, toFrames: 0)
        from.framesState.lastFrameQueued = 5000
        from.framesState.played = 4000
        rendererContext.pendingBlends = [PendingBlend(replaying: kept, tail: tail, to: nil, fadeInFrames: 1000)]
        // waits for a next entry
        XCTAssertTrue(render(512).isEmpty)

        rendererContext.pendingBlends = [PendingBlend(replaying: kept, tail: tail, to: nil, fadeInFrames: 1000, waitsForNext: false)]
        XCTAssertEqual(render(1000).count, 1000)
        XCTAssertEqual(from.framesState.played, 5000)
    }

    /// A reset drops the kept blends: an old tail is not rendered again
    func testResetDropsTheKeptBlends() {
        rendererContext.keptBlends = [PendingBlend(from: from, to: to, frames: 100, fadeInFrames: 100, tailChannels: 2)]
        rendererContext.resetBuffers()
        XCTAssertTrue(rendererContext.keptBlends.isEmpty)
    }
}
