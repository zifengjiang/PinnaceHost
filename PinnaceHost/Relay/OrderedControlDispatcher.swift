import Foundation
import Synchronization

/// Serializes asynchronous `@MainActor` control actions in strict FIFO enqueue order so fast successive
/// requests (such as `.setDesktopMode` followed by `.resizeDisplay`) can never overtake one another.
nonisolated final class OrderedControlDispatcher<Item: Sendable>: Sendable {
  private nonisolated struct State: Sendable {
    var queue: [Item] = []
    var isDraining = false
    var isStopped = false
    var idleWaiters: [CheckedContinuation<Void, Never>] = []
  }

  private nonisolated enum PopResult: Sendable {
    case item(Item)
    case done([CheckedContinuation<Void, Never>])
  }

  private let state = Mutex(State())
  private let coalesceTrailing: @Sendable (inout Item, Item) -> Bool
  private let handle: @MainActor @Sendable (Item) async -> Void

  init(
    coalesceTrailing: @escaping @Sendable (inout Item, Item) -> Bool = { _, _ in false },
    handle: @escaping @MainActor @Sendable (Item) async -> Void
  ) {
    self.coalesceTrailing = coalesceTrailing
    self.handle = handle
  }

  func enqueue(_ item: Item) {
    let shouldStart = state.withLock { s -> Bool in
      guard !s.isStopped else { return false }
      if !s.queue.isEmpty {
        var last = s.queue[s.queue.count - 1]
        if coalesceTrailing(&last, item) {
          s.queue[s.queue.count - 1] = last
        } else {
          s.queue.append(item)
        }
      } else {
        s.queue.append(item)
      }
      if !s.isDraining {
        s.isDraining = true
        return true
      }
      return false
    }
    if shouldStart {
      Task { @MainActor [weak self] in
        await self?.drainLoop()
      }
    }
  }

  func stop() {
    let waitersToResume: [CheckedContinuation<Void, Never>] = state.withLock { s in
      s.isStopped = true
      s.queue.removeAll()
      guard !s.isDraining else { return [] }
      let waiters = s.idleWaiters
      s.idleWaiters.removeAll()
      return waiters
    }
    for waiter in waitersToResume {
      waiter.resume()
    }
  }

  func waitUntilIdle() async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let immediate = state.withLock { s -> Bool in
        if !s.isDraining && s.queue.isEmpty {
          return true
        }
        s.idleWaiters.append(continuation)
        return false
      }
      if immediate {
        continuation.resume()
      }
    }
  }

  @MainActor
  private func drainLoop() async {
    while true {
      let pop = state.withLock { s -> PopResult in
        if !s.isStopped, !s.queue.isEmpty {
          return .item(s.queue.removeFirst())
        }
        s.isDraining = false
        let waiters = s.idleWaiters
        s.idleWaiters.removeAll()
        return .done(waiters)
      }
      switch pop {
      case .item(let next):
        await handle(next)
      case .done(let waiters):
        for waiter in waiters {
          waiter.resume()
        }
        return
      }
    }
  }
}
