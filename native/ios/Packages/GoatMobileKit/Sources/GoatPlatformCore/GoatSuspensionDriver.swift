import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Notification names observed by `GoatSuspensionDriver` (defaults to `UIApplication.*Notification` on iOS,
/// injectable in unit tests so scene-based notification delivery is verified deterministically on macOS & iOS).
public struct SuspensionLifecycleNotifications: Sendable {
  public let willResignActive: Notification.Name
  public let didEnterBackground: Notification.Name
  public let willEnterForeground: Notification.Name
  public let didBecomeActive: Notification.Name
  public let powerStateDidChange: Notification.Name

  public init(
    willResignActive: Notification.Name,
    didEnterBackground: Notification.Name,
    willEnterForeground: Notification.Name,
    didBecomeActive: Notification.Name,
    powerStateDidChange: Notification.Name = .NSProcessInfoPowerStateDidChange
  ) {
    self.willResignActive = willResignActive
    self.didEnterBackground = didEnterBackground
    self.willEnterForeground = willEnterForeground
    self.didBecomeActive = didBecomeActive
    self.powerStateDidChange = powerStateDidChange
  }

  #if canImport(UIKit)
  public static let uiKitDefault = SuspensionLifecycleNotifications(
    willResignActive: UIApplication.willResignActiveNotification,
    didEnterBackground: UIApplication.didEnterBackgroundNotification,
    willEnterForeground: UIApplication.willEnterForegroundNotification,
    didBecomeActive: UIApplication.didBecomeActiveNotification,
    powerStateDidChange: .NSProcessInfoPowerStateDidChange
  )
  #else
  public static let platformDefault = SuspensionLifecycleNotifications(
    willResignActive: Notification.Name("si.goat.native.willResignActive"),
    didEnterBackground: Notification.Name("si.goat.native.didEnterBackground"),
    willEnterForeground: Notification.Name("si.goat.native.willEnterForeground"),
    didBecomeActive: Notification.Name("si.goat.native.didBecomeActive"),
    powerStateDidChange: .NSProcessInfoPowerStateDidChange
  )
  #endif
}

/// Consolidated Expo-free lifecycle driver shared between RN (`GoatPlatformCore` / `NativeSuspension`)
/// and standalone native iOS (`apps/mobile-ios` / `SerialSuspensionCoordinator` / `NativeClientHandle`).
///
/// Combines `GoatBackgroundGraceSubscriber` (5s `willResignActive` grace task) and
/// `GoatBackgroundQuiesceModule` (`didEnterBackground` / `willEnterForeground` + 10s/30s quiesce marks +
/// Low Power Mode) with generation-guarded expiration handling and deduplicated scene notifications.
public final class GoatSuspensionDriver: @unchecked Sendable {
  public struct QuiesceMarkEvent: Sendable, Equatable {
    public let markMs: Int
    public let lowPowerMode: Bool

    public init(markMs: Int, lowPowerMode: Bool) {
      self.markMs = markMs
      self.lowPowerMode = lowPowerMode
    }
  }

  public let target: any SuspensionQuiesceTarget
  public let policy: SQLiteSuspensionPolicy
  private let taskRunner: any SuspensionBackgroundTaskRunner
  private let graceScheduler: any SuspensionTimerScheduler
  private let marksScheduler: any SuspensionTimerScheduler
  private let graceEndQueue: DispatchQueue?
  private let marksMs: [Int]
  private let lowPowerProvider: @Sendable () -> Bool
  private let notificationCenter: NotificationCenter
  private let notifications: SuspensionLifecycleNotifications
  private let deduplicateTransitions: Bool
  private let autoObserveOnLaunch: Bool

  private let lock = NSLock()
  private var observedState: SuspensionLifecycleState = .active
  private var graceGeneration: UInt64 = 0
  private var graceTaskID: Int?
  private var graceTimer: (any SuspensionCancellable)?
  private var isBackgrounded = false
  private var marksGeneration: UInt64 = 0
  private var scheduledMarkTimers: [any SuspensionCancellable] = []
  private var notificationObservers: [any NSObjectProtocol] = []
  private var observedNotificationCenter: NotificationCenter?
  private var onQuiesceMark: (@Sendable (_ markMs: Int, _ lowPowerMode: Bool) -> Void)?
  private var onQuiesceMarkEvent: (@Sendable (QuiesceMarkEvent) -> Void)?
  private var onLowPowerModeChanged: (@Sendable (_ lowPowerMode: Bool) -> Void)?

  /// Primary native iOS initializer supporting injectable targets, timers, policy, and scene notifications.
  public init(
    target: any SuspensionQuiesceTarget,
    taskRunner: any SuspensionBackgroundTaskRunner,
    policy: SQLiteSuspensionPolicy = .default,
    graceScheduler: any SuspensionTimerScheduler = DispatchSuspensionTimerScheduler(queue: .main),
    marksScheduler: any SuspensionTimerScheduler = DispatchSuspensionTimerScheduler(
      queue: DispatchQueue(label: "si.goat.native.background-quiesce", qos: .utility)
    ),
    notificationCenter: NotificationCenter = .default,
    notifications: SuspensionLifecycleNotifications? = nil,
    lowPowerProvider: @escaping @Sendable () -> Bool = { ProcessInfo.processInfo.isLowPowerModeEnabled },
    onQuiesceMark: (@Sendable (_ markMs: Int, _ lowPowerMode: Bool) -> Void)? = nil,
    onLowPowerModeChanged: (@Sendable (_ lowPowerMode: Bool) -> Void)? = nil
  ) {
    self.target = target
    self.taskRunner = taskRunner
    self.policy = policy
    self.graceScheduler = graceScheduler
    self.marksScheduler = marksScheduler
    self.graceEndQueue = nil
    self.marksMs = [policy.peerReleaseMarkMs, policy.directCloseMarkMs]
    self.lowPowerProvider = lowPowerProvider
    self.notificationCenter = notificationCenter
    if let notifications {
      self.notifications = notifications
    } else {
      #if canImport(UIKit)
      self.notifications = .uiKitDefault
      #else
      self.notifications = .platformDefault
      #endif
    }
    self.deduplicateTransitions = true
    self.autoObserveOnLaunch = true
    self.onQuiesceMark = onQuiesceMark
    self.onLowPowerModeChanged = onLowPowerModeChanged
  }

  /// Compatibility initializer for `NativeSuspension` + `BackgroundTaskRunner` (`GoatMobileKit` / RN).
  public init(
    suspension: NativeSuspension = .shared,
    tasks: any BackgroundTaskRunner,
    graceQueue: DispatchQueue = .main,
    quiesceQueue: DispatchQueue = DispatchQueue(label: "si.goat.suspension-driver.quiesce", qos: .utility),
    graceDuration: TimeInterval = GoatBackgroundQuiescePolicy.resignGraceSeconds,
    marksMs: [Int] = GoatBackgroundQuiescePolicy.marksMs,
    lowPowerProvider: @escaping @Sendable () -> Bool = { ProcessInfo.processInfo.isLowPowerModeEnabled }
  ) {
    self.target = NativeSuspensionQuiesceAdapter(suspension: suspension)
    self.taskRunner = BridgingBackgroundTaskRunner(tasks)
    self.policy = SQLiteSuspensionPolicy(
      backgroundQuiesceDeadlineMs: 1_500,
      expirationDeadlineMs: 0,
      resignActiveGraceSeconds: graceDuration,
      peerReleaseMarkMs: marksMs.first ?? GoatBackgroundQuiescePolicy.peerReleaseMs,
      directCloseMarkMs: marksMs.dropFirst().first ?? GoatBackgroundQuiescePolicy.directCloseMs,
      disableCheckpointOnClose: true,
      mmapSizeBytes: 0,
      lazyReopenOnForeground: true
    )
    self.graceScheduler = DispatchSuspensionTimerScheduler(queue: graceQueue)
    self.marksScheduler = DispatchSuspensionTimerScheduler(queue: quiesceQueue)
    self.graceEndQueue = graceQueue
    self.marksMs = marksMs
    self.lowPowerProvider = lowPowerProvider
    self.notificationCenter = .default
    #if canImport(UIKit)
    self.notifications = .uiKitDefault
    #else
    self.notifications = .platformDefault
    #endif
    self.deduplicateTransitions = false
    self.autoObserveOnLaunch = false
  }

  deinit {
    stopObservingLifecycle()
  }

  public var hasOpenGraceTask: Bool {
    lock.withLock { graceTaskID != nil }
  }

  /// Registers optional observers for 10s/30s quiesce marks and Low Power Mode changes.
  public func setCallbacks(
    onQuiesceMark: (@Sendable (QuiesceMarkEvent) -> Void)? = nil,
    onLowPowerChange: (@Sendable (Bool) -> Void)? = nil
  ) {
    lock.withLock {
      self.onQuiesceMarkEvent = onQuiesceMark
      self.onLowPowerModeChanged = onLowPowerChange
    }
  }

  /// Call once at launch before any participant opens a SQLite connection.
  public func handleDidFinishLaunching(inBackground: Bool) {
    lock.withLock {
      observedState = inBackground ? .background : .active
    }
    target.launched(inBackground: inBackground)
    if autoObserveOnLaunch {
      startObservingLifecycle()
    }
  }

  /// Triggered by `UIApplication.willResignActiveNotification` (and safely deduplicated if also called via delegate).
  public func handleWillResignActive() {
    let shouldDispatch = lock.withLock { () -> Bool in
      if deduplicateTransitions {
        guard observedState == .active else { return false }
      }
      observedState = .inactive
      return true
    }
    guard shouldDispatch else { return }

    target.willResignActive()

    let generation: UInt64? = lock.withLock {
      guard graceTaskID == nil else { return nil }
      graceGeneration &+= 1
      return graceGeneration
    }
    guard let generation else { return }

    guard let taskID = taskRunner.begin(name: "GOAT connection grace", expiration: { [weak self] in
      self?.handleGraceExpiration(expectedGeneration: generation)
    }) else {
      return
    }

    let timer = graceScheduler.schedule(after: policy.resignActiveGraceSeconds) { [weak self] in
      self?.endGraceTask(expectedGeneration: generation)
    }

    let raced = lock.withLock { () -> Bool in
      guard graceTaskID == nil && (!deduplicateTransitions || observedState != .active) && graceGeneration == generation else {
        return true
      }
      graceTaskID = taskID
      graceTimer = timer
      return false
    }

    if raced {
      timer.cancel()
      finishTask(taskID)
    }
  }

  /// Triggered by `UIApplication.didEnterBackgroundNotification`.
  public func handleDidEnterBackground() {
    let shouldDispatch = lock.withLock { () -> Bool in
      if deduplicateTransitions {
        guard observedState != .background else { return false }
      }
      observedState = .background
      return true
    }
    guard shouldDispatch else { return }

    target.didEnterBackground(tasks: taskRunner, deadlineMs: policy.backgroundQuiesceDeadlineMs)
    scheduleQuiesceMarks()
  }

  /// Triggered by `UIApplication.willEnterForegroundNotification`.
  public func handleWillEnterForeground() {
    let shouldDispatch = lock.withLock { () -> Bool in
      if deduplicateTransitions {
        guard observedState == .background else { return false }
      }
      observedState = .inactive
      return true
    }
    guard shouldDispatch else { return }

    cancelQuiesceMarks()
    target.willEnterForeground()
  }

  /// Triggered by `UIApplication.didBecomeActiveNotification` (and safely deduplicated if also called via delegate).
  public func handleDidBecomeActive() {
    let shouldDispatch = lock.withLock { () -> Bool in
      if deduplicateTransitions {
        guard observedState != .active else { return false }
      }
      observedState = .active
      return true
    }
    guard shouldDispatch else { return }

    cancelQuiesceMarks()
    target.didBecomeActive()
    endGraceTask()
  }

  /// Explicit expiration hook (used by the grace task expiration handler and unit tests).
  public func handleGraceTaskExpired() {
    let currentGeneration = lock.withLock { graceGeneration }
    handleGraceExpiration(expectedGeneration: currentGeneration)
  }

  /// Dispatches a Low Power Mode notification to any registered listener.
  public func handleLowPowerModeChanged() {
    let enabled = lowPowerProvider()
    let callback = lock.withLock { onLowPowerModeChanged }
    callback?(enabled)
  }

  /// Registers `NotificationCenter` observers for all 4 app lifecycle phases plus Low Power Mode.
  public func startObservingLifecycle(notificationCenter overrideCenter: NotificationCenter? = nil) {
    let center = overrideCenter ?? notificationCenter
    let alreadyRegistered = lock.withLock { !notificationObservers.isEmpty }
    guard !alreadyRegistered else { return }

    let newObservers: [any NSObjectProtocol] = [
      center.addObserver(forName: notifications.willResignActive, object: nil, queue: nil) { [weak self] _ in
        self?.handleWillResignActive()
      },
      center.addObserver(forName: notifications.didEnterBackground, object: nil, queue: nil) { [weak self] _ in
        self?.handleDidEnterBackground()
      },
      center.addObserver(forName: notifications.willEnterForeground, object: nil, queue: nil) { [weak self] _ in
        self?.handleWillEnterForeground()
      },
      center.addObserver(forName: notifications.didBecomeActive, object: nil, queue: nil) { [weak self] _ in
        self?.handleDidBecomeActive()
      },
      center.addObserver(forName: notifications.powerStateDidChange, object: nil, queue: nil) { [weak self] _ in
        self?.handleLowPowerModeChanged()
      },
    ]

    let discard = lock.withLock { () -> [any NSObjectProtocol] in
      guard notificationObservers.isEmpty else {
        return newObservers
      }
      notificationObservers = newObservers
      observedNotificationCenter = center
      return []
    }
    for observer in discard {
      center.removeObserver(observer)
    }
  }

  /// Removes lifecycle observers and cancels pending timers.
  public func stopObservingLifecycle() {
    let (observers, center) = lock.withLock { () -> ([any NSObjectProtocol], NotificationCenter) in
      let current = notificationObservers
      let registeredCenter = observedNotificationCenter ?? notificationCenter
      notificationObservers.removeAll()
      observedNotificationCenter = nil
      return (current, registeredCenter)
    }
    for observer in observers {
      center.removeObserver(observer)
    }
    cancelQuiesceMarks()
    endGraceTask()
  }

  /// Alias preserved for `GoatMobileKit` callers.
  public func stop() {
    stopObservingLifecycle()
  }

  private func finishTask(_ taskID: Int) {
    if let graceEndQueue {
      graceEndQueue.async { [taskRunner] in
        taskRunner.end(taskID)
      }
    } else {
      taskRunner.end(taskID)
    }
  }

  private func handleGraceExpiration(expectedGeneration: UInt64) {
    let (taskID, timer) = lock.withLock { () -> (Int?, (any SuspensionCancellable)?) in
      guard graceGeneration == expectedGeneration, let currentTask = graceTaskID else {
        return (nil, nil)
      }
      let currentTimer = graceTimer
      graceGeneration &+= 1
      graceTaskID = nil
      graceTimer = nil
      return (currentTask, currentTimer)
    }
    guard let taskID else { return }
    timer?.cancel()
    target.backgroundTimeExpiring()
    finishTask(taskID)
  }

  private func endGraceTask(expectedGeneration: UInt64? = nil) {
    let (taskID, timer) = lock.withLock { () -> (Int?, (any SuspensionCancellable)?) in
      if let expectedGeneration, graceGeneration != expectedGeneration {
        return (nil, nil)
      }
      let currentTask = graceTaskID
      let currentTimer = graceTimer
      graceGeneration &+= 1
      graceTaskID = nil
      graceTimer = nil
      return (currentTask, currentTimer)
    }
    timer?.cancel()
    if let taskID {
      finishTask(taskID)
    }
  }

  private func scheduleQuiesceMarks() {
    let currentGeneration: UInt64? = lock.withLock {
      guard !isBackgrounded else { return nil }
      isBackgrounded = true
      marksGeneration &+= 1
      return marksGeneration
    }
    guard let generation = currentGeneration else { return }

    var handles: [any SuspensionCancellable] = []
    for markMs in marksMs {
      let handle = marksScheduler.schedule(after: TimeInterval(markMs) / 1_000.0) { [weak self] in
        guard let self else { return }
        let (stillValid, rawCallback, eventCallback) = self.lock.withLock {
          (
            self.isBackgrounded && self.marksGeneration == generation,
            self.onQuiesceMark,
            self.onQuiesceMarkEvent
          )
        }
        guard stillValid else { return }
        let lowPower = self.lowPowerProvider()
        rawCallback?(markMs, lowPower)
        eventCallback?(QuiesceMarkEvent(markMs: markMs, lowPowerMode: lowPower))
      }
      handles.append(handle)
    }

    let shouldCancel = lock.withLock { () -> Bool in
      guard isBackgrounded && marksGeneration == generation else {
        return true
      }
      scheduledMarkTimers.append(contentsOf: handles)
      return false
    }
    if shouldCancel {
      for handle in handles {
        handle.cancel()
      }
    }
  }

  private func cancelQuiesceMarks() {
    let timers = lock.withLock { () -> [any SuspensionCancellable] in
      isBackgrounded = false
      marksGeneration &+= 1
      let current = scheduledMarkTimers
      scheduledMarkTimers.removeAll()
      return current
    }
    for timer in timers {
      timer.cancel()
    }
  }
}

#if canImport(UIKit)
public extension GoatSuspensionDriver {
  /// Process-wide driver backed by `NativeSuspension.shared` and `UIKitBackgroundTasks.shared`.
  static let shared = GoatSuspensionDriver(
    suspension: .shared,
    tasks: UIKitBackgroundTasks.shared
  )

  /// Subscribes to `UIApplication` lifecycle notifications and Low Power Mode changes and records
  /// initial launch state. Safe to call multiple times (idempotent).
  @MainActor
  func startObservingApplication(
    _ application: UIApplication? = nil,
    notificationCenter: NotificationCenter = .default
  ) {
    let app = application ?? UIApplication.shared
    handleDidFinishLaunching(inBackground: app.applicationState == .background)
    startObservingLifecycle(notificationCenter: notificationCenter)
  }
}
#endif
