import AppKit
import CoreGraphics
import Foundation
import OSLog
import PinnaceProtocol

private let log = Logger.host("DisplayMirror")

/// Manages temporarily mirroring physical Mac displays onto the session's `VirtualDisplay` for `.fullDesktop` mode,
/// and atomically restoring the original display topology on exit or disconnect.
///
/// Tier 1 hardware mirroring (`CGConfigureDisplayMirrorOfDisplay` / `CGCompleteDisplayConfiguration`) is disabled by
/// default (`defaultHardwareMirroringEnabled == false`) because on macOS 27.4 (`26D5036g`) SkyLight
/// (`SLSCompleteDisplayConfigurationWithOption` -> `PKGTransactionSetMenuBars` ->
/// `PKGManagedMenuSpaceSetNeedsMenuBarRebuildType`) can deadlock against `com.apple.coreanimation.render-server`
/// (`CA::Render::Fence::resolve_batches`) and trigger a 40-second WindowServer Watchdog crash.
@MainActor
public final class DisplayMirrorController {
  public struct DisplaySnapshot: Equatable, Sendable {
    public var id: CGDirectDisplayID
    public var bounds: CGRect
    public var previousMirrorMaster: CGDirectDisplayID
    public var wasMain: Bool

    public init(
      id: CGDirectDisplayID,
      bounds: CGRect,
      previousMirrorMaster: CGDirectDisplayID,
      wasMain: Bool
    ) {
      self.id = id
      self.bounds = bounds
      self.previousMirrorMaster = previousMirrorMaster
      self.wasMain = wasMain
    }
  }

  public enum MirrorOutcome: Equatable, Sendable {
    case mirrored(physicalCount: Int)
    case headless
    case failed(String)
  }

  public struct Backend: Sendable {
    public var onlineDisplayIDs: @MainActor @Sendable () -> [CGDirectDisplayID]
    public var displayBounds: @MainActor @Sendable (CGDirectDisplayID) -> CGRect
    public var mirrorsDisplay: @MainActor @Sendable (CGDirectDisplayID) -> CGDirectDisplayID
    public var mainDisplayID: @MainActor @Sendable () -> CGDirectDisplayID
    public var hasAppKitScreen: @MainActor @Sendable (CGDirectDisplayID) -> Bool
    public var applyTransaction: @MainActor @Sendable (
      _ originUpdates: [(CGDirectDisplayID, Int32, Int32)],
      _ mirrorUpdates: [(CGDirectDisplayID, CGDirectDisplayID)]
    ) -> CGError
    public var sleep: @MainActor @Sendable (Duration) async -> Void

    public init(
      onlineDisplayIDs: @escaping @MainActor @Sendable () -> [CGDirectDisplayID],
      displayBounds: @escaping @MainActor @Sendable (CGDirectDisplayID) -> CGRect,
      mirrorsDisplay: @escaping @MainActor @Sendable (CGDirectDisplayID) -> CGDirectDisplayID,
      mainDisplayID: @escaping @MainActor @Sendable () -> CGDirectDisplayID,
      hasAppKitScreen: @escaping @MainActor @Sendable (CGDirectDisplayID) -> Bool,
      applyTransaction: @escaping @MainActor @Sendable (
        _ originUpdates: [(CGDirectDisplayID, Int32, Int32)],
        _ mirrorUpdates: [(CGDirectDisplayID, CGDirectDisplayID)]
      ) -> CGError,
      sleep: @escaping @MainActor @Sendable (Duration) async -> Void
    ) {
      self.onlineDisplayIDs = onlineDisplayIDs
      self.displayBounds = displayBounds
      self.mirrorsDisplay = mirrorsDisplay
      self.mainDisplayID = mainDisplayID
      self.hasAppKitScreen = hasAppKitScreen
      self.applyTransaction = applyTransaction
      self.sleep = sleep
    }

    public static let live = Backend(
      onlineDisplayIDs: {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(32, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
      },
      displayBounds: { CGDisplayBounds($0) },
      mirrorsDisplay: { CGDisplayMirrorsDisplay($0) },
      mainDisplayID: { CGMainDisplayID() },
      hasAppKitScreen: { id in NSScreen.screens.contains { $0.displayID == id } },
      applyTransaction: { originUpdates, mirrorUpdates in
        var config: CGDisplayConfigRef?
        let beginErr = CGBeginDisplayConfiguration(&config)
        guard beginErr == .success, let config else { return beginErr }
        for (displayID, masterID) in mirrorUpdates {
          let err = CGConfigureDisplayMirrorOfDisplay(config, displayID, masterID)
          if err != .success {
            CGCancelDisplayConfiguration(config)
            return err
          }
        }
        for (displayID, x, y) in originUpdates {
          let err = CGConfigureDisplayOrigin(config, displayID, x, y)
          if err != .success {
            CGCancelDisplayConfiguration(config)
            return err
          }
        }
        return CGCompleteDisplayConfiguration(config, .forSession)
      },
      sleep: { duration in try? await Task.sleep(for: duration) }
    )
  }

  /// Disabled by default as a P0 workaround for a macOS 27.4 (`26D5036g`) SkyLight/WindowServer Watchdog deadlock:
  /// `CGCompleteDisplayConfiguration` (`SLSCompleteDisplayConfigurationWithOption`) during mirror changes can deadlock
  /// `ws_main_thread` (`PKGTransactionSetMenuBars` -> `PKGManagedMenuSpaceSetNeedsMenuBarRebuildType` ->
  /// `-[CAContext dealloc]` -> `CA::Transaction::commit()`) against `com.apple.coreanimation.render-server`
  /// (`CA::Render::Fence::resolve_batches`).
  public static let defaultHardwareMirroringEnabled = false

  private let backend: Backend
  public let hardwareMirroringEnabled: Bool
  public private(set) var activeSnapshot: [DisplaySnapshot] = []
  public private(set) var mirroredMasterID: CGDirectDisplayID?

  public var isMirroring: Bool { mirroredMasterID != nil }

  public init(
    backend: Backend = .live,
    hardwareMirroringEnabled: Bool = DisplayMirrorController.defaultHardwareMirroringEnabled
  ) {
    self.backend = backend
    self.hardwareMirroringEnabled = hardwareMirroringEnabled
  }

  /// Mirrors all online displays (other than `masterID` and `extraExcluded`) onto `masterID` after placing `masterID`
  /// at `(0, 0)` so it serves as the primary macOS display.
  public func mirrorPhysicalDisplays(
    onto masterID: CGDirectDisplayID,
    excluding extraExcluded: Set<CGDirectDisplayID> = []
  ) async -> MirrorOutcome {
    guard hardwareMirroringEnabled else {
      log.notice("Skipping Tier 1 hardware display mirroring onto \(masterID): disabled by default due to macOS 27.4 WindowServer deadlock")
      return .failed("Hardware display mirroring disabled by default (macOS 27.4 WindowServer deadlock workaround)")
    }
    if mirroredMasterID == masterID {
      return activeSnapshot.isEmpty ? .headless : .mirrored(physicalCount: activeSnapshot.count)
    }
    if isMirroring {
      _ = await restore(relocatingVirtualDisplay: nil)
    }

    let online = backend.onlineDisplayIDs()
    guard online.contains(masterID) else {
      return .failed("Virtual display \(masterID) is not online")
    }

    let currentMain = backend.mainDisplayID()
    let excluded = extraExcluded.union([masterID])
    let targets = online.filter { !excluded.contains($0) }
    guard !targets.isEmpty else {
      log.notice("No physical displays online; running fullDesktop headlessly on display \(masterID)")
      return .headless
    }

    let snapshots: [DisplaySnapshot] = targets.map { id in
      DisplaySnapshot(
        id: id,
        bounds: backend.displayBounds(id),
        previousMirrorMaster: backend.mirrorsDisplay(id),
        wasMain: id == currentMain
      )
    }

    let mirrorUpdates = snapshots.map { ($0.id, masterID) }
    let status = backend.applyTransaction([(masterID, 0, 0)], mirrorUpdates)
    guard status == .success else {
      log.error("Display mirror configuration failed with CGError \(status.rawValue)")
      return .failed("CGCompleteDisplayConfiguration failed (\(status.rawValue))")
    }

    activeSnapshot = snapshots
    mirroredMasterID = masterID

    var settled = false
    for _ in 0..<60 {
      let allMirrored = snapshots.allSatisfy { backend.mirrorsDisplay($0.id) == masterID }
      if allMirrored, backend.mainDisplayID() == masterID, backend.hasAppKitScreen(masterID) {
        settled = true
        break
      }
      await backend.sleep(.milliseconds(25))
    }

    guard settled else {
      log.error("Timed out waiting for physical displays to mirror onto \(masterID); rolling back")
      _ = await restore(relocatingVirtualDisplay: masterID)
      return .failed("Timed out waiting for display mirroring to settle")
    }

    log.notice("Mirrored \(snapshots.count) physical display(s) onto virtual display \(masterID)")
    return .mirrored(physicalCount: snapshots.count)
  }

  /// Atomically unmirrors previously mirrored physical displays and restores their original origins.
  @discardableResult
  public func restore(relocatingVirtualDisplay virtualID: CGDirectDisplayID? = nil) async -> Bool {
    guard hardwareMirroringEnabled, let masterID = mirroredMasterID else {
      activeSnapshot = []
      mirroredMasterID = nil
      return false
    }
    let snapshots = activeSnapshot
    let online = Set(backend.onlineDisplayIDs())

    var mirrorUpdates: [(CGDirectDisplayID, CGDirectDisplayID)] = []
    var originUpdates: [(CGDirectDisplayID, Int32, Int32)] = []

    let onlineSnapshots = snapshots.filter { online.contains($0.id) }
    let expectedMainID = onlineSnapshots.first(where: { $0.wasMain })?.id
      ?? onlineSnapshots.first(where: { $0.previousMirrorMaster == kCGNullDirectDisplay })?.id

    if let virtualID, online.contains(virtualID) {
      let mainSnap = expectedMainID.flatMap { id in onlineSnapshots.first(where: { $0.id == id }) }
      let offsetX = Int32(max(1, (mainSnap?.bounds.maxX ?? 1920).rounded()))
      originUpdates.append((virtualID, offsetX, 0))
    }

    for snap in onlineSnapshots {
      let targetMaster: CGDirectDisplayID = if snap.previousMirrorMaster != kCGNullDirectDisplay,
                                               online.contains(snap.previousMirrorMaster),
                                               snap.previousMirrorMaster != masterID {
        snap.previousMirrorMaster
      } else {
        kCGNullDirectDisplay
      }
      mirrorUpdates.append((snap.id, targetMaster))

      if targetMaster == kCGNullDirectDisplay {
        if snap.id == expectedMainID {
          originUpdates.append((snap.id, 0, 0))
        } else {
          originUpdates.append((snap.id, Int32(snap.bounds.minX.rounded()), Int32(snap.bounds.minY.rounded())))
        }
      }
    }

    let status = backend.applyTransaction(originUpdates, mirrorUpdates)
    if status != .success {
      log.error("Display mirror restore failed with CGError \(status.rawValue)")
    }

    if let expectedMainID {
      for _ in 0..<40 {
        let restoredMirrors = onlineSnapshots.allSatisfy { snap in
          let expectedMaster = (snap.previousMirrorMaster != kCGNullDirectDisplay && online.contains(snap.previousMirrorMaster) && snap.previousMirrorMaster != masterID)
            ? snap.previousMirrorMaster
            : kCGNullDirectDisplay
          return backend.mirrorsDisplay(snap.id) == expectedMaster
        }
        if restoredMirrors, backend.mainDisplayID() == expectedMainID {
          break
        }
        await backend.sleep(.milliseconds(25))
      }
    }

    activeSnapshot = []
    mirroredMasterID = nil
    log.notice("Restored physical display topology from virtual master \(masterID)")
    return status == .success
  }

  /// Returns an even-aligned pixel size (each side <= 4096) representing `displayID`'s native pixels, used by Tier 2 fallback.
  public nonisolated static func clampedPixelSize(for displayID: CGDirectDisplayID) -> DisplaySize? {
    if let mode = CGDisplayCopyDisplayMode(displayID), mode.pixelWidth > 0, mode.pixelHeight > 0 {
      return clampToEncoderLimit(width: mode.pixelWidth, height: mode.pixelHeight)
    }
    let bounds = CGDisplayBounds(displayID)
    guard bounds.width > 0, bounds.height > 0 else { return nil }
    return clampToEncoderLimit(width: Int(bounds.width.rounded()) * 2, height: Int(bounds.height.rounded()) * 2)
  }

  public nonisolated static func clampToEncoderLimit(width: Int, height: Int) -> DisplaySize {
    let rawW = Double(max(2, width))
    let rawH = Double(max(2, height))
    let scale = min(1.0, 4096.0 / rawW, 4096.0 / rawH)
    return DisplaySize(
      width: max(2, Int((rawW * scale).rounded()) & ~1),
      height: max(2, Int((rawH * scale).rounded()) & ~1)
    )
  }
}
