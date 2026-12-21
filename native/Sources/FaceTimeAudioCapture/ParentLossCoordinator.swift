import Foundation

/// The ordered control stream owns close intent; stdout failure can arrive first.
final class ParentLossCoordinator: @unchecked Sendable {
  private let lock = NSLock()
  private var handler: (@Sendable () -> Void)?
  private var closeSafe = false
  private var stopRequested = false
  private var claimed = false
  private var stopping = false

  func setHandler(_ handler: @escaping @Sendable () -> Void) {
    self.lock.lock()
    self.handler = handler
    self.lock.unlock()
  }

  func markCloseSafe() {
    self.lock.lock()
    self.closeSafe = true
    if self.stopRequested && !self.claimed {
      self.stopping = true
      self.handler = nil
    }
    self.lock.unlock()
  }

  func isStopping() -> Bool {
    self.lock.lock()
    defer { self.lock.unlock() }
    return self.stopping
  }

  func requestStop() {
    self.lock.lock()
    self.stopRequested = true
    // A signal or stdout loss can overtake a queued safe-close marker.
    // Only the ordered control stream can authorize release or settlement.
    if self.closeSafe && !self.claimed {
      self.stopping = true
      self.handler = nil
    }
    self.lock.unlock()
  }

  func handleUnexpectedParentEOF() {
    self.lock.lock()
    if self.closeSafe || self.claimed {
      self.lock.unlock()
      return
    }
    self.claimed = true
    let handler = self.handler
    self.handler = nil
    self.lock.unlock()
    handler?()
    self.lock.lock()
    self.stopping = true
    self.lock.unlock()
  }
}
