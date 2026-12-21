import AVFoundation
import XCTest
@testable import AudioStreaming

/// How far the renderer output renders ahead on device outputs is set by the configuration.
final class RendererDeviceLeadTests: XCTestCase {
    func testTheDefaultLeadIsAQuarterSecond() {
        XCTAssertEqual(AudioPlayerConfiguration().normalizeValues().rendererDeviceLeadInSeconds, 0.25)
        XCTAssertEqual(AudioPlayerConfiguration.default.rendererDeviceLeadInSeconds, 0.25)
    }

    func testAnInvalidLeadFallsBackToTheDefault() {
        XCTAssertEqual(AudioPlayerConfiguration(rendererDeviceLeadInSeconds: -1).normalizeValues().rendererDeviceLeadInSeconds, 0.25)
        XCTAssertEqual(AudioPlayerConfiguration(rendererDeviceLeadInSeconds: .nan).normalizeValues().rendererDeviceLeadInSeconds, 0.25)
        XCTAssertEqual(AudioPlayerConfiguration(rendererDeviceLeadInSeconds: .infinity).normalizeValues().rendererDeviceLeadInSeconds, 0.25)
        XCTAssertEqual(AudioPlayerConfiguration(rendererDeviceLeadInSeconds: 0).normalizeValues().rendererDeviceLeadInSeconds, 0)
        XCTAssertEqual(AudioPlayerConfiguration(rendererDeviceLeadInSeconds: 5).normalizeValues().rendererDeviceLeadInSeconds, 5)
    }

    #if !os(macOS)
    /// The lead on a device output is the route's latency plus the configured margin
    func testTheRouteAddsTheMarginToTheLatency() throws {
        let session = AVAudioSession.sharedInstance()
        let remotePorts: Set<AVAudioSession.Port> = [.airPlay, .carAudio]
        let outputs = session.currentRoute.outputs
        try XCTSkipIf(outputs.isEmpty || outputs.contains { remotePorts.contains($0.portType) }, "no device output")
        let limit = try XCTUnwrap(AudioOutputRoute(margin: 5).leadLimit())
        XCTAssertEqual(limit, session.outputLatency + 5, accuracy: 0.001)
    }

    func testThePlayerPassesTheLeadToTheRendererOutput() throws {
        let player = AudioPlayer(configuration: AudioPlayerConfiguration(outputMode: .renderer, rendererDeviceLeadInSeconds: 5))
        defer { player.stop() }
        let session = AVAudioSession.sharedInstance()
        let remotePorts: Set<AVAudioSession.Port> = [.airPlay, .carAudio]
        let outputs = session.currentRoute.outputs
        try XCTSkipIf(outputs.isEmpty || outputs.contains { remotePorts.contains($0.portType) }, "no device output")
        let output = try XCTUnwrap(sampleBufferOutput(of: player))
        let limit = try XCTUnwrap(output.route.leadLimit())
        XCTAssertEqual(limit, session.outputLatency + 5, accuracy: 0.001)
    }
    #endif
}
