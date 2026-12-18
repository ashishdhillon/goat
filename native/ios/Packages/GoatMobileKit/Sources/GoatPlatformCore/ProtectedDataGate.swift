import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Abstraction over iOS protected-data readiness (`UIApplication.shared.isProtectedDataAvailable`
/// and `protectedDataDidBecomeAvailableNotification`) so startup Keychain gates are deterministically testable.
public protocol ProtectedDataAvailabilityProvider: AnyObject, Sendable {
  /// Returns whether Keychain items protected with `kSecAttrAccessibleWhenUnlocked` are currently readable.
  var isProtectedDataAvailable: Bool { get }

  /// Registers an observer invoked when protected data becomes available (or when the application becomes active).
  /// Returns an opaque token that removes the observer when deallocated.
  @discardableResult
  func observeAvailability(_ handler: @escaping @Sendable () -> Void) -> AnyObject
}

private final class ClosureProtectedDataProvider: ProtectedDataAvailabilityProvider, @unchecked Sendable {
  private let isAvailableClosure: @Sendable () -> Bool
  private let lock = NSLock()
  private var handlers: [UUID: @Sendable () -> Void] = [:]

  private final class Token: @unchecked Sendable {
    let onCancel: () -> Void
    init(_ onCancel: @escaping () -> Void) { self.onCancel = onCancel }
    deinit { onCancel() }
  }

  init(isAvailable: @escaping @Sendable () -> Bool) {
    self.isAvailableClosure = isAvailable
  }

  var isProtectedDataAvailable: Bool {
    isAvailableClosure()
  }

  @discardableResult
  func observeAvailability(_ handler: @escaping @Sendable () -> Void) -> AnyObject {
    let id = UUID()
    lock.withLock { handlers[id] = handler }
    return Token { [weak self] in
      self?.lock.withLock { _ = self?.handlers.removeValue(forKey: id) }
    }
  }

  func notify() {
    let list = lock.withLock { Array(handlers.values) }
    for handler in list {
      handler()
    }
  }
}

#if canImport(UIKit)
/// Production UIKit provider wired to `UIApplication.shared.isProtectedDataAvailable`,
/// `protectedDataDidBecomeAvailableNotification`, and `didBecomeActiveNotification`.
public final class UIKitProtectedDataAvailabilityProvider: ProtectedDataAvailabilityProvider, @unchecked Sendable {
  private final class ObservationToken: @unchecked Sendable {
    private let center: NotificationCenter
    private let lock = NSLock()
    private var observers: [any NSObjectProtocol]

    init(center: NotificationCenter, observers: [any NSObjectProtocol]) {
      self.center = center
      self.observers = observers
    }

    deinit {
      invalidate()
    }

    func invalidate() {
      let current = lock.withLock { () -> [any NSObjectProtocol] in
        let copy = observers
        observers.removeAll()
        return copy
      }
      for observer in current {
        center.removeObserver(observer)
      }
    }
  }

  public static let shared = UIKitProtectedDataAvailabilityProvider()

  public init() {}

  public var isProtectedDataAvailable: Bool {
    if Thread.isMainThread {
      return MainActor.assumeIsolated {
        UIApplication.shared.applicationState == .active
          || UIApplication.shared.isProtectedDataAvailable
      }
    }
    return DispatchQueue.main.sync {
      MainActor.assumeIsolated {
        UIApplication.shared.applicationState == .active
          || UIApplication.shared.isProtectedDataAvailable
      }
    }
  }

  @discardableResult
  public func observeAvailability(_ handler: @escaping @Sendable () -> Void) -> AnyObject {
    let center = NotificationCenter.default
    let protectedObs = center.addObserver(
      forName: UIApplication.protectedDataDidBecomeAvailableNotification,
      object: nil,
      queue: nil
    ) { _ in
      handler()
    }
    let activeObs = center.addObserver(
      forName: UIApplication.didBecomeActiveNotification,
      object: nil,
      queue: nil
    ) { _ in
      handler()
    }
    return ObservationToken(center: center, observers: [protectedObs, activeObs])
  }
}
#endif

/// Consolidated protected-data readiness gate shared between RN (`GoatPlatformCore`) and standalone
/// native iOS (`apps/mobile-ios`). Supports both callback waiters (`whenProtectedDataAvailable`)
/// and cancellation-safe Swift concurrency (`waitUntilAvailable()`).
public final class ProtectedDataGate: @unchecked Sendable {
  private let provider: any ProtectedDataAvailabilityProvider
  private let closureProvider: ClosureProtectedDataProvider?
  private let deliveryQueue: DispatchQueue
  private let lock = NSLock()
  private var hasBecomeAvailable: Bool = false
  private var observationToken: AnyObject?
  private var asyncWaiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
  private var callbackWaiters: [@Sendable () -> Void] = []
  private var cancelledBeforeRegistration: Set<UUID> = []
  #if canImport(UIKit)
  private var uiKitObservers: [any NSObjectProtocol] = []
  private var observedNotificationCenter: NotificationCenter?
  private var observingUIKit = false
  #endif

  /// Provider-backed initializer (used by `apps/mobile-ios` and cutover tests).
  public init(
    provider: any ProtectedDataAvailabilityProvider,
    deliveryQueue: DispatchQueue = .main
  ) {
    self.provider = provider
    self.closureProvider = nil
    self.deliveryQueue = deliveryQueue
    if provider.isProtectedDataAvailable {
      self.hasBecomeAvailable = true
    }
  }

  /// Closure-backed initializer (preserved for `GoatMobileKit` / RN callers).
  public init(
    isAvailable: @escaping @Sendable () -> Bool,
    deliveryQueue: DispatchQueue = .main
  ) {
    let adapter = ClosureProtectedDataProvider(isAvailable: isAvailable)
    self.provider = adapter
    self.closureProvider = adapter
    self.deliveryQueue = deliveryQueue
    if isAvailable() {
      self.hasBecomeAvailable = true
    }
  }

  #if canImport(UIKit)
  public convenience init() {
    self.init(provider: UIKitProtectedDataAvailabilityProvider.shared)
  }
  #endif

  deinit {
    stopObserving()
  }

  /// Live protected-data status (compatibility property matching `GoatMobileKit`).
  public var isProtectedDataAvailable: Bool {
    provider.isProtectedDataAvailable
  }

  /// Synchronously reports whether protected data is known to be available for this launch.
  public var isAvailableNow: Bool {
    let cached = lock.withLock { hasBecomeAvailable }
    if cached { return true }
    if provider.isProtectedDataAvailable {
      markAvailable()
      return true
    }
    return false
  }

  /// Live, uncached query to the underlying protected-data availability provider.
  public var isCurrentlyUnlockedNow: Bool {
    provider.isProtectedDataAvailable
  }

  /// Callback-style waiter (preserved for `GoatMobileKit` / RN).
  public func whenProtectedDataAvailable(_ action: @escaping @Sendable () -> Void) {
    if provider.isProtectedDataAvailable {
      action()
      return
    }
    lock.lock()
    if provider.isProtectedDataAvailable {
      lock.unlock()
      action()
      return
    }
    callbackWaiters.append(action)
    lock.unlock()
  }

  /// Flushes all pending callback and async waiters if protected data is now available.
  public func notifyProtectedDataAvailable() {
    guard provider.isProtectedDataAvailable else { return }
    closureProvider?.notify()
    let (pendingCallbacks, pendingAsync) = lock.withLock {
      () -> ([@Sendable () -> Void], [CheckedContinuation<Void, any Error>]) in
      hasBecomeAvailable = true
      observationToken = nil
      cancelledBeforeRegistration.removeAll()
      let cbs = callbackWaiters
      callbackWaiters.removeAll()
      let conts = Array(asyncWaiters.values)
      asyncWaiters.removeAll()
      return (cbs, conts)
    }
    for continuation in pendingAsync {
      continuation.resume()
    }
    guard !pendingCallbacks.isEmpty else { return }
    deliveryQueue.async {
      for waiter in pendingCallbacks {
        waiter()
      }
    }
  }

  /// Suspends until protected data is available (or returns immediately if already available).
  public func waitUntilAvailable() async throws {
    if isAvailableNow {
      return
    }
    try Task.checkCancellation()

    let waiterID = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        enum RegistrationAction {
          case resumeImmediately
          case failCancelled
          case wait(installObserver: Bool)
        }

        let action: RegistrationAction = lock.withLock {
          if hasBecomeAvailable {
            cancelledBeforeRegistration.remove(waiterID)
            return .resumeImmediately
          }
          if cancelledBeforeRegistration.remove(waiterID) != nil || Task.isCancelled {
            return .failCancelled
          }
          asyncWaiters[waiterID] = continuation
          let needsObserver = (observationToken == nil)
          return .wait(installObserver: needsObserver)
        }

        switch action {
        case .resumeImmediately:
          continuation.resume()
        case .failCancelled:
          continuation.resume(throwing: CancellationError())
        case .wait(let installObserver):
          if installObserver {
            let token = provider.observeAvailability { [weak self] in
              self?.markAvailable()
            }
            lock.withLock {
              if !hasBecomeAvailable && !asyncWaiters.isEmpty && observationToken == nil {
                observationToken = token
              }
            }
          }
          if provider.isProtectedDataAvailable {
            markAvailable()
          }
        }
      }
    } onCancel: { [weak self] in
      self?.cancelWaiter(id: waiterID)
    }
  }

  /// Explicit hook for providers/tests to mark readiness and resume all waiters.
  public func markAvailable() {
    let (toResume, pendingCallbacks) = lock.withLock {
      () -> ([CheckedContinuation<Void, any Error>], [@Sendable () -> Void]) in
      guard !hasBecomeAvailable || !asyncWaiters.isEmpty || !callbackWaiters.isEmpty else {
        return ([], [])
      }
      hasBecomeAvailable = true
      observationToken = nil
      cancelledBeforeRegistration.removeAll()
      let conts = Array(asyncWaiters.values)
      asyncWaiters.removeAll()
      let cbs = callbackWaiters
      callbackWaiters.removeAll()
      return (conts, cbs)
    }
    for continuation in toResume {
      continuation.resume()
    }
    if !pendingCallbacks.isEmpty {
      deliveryQueue.async {
        for waiter in pendingCallbacks {
          waiter()
        }
      }
    }
  }

  public func stopObserving() {
    #if canImport(UIKit)
    let (existing, center) = lock.withLock { () -> ([any NSObjectProtocol], NotificationCenter) in
      let obs = uiKitObservers
      let nc = observedNotificationCenter ?? .default
      uiKitObservers.removeAll()
      observedNotificationCenter = nil
      observingUIKit = false
      observationToken = nil
      return (obs, nc)
    }
    for observer in existing {
      center.removeObserver(observer)
    }
    #else
    lock.withLock {
      observationToken = nil
    }
    #endif
  }

  private func cancelWaiter(id: UUID) {
    let continuation = lock.withLock { () -> CheckedContinuation<Void, any Error>? in
      if let removed = asyncWaiters.removeValue(forKey: id) {
        if asyncWaiters.isEmpty {
          observationToken = nil
        }
        return removed
      }
      if !hasBecomeAvailable {
        cancelledBeforeRegistration.insert(id)
      }
      return nil
    }
    continuation?.resume(throwing: CancellationError())
  }
}

#if canImport(UIKit)
private final class ProtectedDataAvailabilityState: @unchecked Sendable {
  private let lock = NSLock()
  private var available: Bool

  init(initial: Bool) { self.available = initial }
  func get() -> Bool { lock.withLock { available } }
  func set(_ value: Bool) { lock.withLock { available = value } }
}

public extension ProtectedDataGate {
  /// App-wide gate backed by `UIApplication.shared.isProtectedDataAvailable` without blocking background threads.
  @MainActor
  static func makeApplicationGate(
    application: UIApplication? = nil,
    notificationCenter: NotificationCenter = .default
  ) -> ProtectedDataGate {
    let app = application ?? UIApplication.shared
    let state = ProtectedDataAvailabilityState(initial: app.isProtectedDataAvailable)
    let gate = ProtectedDataGate(isAvailable: { state.get() }, deliveryQueue: .main)
    gate.startObservingUIKit(application: app, state: state, notificationCenter: notificationCenter)
    return gate
  }

  @MainActor
  private func startObservingUIKit(
    application: UIApplication,
    state: ProtectedDataAvailabilityState,
    notificationCenter: NotificationCenter
  ) {
    let alreadyObserving = lock.withLock { () -> Bool in
      if observingUIKit { return true }
      observingUIKit = true
      return false
    }
    guard !alreadyObserving else { return }

    let didBecomeAvailable = notificationCenter.addObserver(
      forName: UIApplication.protectedDataDidBecomeAvailableNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      state.set(true)
      self?.notifyProtectedDataAvailable()
    }
    let willBecomeUnavailable = notificationCenter.addObserver(
      forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
      object: nil,
      queue: .main
    ) { _ in
      state.set(false)
    }
    let didBecomeActive = notificationCenter.addObserver(
      forName: UIApplication.didBecomeActiveNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      let current = MainActor.assumeIsolated { application.isProtectedDataAvailable }
      state.set(current)
      if current {
        self?.notifyProtectedDataAvailable()
      }
    }

    let registered: [any NSObjectProtocol] = [didBecomeAvailable, willBecomeUnavailable, didBecomeActive]
    let discard = lock.withLock { () -> Bool in
      guard observingUIKit else { return true }
      uiKitObservers = registered
      observedNotificationCenter = notificationCenter
      return false
    }
    if discard {
      for observer in registered {
        notificationCenter.removeObserver(observer)
      }
    }
    state.set(application.isProtectedDataAvailable)
    notifyProtectedDataAvailable()
  }
}
#endif
