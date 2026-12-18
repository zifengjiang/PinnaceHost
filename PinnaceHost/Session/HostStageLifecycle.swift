import Foundation

enum HostStageLifecycleError: Error {
  case stageUnavailable
}

/// Serializes last-session stage teardown against incoming `beginSession` requests so a newly joining session
/// always awaits any in-flight teardown before inspecting or creating the stage or desktop-mode state.
@MainActor
final class HostStageLifecycle<Stage> {
  struct Viewer: Equatable, Sendable {
    var key: String
    var name: String
  }

  private(set) var stage: Stage?
  private(set) var startingSessions: Set<UUID> = []
  private(set) var viewers: [UUID: Viewer] = [:]
  private(set) var controller: UUID?
  private var stageMaking: Task<Void, Never>?
  private var stageTeardownTask: Task<Void, Never>?

  var isTearingDown: Bool { stageTeardownTask != nil }

  func clearStage() {
    stage = nil
  }

  func setController(_ id: UUID?) {
    controller = id
  }

  func waitForTeardown() async {
    while let teardown = stageTeardownTask {
      await teardown.value
    }
  }

  func beginSession(
    id: UUID,
    key: String,
    name: String,
    onBeforeAcquireStage: @MainActor () -> Void,
    makeStage: @escaping @MainActor () async -> Stage?,
    onCancelledOrphanStage: @MainActor (Stage) -> Void,
    onFirstViewer: @MainActor () -> Void,
    onViewerJoined: @MainActor (Stage) -> Void
  ) async throws -> Stage {
    startingSessions.insert(id)
    defer { startingSessions.remove(id) }

    while let teardown = stageTeardownTask {
      await teardown.value
    }
    guard !Task.isCancelled, startingSessions.contains(id) else {
      throw CancellationError()
    }

    onBeforeAcquireStage()

    if stage == nil {
      let making = stageMaking ?? Task { @MainActor [self] in
        defer { stageMaking = nil }
        self.stage = await makeStage()
      }
      stageMaking = making
      await making.value
    }

    guard let stage else { throw HostStageLifecycleError.stageUnavailable }
    guard !Task.isCancelled, startingSessions.contains(id) else {
      startingSessions.remove(id)
      if viewers.isEmpty, startingSessions.isEmpty, stageTeardownTask == nil {
        self.stage = nil
        onCancelledOrphanStage(stage)
      }
      throw CancellationError()
    }

    if viewers.isEmpty {
      onFirstViewer()
    }
    viewers[id] = Viewer(key: key, name: name)
    onViewerJoined(stage)
    return stage
  }

  func endSession(
    id: UUID,
    onViewerRemoved: @MainActor (_ wasController: Bool) -> Void,
    teardownLastSession: @escaping @MainActor (Stage) async -> Void
  ) async {
    guard viewers.removeValue(forKey: id) != nil else {
      startingSessions.remove(id)
      return
    }
    let wasController = (controller == id)
    if wasController {
      controller = nil
    }
    onViewerRemoved(wasController)

    guard viewers.isEmpty else { return }
    if let existing = stageTeardownTask {
      await existing.value
      guard viewers.isEmpty else { return }
    }
    guard let stage else { return }

    let teardown = Task { @MainActor [self] in
      defer { self.stageTeardownTask = nil }
      await teardownLastSession(stage)
    }
    stageTeardownTask = teardown
    await teardown.value
  }
}
