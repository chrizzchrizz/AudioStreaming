//
//  AudioOutputRoute.swift
//  AudioStreaming
//

import AVFoundation

/// How far ahead the renderer output may render, from the current route.
///
/// - Device outputs (speaker, headphones, Bluetooth, USB): the route latency plus a margin
///   (`AudioPlayerConfiguration.rendererDeviceLeadInSeconds`), short so EQ changes are heard quickly.
/// - AirPlay and CarPlay: no limit, they need to buffer far ahead.
/// - macOS, the iOS app on a Mac and Mac Catalyst: no limit. AirPlay picked in an app's route
///   picker leaves the default Core Audio output on the built-in device, so the route cannot tell
///   AirPlay there; a short lead then starves AirPlay (crackling and dropouts).
final class AudioOutputRoute {
    /// Called when the route may have changed, on an arbitrary thread
    var onChange: (() -> Void)?

    /// Overrides the limit, for tests. `.some(nil)` means no limit.
    var leadLimitOverride: TimeInterval?? {
        didSet { onChange?() }
    }

    /// Added to the route's latency
    private let margin: TimeInterval

    private var observer: NSObjectProtocol?

    init(margin: TimeInterval = 0.25) {
        self.margin = margin
        #if !os(macOS)
        observer = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.onChange?()
        }
        #endif
    }

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// The most audio to render ahead, in seconds. `nil` means no limit. Reads the route, so cache it.
    func leadLimit() -> TimeInterval? {
        if let leadLimitOverride { return leadLimitOverride }
        #if os(macOS)
        return nil
        #else
        let processInfo = ProcessInfo.processInfo
        if processInfo.isMacCatalystApp || processInfo.isiOSAppOnMac {
            return nil
        }
        let session = AVAudioSession.sharedInstance()
        let remotePorts: Set<AVAudioSession.Port> = [.airPlay, .carAudio]
        let outputs = session.currentRoute.outputs
        guard !outputs.isEmpty, !outputs.contains(where: { remotePorts.contains($0.portType) }) else { return nil }
        return session.outputLatency + margin
        #endif
    }
}
