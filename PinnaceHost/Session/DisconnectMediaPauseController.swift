import Foundation
import OSLog
import PinnaceHostKit
import Synchronization

private let log = Logger.host("MediaPause")

/// Coordinates AirPods-style pause-on-disconnect with a bounded mute-hold window.
///
/// While the detached `MutedAudioHandoff` keeps local Mac speakers silenced via `CATapMutedWhenTapped`, this
/// controller immediately dispatches pause-only (`kMRPause`), waits for consecutive post-pause silence (or the hard
/// upper bound), and then releases the tap. If a new session connects during the hold window, `cancelForNewSession()`
/// releases the old tap synchronously without ever sending Play/Resume.
@MainActor
final class DisconnectMediaPauseController {
  enum HoldEndReason: Equatable, Sendable {
    case silenceConfirmed
    case timedOut
    case cancelledForNewSession
    case superseded
  }

  struct HoldMetrics: Equatable, Sendable {
    var pauseDispatched: Bool
    var endReason: HoldEndReason
  }

  static let defaultSilenceConfirmDurationNs: UInt64 = AudioActivityTracker.defaultSilenceConfirmDurationNs
  static let defaultMaxHoldDuration: Duration = .milliseconds(550)

  private struct ActiveHold {
    let id: UInt64
    let handoff: MutedAudioHandoff
    var task: Task<Void, Never>?
  }

  private let pauser: any MediaPlaybackPausing
  private let silenceConfirmDurationNs: UInt64
  private let maxHoldDuration: Duration
  private let onHoldEnded: (@MainActor (HoldMetrics) -> Void)?

  private var nextHoldID: UInt64 = 0
  private var activeHold: ActiveHold?

  var isHolding: Bool { activeHold != nil }
  var activeHoldID: UInt64? { activeHold?.id }

  init(
    pauser: any MediaPlaybackPausing = SystemMediaRemotePauser(),
    silenceConfirmDurationNs: UInt64 = DisconnectMediaPauseController.defaultSilenceConfirmDurationNs,
    maxHoldDuration: Duration = DisconnectMediaPauseController.defaultMaxHoldDuration,
    onHoldEnded: (@MainActor (HoldMetrics) -> Void)? = nil
  ) {
    self.pauser = pauser
    self.silenceConfirmDurationNs = silenceConfirmDurationNs
    self.maxHoldDuration = maxHoldDuration
    self.onHoldEnded = onHoldEnded
  }

  /// Dispatches pause-only immediately under mute protection, then holds `handoff` muted until post-pause silence
  /// is confirmed or `maxHoldDuration` elapses.
  func beginPauseAndMuteHold(handoff: MutedAudioHandoff) {
    if let existing = activeHold {
      activeHold = nil
      existing.task?.cancel()
      existing.handoff.stop()
      log.notice("Superseded previous disconnect mute-hold id=\(existing.id)")
      onHoldEnded?(HoldMetrics(pauseDispatched: false, endReason: .superseded))
    }

    nextHoldID &+= 1
    let holdID = nextHoldID

    let dispatched = pauser.pauseOnly()
    handoff.activity.beginPostPauseSilenceMonitoring(requiredSilentNs: silenceConfirmDurationNs)
    activeHold = ActiveHold(id: holdID, handoff: handoff, task: nil)
    log.notice("Started disconnect mute-hold id=\(holdID) pauseDispatched=\(dispatched)")

    let task = Task { @MainActor [weak self] in
      guard let self else {
        handoff.stop()
        return
      }
      let reason = await self.awaitSilenceOrTimeout(handoff: handoff, maxHoldDuration: self.maxHoldDuration)
      self.finishHold(id: holdID, handoff: handoff, pauseDispatched: dispatched, reason: reason)
    }
    activeHold?.task = task
  }

  /// Synchronously cancels any in-flight mute-hold and releases the old tap before a new session acquires its stage.
  /// Never sends any Play/Resume command.
  func cancelForNewSession() {
    guard let hold = activeHold else { return }
    activeHold = nil
    hold.task?.cancel()
    hold.handoff.stop()
    log.notice("Cancelled disconnect mute-hold id=\(hold.id) for incoming session (no auto-resume)")
    onHoldEnded?(HoldMetrics(pauseDispatched: false, endReason: .cancelledForNewSession))
  }

  /// Awaits completion of the current mute-hold task, if any (used during graceful host quit).
  func waitForIdle() async {
    while let task = activeHold?.task {
      await task.value
    }
  }

  private func finishHold(
    id: UInt64,
    handoff: MutedAudioHandoff,
    pauseDispatched: Bool,
    reason: HoldEndReason
  ) {
    handoff.stop()
    guard activeHold?.id == id else { return }
    activeHold = nil
    log.notice("Ended disconnect mute-hold id=\(id) reason=\(String(describing: reason), privacy: .public)")
    onHoldEnded?(HoldMetrics(pauseDispatched: pauseDispatched, endReason: reason))
  }

  private func awaitSilenceOrTimeout(handoff: MutedAudioHandoff, maxHoldDuration: Duration) async -> HoldEndReason {
    let resolved = Mutex<HoldEndReason?>(nil)
    let timeoutTask = Task {
      do {
        try await Task.sleep(for: maxHoldDuration)
        resolved.withLock { if $0 == nil { $0 = .timedOut } }
        handoff.activity.cancelSilenceWait()
      } catch {
        // Cancelled because silence was confirmed or the hold was cancelled/superseded.
      }
    }
    let silenced = await withTaskCancellationHandler {
      await handoff.activity.waitForPostPauseSilence()
    } onCancel: {
      timeoutTask.cancel()
      handoff.activity.cancelSilenceWait()
    }
    timeoutTask.cancel()
    if Task.isCancelled {
      return .cancelledForNewSession
    }
    if silenced {
      return .silenceConfirmed
    }
    return resolved.withLock { $0 } ?? .cancelledForNewSession
  }
}
