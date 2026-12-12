//
//  OggVorbisStreamProcessor.swift
//  AudioStreaming
//
//  Created on 25/10/2025.
//

import Foundation
import AVFoundation
import CoreAudio
import OSLog

/// A processor for Ogg Vorbis audio streams using libvorbisfile
final class OggVorbisStreamProcessor {
    /// The callback to notify when processing is complete or an error occurs
    var processorCallback: ((FileStreamProcessorEffect) -> Void)?

    /// Keeps the reading entry's frames between the start and end its options ask for (the file stream processor's)
    let window: SharedEntryWindow
    /// Whether decoding waits at the reading entry's hold now
    private let waitsAtHold: () -> Bool
    
    // MARK: - Constants
    
    /// Correction factor for Ogg container overhead in bitrate-based duration calculation.
    /// Ogg containers add 3-4% overhead (page headers, packet headers, metadata).
    /// The nominal bitrate only accounts for audio data, not container overhead.
    /// By reducing the bitrate slightly, we increase the calculated duration to match reality.
    private let oggContainerOverheadFactor: Double = 0.96  // 4% overhead
    
    /// Fallback bitrate estimates when nominal bitrate is unavailable
    private let fallbackBitrateStereo: Double = 160_000  // 160 kbps for stereo
    private let fallbackBitrateMono: Double = 96_000     // 96 kbps for mono
    
    // MARK: - Properties
    
    private let playerContext: AudioPlayerContext
    private let rendererContext: AudioRendererContext
    private let outputAudioFormat: AudioStreamBasicDescription
    
    private let vfDecoder = VorbisFileDecoder()
    private var isInitialized = false
    
    // Audio converter for format conversion
    private var audioConverter: AVAudioConverter?
    
    // Buffer for PCM conversion
    private var pcmBuffer: AVAudioPCMBuffer?
    private let frameCount = 1024
    
    // Seeking state (currently unused - seeking not fully supported)
    // Future enhancement: implement proper seeking for local files
    
    // Debug logging
    private var totalFramesProcessed = 0
    private var dataChunkCount = 0
    
    // MARK: - Initialization
    
    /// Initialize the OggVorbisStreamProcessor
    /// - Parameters:
    ///   - playerContext: The audio player context
    ///   - rendererContext: The audio renderer context
    ///   - outputAudioFormat: The output audio format
    init(playerContext: AudioPlayerContext,
         rendererContext: AudioRendererContext,
         outputAudioFormat: AudioStreamBasicDescription,
         window: SharedEntryWindow = SharedEntryWindow(),
         waitsAtHold: @escaping () -> Bool = { false }) {
        self.playerContext = playerContext
        self.rendererContext = rendererContext
        self.outputAudioFormat = outputAudioFormat
        self.window = window
        self.waitsAtHold = waitsAtHold
    }
    
    deinit {
        cleanup()
    }
    
    /// Clean up all resources and reset state
    func cleanup() {
        cleanupBuffers()
        
        audioConverter = nil
        
        // Destroy and reset the decoder
        vfDecoder.destroy()
        isInitialized = false
        totalFramesProcessed = 0
    }
    
    // MARK: - Data Processing
    
    /// Parse Ogg Vorbis data
    /// - Parameter data: The Ogg Vorbis data to parse
    /// - Returns: An OSStatus indicating success or failure
    func parseOggVorbisData(data: Data) -> OSStatus {
        guard let entry = playerContext.audioReadingEntry else { return 0 }
        
        dataChunkCount += 1
        
        if !isInitialized {
            vfDecoder.create(capacityBytes: 2_097_152)
            isInitialized = true
            totalFramesProcessed = 0
        }
        
        vfDecoder.push(data)
        
        if !entry.audioStreamState.processedDataFormat {
            let availableBytes = vfDecoder.availableBytes()
            
            if availableBytes >= 16384 {
                do {
                    try vfDecoder.openIfNeeded()
                    
                    if vfDecoder.sampleRate > 0 && vfDecoder.channels > 0 {
                        setupAudioFormat()
                        
                        if pcmBuffer == nil, let processingFormat = vfDecoder.processingFormat {
                            pcmBuffer = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: UInt32(frameCount))
                        }
                    }
                } catch {
                    return noErr
                }
            } else {
                return noErr
            }
        }
        
        guard entry.audioStreamState.processedDataFormat else {
            return noErr
        }
        
        // Handle seek requests
        if let playingEntry = playerContext.audioPlayingEntry,
           playingEntry.seekRequest.requested, playingEntry.calculatedBitrate() > 0 {
            // This is the correct usage of .processSource - only for seek requests
            processorCallback?(.processSource)
            if rendererContext.waiting.value {
                rendererContext.packetsSemaphore.signal()
            }
            return noErr
        }
        
        // Decode frames continuously - matching AudioFileStreamProcessor behavior
        // Wait for renderer buffer space if needed, just like regular audio processing
        var consecutiveNoFrames = 0
        var totalDecoded = 0
        
        decodeLoop: while true {
            // Check player state
            if playerContext.internalState == .disposed
                || playerContext.internalState == .pendingNext
                || playerContext.internalState == .stopped {
                break
            }
            
            // Check if there's space in the buffer
            rendererContext.lock.lock()
            let totalFrames = rendererContext.bufferContext.totalFrameCount
            let usedFrames = rendererContext.bufferContext.frameUsedCount
            rendererContext.lock.unlock()
            
            guard usedFrames <= totalFrames else {
                break decodeLoop
            }
            
            var framesLeft = totalFrames - usedFrames
            
            if framesLeft == 0 {
                while true {
                    rendererContext.lock.lock()
                    let totalFrames = rendererContext.bufferContext.totalFrameCount
                    let usedFrames = rendererContext.bufferContext.frameUsedCount
                    rendererContext.lock.unlock()
                    
                    if usedFrames > totalFrames {
                        break decodeLoop
                    }
                    
                    framesLeft = totalFrames - usedFrames
                    
                    if framesLeft > 0 {
                        break
                    }
                    
                    if playerContext.internalState == .disposed
                        || playerContext.internalState == .pendingNext
                        || playerContext.internalState == .stopped {
                        break decodeLoop
                    }
                    
                    if let playingEntry = playerContext.audioPlayingEntry,
                       playingEntry.seekRequest.requested, playingEntry.calculatedBitrate() > 0 {
                        processorCallback?(.processSource)
                        if rendererContext.waiting.value {
                            rendererContext.packetsSemaphore.signal()
                        }
                        break decodeLoop
                    }
                    
                    rendererContext.waiting.write { $0 = true }
                    rendererContext.packetsSemaphore.wait()
                    rendererContext.waiting.write { $0 = false }
                }
            }
            
            let availableBytes = vfDecoder.availableBytes()
            if availableBytes < 4096 {
                consecutiveNoFrames += 1
                if consecutiveNoFrames >= 3 {
                    break decodeLoop
                }
                continue
            }
            
            switch decodeAndFillBuffer() {
            case .decoded:
                consecutiveNoFrames = 0
                totalDecoded += 1
            case .needsData:
                // A page is not complete yet: wait for the next data instead of filling the gap
                break decodeLoop
            case .hole:
                // libvorbisfile goes on after a gap or a damaged page
                consecutiveNoFrames += 1
                if consecutiveNoFrames >= 3 {
                    break decodeLoop
                }
            case .stop:
                break decodeLoop
            }
        }
        
        if totalDecoded > 0 && rendererContext.waiting.value {
            rendererContext.packetsSemaphore.signal()
        }
        
        return noErr
    }
    
    private enum DecodeResult {
        /// Frames were decoded and written
        case decoded
        /// Nothing to decode yet (an incomplete page), or the end once `markEOF()` was called
        case needsData
        /// A gap or a damaged page; decoding can go on after it
        case hole
        /// A seek, a stop or a new entry: decode nothing more now
        case stop
    }

    /// Decode audio and fill the renderer buffer
    private func decodeAndFillBuffer() -> DecodeResult {
        guard let pcmBuffer = pcmBuffer else { 
            return .stop
        }
        
        let framesRead = vfDecoder.readFrames(into: pcmBuffer, frameCount: frameCount)
        if framesRead == 0 {
            return .needsData
        }
        if framesRead < 0 {
            return .hole
        }
        
        pcmBuffer.frameLength = UInt32(framesRead)
        totalFramesProcessed += framesRead
        return processDecodedAudio(pcmBuffer: pcmBuffer, framesRead: framesRead) ? .decoded : .stop
    }
    
    // MARK: - Audio Format Setup
    
    // Setup audio format using the processingFormat from VorbisFileDecoder
    private func setupAudioFormat() {
        guard let entry = playerContext.audioReadingEntry, 
              let processingFormat = vfDecoder.processingFormat else { return }
        
        entry.lock.lock()
        
        // Use the decoder's deinterleaved format directly
        var asbd = processingFormat.streamDescription.pointee
        
        // Store the format in the entry
        entry.audioStreamFormat = asbd
        entry.isDecodedByVorbisProcessor = true
        entry.sampleRate = Float(vfDecoder.sampleRate)
        entry.packetDuration = Double(1) / Double(vfDecoder.sampleRate)
        
        // For streaming Ogg files, totalPcmSamples may not be available (returns error code)
        // In that case, use bitrate-based duration calculation with container overhead correction
        if vfDecoder.totalPcmSamples > 0 {
            // We have total samples - use packet offset for accurate duration
            entry.audioStreamState.dataPacketOffset = UInt64(vfDecoder.totalPcmSamples)
        } else {
            // Streaming - use bitrate for duration estimation
            if vfDecoder.nominalBitrate > 0 {
                entry.audioStreamState.bitRate = Double(vfDecoder.nominalBitrate) * oggContainerOverheadFactor
            } else {
                // Fallback: use typical bitrates for Vorbis quality
                let estimatedBitrate = vfDecoder.channels == 2 ? fallbackBitrateStereo : fallbackBitrateMono
                entry.audioStreamState.bitRate = estimatedBitrate * oggContainerOverheadFactor
            }
        }
        entry.audioStreamState.processedDataFormat = true
        entry.audioStreamState.readyForDecoding = true
        entry.lock.unlock()
        
        // Create audio converter from decoder format to output format
        createAudioConverter(from: processingFormat, to: outputAudioFormat)
    }
    
    /// Create audio converter from decoder format to output format
    private func createAudioConverter(from sourceFormat: AVAudioFormat, to destFormat: AudioStreamBasicDescription) {
        audioConverter = nil
        
        var dest = destFormat
        
        guard let destAVFormat = AVAudioFormat(streamDescription: &dest) else {
            Logger.error("Failed to create output AVAudioFormat", category: .audioRendering)
            return
        }
        
        guard let converter = AVAudioConverter(from: sourceFormat, to: destAVFormat) else {
            Logger.error("Failed to create AVAudioConverter", category: .audioRendering)
            return
        }
        
        audioConverter = converter
    }
    
    // MARK: - Audio Processing
    
    /// Process decoded audio using AVAudioConverter
    /// - Parameters:
    ///   - pcmBuffer: The PCM buffer containing decoded audio
    ///   - framesRead: Number of frames read
    /// - Returns: false when decoding has to stop (a seek, a stop or a new entry)
    private func processDecodedAudio(pcmBuffer: AVAudioPCMBuffer, framesRead: Int) -> Bool {
        guard playerContext.audioReadingEntry != nil,
              let converter = audioConverter else { return false }
        
        // Set the input buffer's frame length
        pcmBuffer.frameLength = UInt32(framesRead)
        
        // Room for all the frames the input becomes at the output rate: a smaller buffer leaves
        // input unused, and the next read overwrites it
        let ratio = converter.outputFormat.sampleRate / converter.inputFormat.sampleRate
        let capacity = AVAudioFrameCount((Double(framesRead) * ratio).rounded(.up)) + 64
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: converter.outputFormat,
            frameCapacity: capacity
        ) else { return false }
        
        var error: NSError?
        var inputConsumed = false
        
        let status = converter.convert(to: outputBuffer, error: &error) { inNumPackets, outStatus in
            if inputConsumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            inputConsumed = true
            outStatus.pointee = .haveData
            return pcmBuffer
        }
        
        guard status != .error, outputBuffer.frameLength > 0 else {
            // The resampler may keep a short block to itself until more input comes
            return status != .error
        }
        return write(outputBuffer)
    }

    /// The stream has ended: decodes what is left. The decode loop waits for 4 KB of new data, so
    /// without this the last pages (about half a second) are never played. Also opens a file
    /// shorter than the 16 KB the format waits for, and drains the converter.
    func finishStream() {
        guard isInitialized, let entry = playerContext.audioReadingEntry else { return }
        vfDecoder.markEOF()
        if !entry.audioStreamState.processedDataFormat {
            do { try vfDecoder.openIfNeeded() } catch { return }
            guard vfDecoder.sampleRate > 0, vfDecoder.channels > 0 else { return }
            setupAudioFormat()
            if pcmBuffer == nil, let processingFormat = vfDecoder.processingFormat {
                pcmBuffer = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: UInt32(frameCount))
            }
            guard entry.audioStreamState.processedDataFormat else { return }
        }
        // `readFrames` returns 0 at the end now that the end is marked; a hole is skipped
        var holes = 0
        decodeLoop: while !isStopping {
            switch decodeAndFillBuffer() {
            case .decoded:
                holes = 0
            case .hole:
                holes += 1
                if holes >= 8 { break decodeLoop }
            case .needsData:
                break decodeLoop
            case .stop:
                return
            }
        }
        drainConverter()
        if rendererContext.waiting.value {
            rendererContext.packetsSemaphore.signal()
        }
    }

    private var isStopping: Bool {
        playerContext.internalState == .disposed
            || playerContext.internalState == .pendingNext
            || playerContext.internalState == .stopped
    }

    /// Writes the frames the converter still holds after its last input (resampler latency)
    private func drainConverter() {
        guard let converter = audioConverter else { return }
        while !isStopping {
            guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: converter.outputFormat,
                                                      frameCapacity: UInt32(frameCount)) else { return }
            var error: NSError?
            let status = converter.convert(to: outputBuffer, error: &error) { _, outStatus in
                outStatus.pointee = .endOfStream
                return nil
            }
            guard status != .error, outputBuffer.frameLength > 0 else { break }
            guard write(outputBuffer) else { break }
        }
        converter.reset()
    }

    /// Copies converted frames into the renderer's ring buffer, waiting until all of them fit:
    /// copying only what fits would drop the rest.
    /// - Returns: false when nothing was written because decoding has to stop (a seek, a stop or
    ///   a new entry); the callers then stop decoding as well
    @discardableResult
    private func write(_ outputBuffer: AVAudioPCMBuffer) -> Bool {
        // past the entry's end nothing more is decoded: the player ends it
        guard !window.reachedEnd else { return false }
        let decoded = Int(outputBuffer.frameLength)
        // counted once the frames are written: a stop or seek while waiting for room writes nothing
        let windowed = window.peek(decoded)
        guard windowed.keep > 0 else {
            _ = window.admit(decoded)
            return !window.reachedEnd
        }
        let skipped = windowed.drop
        let needed = UInt32(windowed.keep)
        while true {
            rendererContext.lock.lock()
            let currentUsed = rendererContext.bufferContext.frameUsedCount
            let currentTotal = rendererContext.bufferContext.totalFrameCount
            rendererContext.lock.unlock()
            
            if currentUsed > currentTotal {
                return false
            }
            // A block larger than the whole buffer cannot wait for room: copy what fits
            // (waiting at a hold is waiting like for room)
            if currentTotal - currentUsed >= min(needed, currentTotal), !waitsAtHold() {
                break
            }
            if isStopping {
                return false
            }
            if let playingEntry = playerContext.audioPlayingEntry,
               playingEntry.seekRequest.requested, playingEntry.calculatedBitrate() > 0 {
                processorCallback?(.processSource)
                if rendererContext.waiting.value {
                    rendererContext.packetsSemaphore.signal()
                }
                return false
            }
            
            rendererContext.waiting.write { $0 = true }
            rendererContext.packetsSemaphore.wait()
            rendererContext.waiting.write { $0 = false }
        }
        
        rendererContext.lock.lock()
        let start = rendererContext.bufferContext.frameStartIndex
        let currentEnd = (rendererContext.bufferContext.frameStartIndex + rendererContext.bufferContext.frameUsedCount) % rendererContext.bufferContext.totalFrameCount
        let totalFrameCount = rendererContext.bufferContext.totalFrameCount
        let currentUsed = rendererContext.bufferContext.frameUsedCount
        rendererContext.lock.unlock()
        
        // (frames that don't fit are lost, but the audio's time passes over them)
        _ = window.admit(decoded)

        // Calculate actual space available
        let actualFramesLeft = totalFrameCount - currentUsed
        let framesToCopy = min(needed, actualFramesLeft)
        
        let bytesPerFrame = Int(rendererContext.bufferContext.sizeInBytes)
        guard let sourceData = outputBuffer.audioBufferList.pointee.mBuffers.mData?
            .assumingMemoryBound(to: UInt8.self).advanced(by: skipped * bytesPerFrame) else { return false }
        let destData = rendererContext.audioBuffer.mData?.assumingMemoryBound(to: UInt8.self)
        
        if currentEnd >= start {
            // Ring buffer wraps
            let framesToEnd = totalFrameCount - currentEnd
            let firstChunkFrames = min(framesToCopy, framesToEnd)
            let firstChunkBytes = Int(firstChunkFrames) * bytesPerFrame
            let firstChunkOffset = Int(currentEnd) * bytesPerFrame
            
            // Copy first chunk to end of buffer
            memcpy(destData?.advanced(by: firstChunkOffset), sourceData, firstChunkBytes)
            
            // Copy second chunk to start of buffer if needed
            if firstChunkFrames < framesToCopy {
                let secondChunkFrames = framesToCopy - firstChunkFrames
                let secondChunkBytes = Int(secondChunkFrames) * bytesPerFrame
                memcpy(destData, sourceData.advanced(by: firstChunkBytes), secondChunkBytes)
            }
        } else {
            // No wrap
            let chunkBytes = Int(framesToCopy) * bytesPerFrame
            let offset = Int(currentEnd) * bytesPerFrame
            memcpy(destData?.advanced(by: offset), sourceData, chunkBytes)
        }
        
        fillUsedFrames(framesCount: framesToCopy)
        updateProcessedPackets(inNumberPackets: framesToCopy)
        return true
    }
    
    /// Process a seek request
    ///
    /// Seeking is not supported for Ogg Vorbis streams.
    /// For HTTP streams, seeking is extremely difficult because:
    /// 1. Need to find Ogg page boundaries
    /// 2. Need Vorbis headers to initialize decoder
    /// 3. Headers are only at the beginning of the file
    ///
    /// Note: Future enhancement could support seeking in local files
    /// by fetching headers and using libvorbisfile's built-in seeking.
    func processSeek() {
        // Seeking not supported - UI should check AudioPlayer.isSeekable
    }
    
    // MARK: - Helper Methods
    
    /// Update the processed packets information
    /// - Parameter inNumberPackets: The number of packets processed
    private func updateProcessedPackets(inNumberPackets: UInt32) {
        guard let readingEntry = playerContext.audioReadingEntry else { return }
        let processedPackCount = readingEntry.processedPacketsState.count
        let maxPackets = 4096
        
        if processedPackCount < maxPackets {
            let count = min(Int(inNumberPackets), maxPackets - Int(processedPackCount))
            let packetSize: UInt32 = UInt32(readingEntry.audioStreamFormat.mBytesPerFrame)
            
            readingEntry.lock.lock()
            readingEntry.processedPacketsState.sizeTotal += (packetSize * UInt32(count))
            readingEntry.processedPacketsState.count += UInt32(count)
            readingEntry.lock.unlock()
        }
    }
    
    /// Advances the processed frames for buffer and reading entry
    /// - Parameter frameCount: The number of frames to advance
    @inline(__always)
    private func fillUsedFrames(framesCount: UInt32) {
        rendererContext.lock.lock()
        rendererContext.bufferContext.frameUsedCount += framesCount
        rendererContext.lock.unlock()
        
        playerContext.audioReadingEntry?.lock.lock()
        playerContext.audioReadingEntry?.framesState.queued += Int(framesCount)
        playerContext.audioReadingEntry?.lock.unlock()
    }
    
    /// Clean up allocated buffers
    private func cleanupBuffers() {
        pcmBuffer = nil
    }
}
