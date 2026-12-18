import Dispatch
import Foundation
import PinnaceHostKit
import PinnaceProtocol
import Synchronization
import Testing

@Suite("StreamControl")
nonisolated struct StreamControlTests {
  @Test("setMaxFrameRate drops to PiP 1-2fps and immediately restores 60fps; setScale updates scale without display resize")
  func dynamicFPSAndScaleAdjustQualityImmediately() {
    let queue = DispatchQueue(label: "test.stream.control")
    let qualities = Mutex<[StreamQuality]>([])

    let streamer = ScreenStreamer(
      displayID: 0,
      menuBarHeight: 0,
      geometry: DisplaySize(width: 1180, height: 2556),
      maxBitrate: 20_000_000,
      maxFrameRate: 60,
      fitsContent: true,
      fullChromaAllowed: true,
      highDynamicRange: false,
      audio: true,
      queue: queue,
      send: { _, _ in },
      onQuality: { quality in qualities.withLock { $0.append(quality) } },
      backlog: { 0 },
      baseSizeOverride: DisplaySize(width: 1180, height: 2556)
    )

    queue.sync {
      // Enter PiP at 1 fps, step to 2 fps, then restore (including 120 -> clamped to 60 fps).
      streamer.setMaxFrameRate(1)
      streamer.setMaxFrameRate(2)
      streamer.setMaxFrameRate(120)

      // Network degraded: lower encoding scale without touching virtual display geometry.
      streamer.setScale(0.5)
      streamer.setScale(0.75)
      streamer.setScale(1.0)

      // Clamping & invalid value guards.
      streamer.setScale(.nan)
      streamer.setScale(.infinity)
      streamer.setScale(0.1)
    }

    let emitted = qualities.withLock { $0 }
    #expect(emitted.count == 7)
    #expect(emitted[0].fps == 1)
    #expect(emitted[1].fps == 2)
    #expect(emitted[2].fps == 60)
    #expect(abs(emitted[3].scale - 0.5) < 0.01)
    #expect(abs(emitted[4].scale - 0.75) < 0.01)
    #expect(abs(emitted[5].scale - 1.0) < 0.01)
    #expect(abs(emitted[6].scale - 0.25) < 0.01)
  }

  @Test("setCaptureTarget updates desktopMode, displayID, menuBarHeight, and geometry cleanly")
  func setCaptureTargetUpdatesModeAndGeometry() {
    let queue = DispatchQueue(label: "test.stream.captureTarget")
    let streamer = ScreenStreamer(
      displayID: 100,
      menuBarHeight: 24,
      geometry: DisplaySize(width: 1180, height: 2556),
      desktopMode: .singleApp,
      maxBitrate: 20_000_000,
      maxFrameRate: 60,
      fitsContent: true,
      fullChromaAllowed: true,
      highDynamicRange: false,
      audio: true,
      queue: queue,
      send: { _, _ in },
      onQuality: { _ in },
      backlog: { 0 },
      baseSizeOverride: DisplaySize(width: 1180, height: 2556)
    )

    queue.sync {
      #expect(streamer.currentTarget == ScreenStreamer.CaptureTarget(
        displayID: 100,
        menuBarHeight: 24,
        geometry: DisplaySize(width: 1180, height: 2556),
        desktopMode: .singleApp
      ))

      let fullTarget = ScreenStreamer.CaptureTarget(
        displayID: 200,
        menuBarHeight: 0,
        geometry: DisplaySize(width: 2560, height: 1440),
        desktopMode: .fullDesktop
      )
      streamer.setCaptureTarget(fullTarget)
      #expect(streamer.currentTarget == fullTarget)

      let restoredTarget = ScreenStreamer.CaptureTarget(
        displayID: 100,
        menuBarHeight: 24,
        geometry: DisplaySize(width: 1180, height: 2556),
        desktopMode: .singleApp
      )
      streamer.setCaptureTarget(restoredTarget)
      #expect(streamer.currentTarget == restoredTarget)
    }
  }

  @Test("setCaptureTarget and displayResized preserve active high-fidelity audio config without reinitializing")
  func desktopModeSwitchAndResizePreserveAudioConfig() {
    let queue = DispatchQueue(label: "test.stream.audioPreserved")
    let streamer = ScreenStreamer(
      displayID: 100,
      menuBarHeight: 24,
      geometry: DisplaySize(width: 1180, height: 2556),
      desktopMode: .singleApp,
      maxBitrate: 20_000_000,
      maxFrameRate: 60,
      fitsContent: true,
      fullChromaAllowed: true,
      highDynamicRange: false,
      audio: true,
      queue: queue,
      send: { _, _ in },
      onQuality: { _ in },
      backlog: { 0 },
      baseSizeOverride: DisplaySize(width: 1180, height: 2556),
      audioPathHint: { .lanDirect }
    )
    defer { streamer.stop() }

    let applied = streamer.setAudioConfig(profile: .auto, bitrate: nil)
    #expect(applied.profile == .pcmLossless)
    #expect(applied.codec == .pcmInt16LE)
    #expect(applied.bitrate == 1_536_000)
    #expect(applied.generation == 1)

    queue.sync {
      streamer.setCaptureTarget(ScreenStreamer.CaptureTarget(
        displayID: 200,
        menuBarHeight: 0,
        geometry: DisplaySize(width: 2560, height: 1440),
        desktopMode: .fullDesktop
      ))
      streamer.displayResized(to: DisplaySize(width: 1920, height: 1080))
      streamer.setCaptureTarget(ScreenStreamer.CaptureTarget(
        displayID: 100,
        menuBarHeight: 24,
        geometry: DisplaySize(width: 1180, height: 2556),
        desktopMode: .singleApp
      ))
    }

    #expect(streamer.currentAudioConfig == applied)
  }
}
