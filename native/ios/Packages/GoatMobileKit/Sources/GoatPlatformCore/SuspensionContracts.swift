import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Shared background quiesce marks aligned with Android's BackgroundQuiesce policy:
/// 10s peer release, 30s direct socket close.
public enum GoatBackgroundQuiescePolicy {
  public static let peerReleaseMs = 10_000
  public static let directCloseMs = 30_000
  public static let marksMs: [Int] = [peerReleaseMs, directCloseMs]
  /// Grace window after willResignActive so connections flush cleanly without risking 0xdead10cc.
  public static let resignGraceSeconds: TimeInterval = 5.0
}

/// SQLite `0xdead10cc` hardening contract shared between `GoatSuspensionDriver` and Rust `ConversationCache`.
public struct SQLiteSuspensionPolicy: Sendable, Equatable {
  /// Bounded quiesce-and-close deadline during `didEnterBackground` (milliseconds).
  public let backgroundQuiesceDeadlineMs: Int
  /// Immediate close deadline when iOS invokes the background task expiration handler (milliseconds).
  public let expirationDeadlineMs: Int
  /// Connection grace duration started at `willResignActive` (seconds).
  public let resignActiveGraceSeconds: TimeInterval
  /// Background quiesce marks mirrored with Android (`10s` peer release, `30s` direct close).
  public let peerReleaseMarkMs: Int
  public let directCloseMarkMs: Int
  /// SQLite pragmas/flags required to prevent WAL lock retention and mmap pages across iOS suspension:
  /// `NO_CKPT_ON_CLOSE=1` and `PRAGMA mmap_size = 0`.
  public let disableCheckpointOnClose: Bool
  public let mmapSizeBytes: Int
  /// Connections reopen lazily on first access after returning to foreground rather than eagerly on resume.
  public let lazyReopenOnForeground: Bool

  public static let `default` = SQLiteSuspensionPolicy(
    backgroundQuiesceDeadlineMs: 1_500,
    expirationDeadlineMs: 0,
    resignActiveGraceSeconds: GoatBackgroundQuiescePolicy.resignGraceSeconds,
    peerReleaseMarkMs: GoatBackgroundQuiescePolicy.peerReleaseMs,
    directCloseMarkMs: GoatBackgroundQuiescePolicy.directCloseMs,
    disableCheckpointOnClose: true,
    mmapSizeBytes: 0,
    lazyReopenOnForeground: true
  )

  public init(
    backgroundQuiesceDeadlineMs: Int,
    expirationDeadlineMs: Int,
    resignActiveGraceSeconds: TimeInterval,
    peerReleaseMarkMs: Int,
    directCloseMarkMs: Int,
    disableCheckpointOnClose: Bool,
    mmapSizeBytes: Int,
    lazyReopenOnForeground: Bool
  ) {
    self.backgroundQuiesceDeadlineMs = backgroundQuiesceDeadlineMs
    self.expirationDeadlineMs = expirationDeadlineMs
    self.resignActiveGraceSeconds = resignActiveGraceSeconds
    self.peerReleaseMarkMs = peerReleaseMarkMs
    self.directCloseMarkMs = directCloseMarkMs
    self.disableCheckpointOnClose = disableCheckpointOnClose
    self.mmapSizeBytes = mmapSizeBytes
    self.lazyReopenOnForeground = lazyReopenOnForeground
  }
}

/// Lifecycle states reported to suspension targets.
public enum SuspensionLifecycleState: Sendable, Equatable {
  case active
  case inactive
  case background
}

/// Begins and ends OS background tasks covering SQLite quiesce-and-close and connection grace.
public protocol SuspensionBackgroundTaskRunner: AnyObject, Sendable {
  func begin(name: String, expiration: @escaping @Sendable () -> Void) -> Int?
  func end(_ taskID: Int)
}

/// Cancellable handle returned by `SuspensionTimerScheduler`.
public protocol SuspensionCancellable: AnyObject, Sendable {
  func cancel()
}

/// Injectable timer scheduler so 5s grace and 10s/30s quiesce marks are tested deterministically without sleeping.
public protocol SuspensionTimerScheduler: AnyObject, Sendable {
  func schedule(after delaySeconds: TimeInterval, execute: @escaping @Sendable () -> Void) -> any SuspensionCancellable
}

/// Default `DispatchQueue`-backed timer scheduler.
public final class DispatchSuspensionTimerScheduler: SuspensionTimerScheduler, @unchecked Sendable {
  private final class WorkItemHandle: SuspensionCancellable, @unchecked Sendable {
    private let item: DispatchWorkItem
    init(_ item: DispatchWorkItem) { self.item = item }
    func cancel() { item.cancel() }
  }

  private let queue: DispatchQueue

  public init(queue: DispatchQueue) {
    self.queue = queue
  }

  public func schedule(after delaySeconds: TimeInterval, execute: @escaping @Sendable () -> Void) -> any SuspensionCancellable {
    let item = DispatchWorkItem(block: execute)
    let clampedMs = max(0, Int((delaySeconds * 1_000).rounded()))
    queue.asyncAfter(deadline: .now() + .milliseconds(clampedMs), execute: item)
    return WorkItemHandle(item)
  }
}

/// Protocol seam binding `GoatSuspensionDriver` to `NativeSuspension.shared` (M2-A) or Rust `NativeClientHandle` (M1-INT).
public protocol SuspensionQuiesceTarget: AnyObject, Sendable {
  var currentState: SuspensionLifecycleState { get }
  var isQuiescent: Bool { get }
  var openConnectionCount: Int { get }
  func launched(inBackground: Bool)
  func willResignActive()
  func didEnterBackground(tasks: any SuspensionBackgroundTaskRunner, deadlineMs: Int)
  func backgroundTimeExpiring()
  func willEnterForeground()
  func didBecomeActive()
}

/// Individual resource (e.g. Rust `NativeClientHandle` dual-SQLite pool) coordinated by `SerialSuspensionCoordinator`.
public protocol SuspensionQuiesceParticipant: AnyObject, Sendable {
  /// `willResignActive`: pause new writes and refuse optional work (`will_resign_active`).
  func pauseWrites()
  /// `didEnterBackground` / expiration: quiesce and close all SQLite file handles for `generation` within `deadlineMs`.
  /// Passing `deadlineMs == 0` forces immediate close on expiration.
  func quiesceAndClose(generation: UInt64, deadlineMs: Int)
  /// Concurrency-safe immediate interrupt called off the serial lifecycle queue when iOS background time expires
  /// during an in-flight bounded drain.
  func interruptActiveDrain(generation: UInt64)
  /// `willEnterForeground`: mark foreground transition; connections reopen lazily on demand.
  func willEnterForeground()
  /// `didBecomeActive`: resume normal write admission (lazy reopen).
  func didBecomeActive()
  /// Current count of open SQLite/file handles held by this participant (`0` required for iOS suspension).
  var openConnectionCount: Int { get }
}

public extension SuspensionQuiesceParticipant {
  func interruptActiveDrain(generation: UInt64) {
    quiesceAndClose(generation: generation, deadlineMs: 0)
  }
}

/// Adapter exposing any `BackgroundTaskRunner` as a `SuspensionBackgroundTaskRunner` and vice versa.
public final class BridgingBackgroundTaskRunner: BackgroundTaskRunner, SuspensionBackgroundTaskRunner, @unchecked Sendable {
  private let beginFn: @Sendable (String, @escaping @Sendable () -> Void) -> Int?
  private let endFn: @Sendable (Int) -> Void

  public init(_ runner: any BackgroundTaskRunner) {
    self.beginFn = { name, expiration in runner.begin(name: name, expiration: expiration) }
    self.endFn = { id in runner.end(id) }
  }

  public init(_ runner: any SuspensionBackgroundTaskRunner) {
    self.beginFn = { name, expiration in runner.begin(name: name, expiration: expiration) }
    self.endFn = { id in runner.end(id) }
  }

  public func begin(name: String, expiration: @escaping @Sendable () -> Void) -> Int? {
    beginFn(name, expiration)
  }

  public func end(_ task: Int) {
    endFn(task)
  }
}

#if canImport(UIKit)
/// `UIApplication` background task runner for `NativeSuspension` and `GoatSuspensionDriver`.
public final class UIKitBackgroundTasks: BackgroundTaskRunner, SuspensionBackgroundTaskRunner, @unchecked Sendable {
  public static let shared = UIKitBackgroundTasks()

  public init() {}

  public func begin(name: String, expiration: @escaping @Sendable () -> Void) -> Int? {
    let start: @Sendable () -> Int? = {
      MainActor.assumeIsolated {
        let task = UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: expiration)
        return task == .invalid ? nil : task.rawValue
      }
    }
    if Thread.isMainThread {
      return start()
    }
    return DispatchQueue.main.sync(execute: start)
  }

  public func end(_ task: Int) {
    let finish: @Sendable () -> Void = {
      MainActor.assumeIsolated {
        UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: task))
      }
    }
    if Thread.isMainThread {
      finish()
    } else {
      DispatchQueue.main.async(execute: finish)
    }
  }
}

/// Alias preserved for `apps/mobile-ios` callers referencing `UIKitSuspensionBackgroundTaskRunner`.
public typealias UIKitSuspensionBackgroundTaskRunner = UIKitBackgroundTasks
#endif
