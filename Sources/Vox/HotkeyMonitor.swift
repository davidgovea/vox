import ApplicationServices
import Carbon
import Foundation

public struct HotkeyStateMachine: Sendable {
    public enum Action: Equatable, Sendable {
        case scheduleHold(delayMs: Int)
        case cancelPendingHold
        case startRecording(sticky: Bool)
        case endRecording
        case cancelRecording
        case repairLast
        case submitKey
        case userTyping
    }

    public static let leftOptionKeyCode: Int64 = 58
    public static let rightOptionKeyCode: Int64 = 61
    public static let rightControlKeyCode: Int64 = 62
    public static let escapeKeyCode: Int64 = 53
    public static let returnKeyCode: Int64 = Int64(kVK_Return)
    public static let keypadEnterKeyCode: Int64 = Int64(kVK_ANSI_KeypadEnter)
    public static let cKeyCode: Int64 = Int64(kVK_ANSI_C)

    /// Max duration of a single tap that can initiate a double-tap (matches Vox's 0.25s min clip cutoff).
    public static let shortTapMaxSeconds: TimeInterval = 0.24

    public var config: VoxConfig.HotkeyConfig
    public private(set) var optionDown = false
    public private(set) var activeRecording = false
    public private(set) var stickyRecording = false
    private var chordCancelled = false
    private var optionDownTime: TimeInterval?
    private var lastShortTapEndTime: TimeInterval?

    public init(config: VoxConfig.HotkeyConfig) {
        self.config = config
    }

    public mutating func handleKeyDown(
        keyCode: Int64,
        flags: CGEventFlags,
        now: TimeInterval,
        isSynthetic: Bool = false
    ) -> [Action] {
        if isSynthetic {
            return []
        }

        if activeRecording && keyCode == Self.escapeKeyCode {
            activeRecording = false
            stickyRecording = false
            chordCancelled = true
            lastShortTapEndTime = nil
            return [.cancelPendingHold, .cancelRecording]
        }

        if optionDown && !activeRecording {
            // User pressed Option+<other key> (e.g. Option+Backspace); don't trigger dictation.
            chordCancelled = true
            lastShortTapEndTime = nil
            return [.cancelPendingHold]
        }

        if !activeRecording && !optionDown {
            lastShortTapEndTime = nil
            let isReturn = (keyCode == Self.returnKeyCode || keyCode == Self.keypadEnterKeyCode)
            let isSubmitReturn = isReturn && flags.intersection([.maskShift, .maskAlternate, .maskControl]).isEmpty
            let isCtrlC = (keyCode == Self.cKeyCode) &&
                flags.contains(.maskControl) &&
                flags.intersection([.maskCommand, .maskAlternate, .maskShift]).isEmpty
            if isSubmitReturn || isCtrlC {
                return [.submitKey, .userTyping]
            }
            return [.userTyping]
        }

        return []
    }

    public mutating func handleFlagsChanged(
        keyCode: Int64,
        flags: CGEventFlags,
        now: TimeInterval
    ) -> [Action] {
        // Hold Option + Tap Right Control => Repair last dictation with larger model.
        if optionDown && keyCode == Self.rightControlKeyCode && flags.contains(.maskControl) {
            let unwanted = flags.intersection([.maskCommand, .maskShift])
            if unwanted.isEmpty {
                var actions: [Action] = [.cancelPendingHold]
                if activeRecording {
                    activeRecording = false
                    stickyRecording = false
                    actions.append(.cancelRecording)
                }
                chordCancelled = true
                lastShortTapEndTime = nil
                actions.append(.repairLast)
                return actions
            }
        }

        let isWatchedKey: Bool
        switch config.key {
        case .rightOption:
            isWatchedKey = (keyCode == Self.rightOptionKeyCode)
        case .leftOption:
            isWatchedKey = (keyCode == Self.leftOptionKeyCode)
        case .eitherOption:
            isWatchedKey = (keyCode == Self.leftOptionKeyCode || keyCode == Self.rightOptionKeyCode)
        }

        let optionPressed = flags.contains(.maskAlternate)
        let otherModifiers: CGEventFlags = [.maskCommand, .maskControl, .maskShift]
        let hasOtherModifier = !flags.intersection(otherModifiers).isEmpty

        if optionPressed && isWatchedKey && !hasOtherModifier && !optionDown {
            if stickyRecording {
                // Tap Option again to finish sticky dictation.
                optionDown = true
                optionDownTime = now
                stickyRecording = false
                activeRecording = false
                chordCancelled = true
                lastShortTapEndTime = nil
                return [.cancelPendingHold, .endRecording]
            }

            if config.isDoubleTapStickyEnabled,
               let lastEnd = lastShortTapEndTime,
               (now - lastEnd) <= Double(config.effectiveDoubleTapWindowMs) / 1000.0 {
                optionDown = true
                optionDownTime = now
                chordCancelled = false
                stickyRecording = true
                activeRecording = true
                lastShortTapEndTime = nil
                return [.cancelPendingHold, .startRecording(sticky: true)]
            }

            optionDown = true
            optionDownTime = now
            chordCancelled = false
            activeRecording = false
            return [.scheduleHold(delayMs: max(40, config.holdThresholdMs))]
        }

        if !optionPressed && optionDown {
            optionDown = false
            let pressDuration = optionDownTime.map { now - $0 } ?? 1.0
            optionDownTime = nil

            if stickyRecording {
                chordCancelled = false
                return [.cancelPendingHold]
            }

            var actions: [Action] = [.cancelPendingHold]
            if activeRecording {
                activeRecording = false
                if !chordCancelled && pressDuration <= Self.shortTapMaxSeconds {
                    lastShortTapEndTime = now
                    actions.append(.cancelRecording)
                } else {
                    lastShortTapEndTime = nil
                    actions.append(.endRecording)
                }
            } else if !chordCancelled && pressDuration <= Self.shortTapMaxSeconds {
                lastShortTapEndTime = now
            } else {
                lastShortTapEndTime = nil
            }
            chordCancelled = false
            return actions
        }

        if hasOtherModifier && optionDown && !activeRecording {
            chordCancelled = true
            lastShortTapEndTime = nil
            return [.cancelPendingHold]
        }

        return []
    }

    public mutating func handleHoldTimerFired() -> [Action] {
        guard optionDown && !chordCancelled && !activeRecording else {
            return []
        }
        activeRecording = true
        return [.startRecording(sticky: false)]
    }
}

public final class HotkeyMonitor: @unchecked Sendable {
    public var onHoldStart: (@Sendable (_ sticky: Bool) -> Void)?
    public var onHoldEnd: (@Sendable () -> Void)?
    public var onCancel: (@Sendable () -> Void)?
    public var onRepairLast: (@Sendable () -> Void)?
    public var onSubmitKey: (@Sendable () -> Void)?
    public var onUserTyping: (@Sendable () -> Void)?

    private var machine: HotkeyStateMachine
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    private let stateQueue = DispatchQueue(label: "dev.vox.hotkey")
    private var pendingHoldWork: DispatchWorkItem?

    public init(config: VoxConfig.HotkeyConfig) {
        self.machine = HotkeyStateMachine(config: config)
    }

    public func updateConfig(_ config: VoxConfig.HotkeyConfig) {
        stateQueue.async {
            self.machine.config = config
        }
    }

    public func start() -> Bool {
        let mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.keyDown.rawValue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { proxy, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(refcon).takeUnretainedValue()
                monitor.handle(proxy: proxy, type: type, event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: refcon
        )
        let tapCreated = tap != nil
        VoxLog.info("HotkeyMonitor.start: AXIsProcessTrusted=\(AXIsProcessTrusted()) CGPreflightListen=\(CGPreflightListenEventAccess()) tapCreated=\(tapCreated)")
        guard let tap else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.eventTap = tap
        self.runLoopSource = source
        return true
    }

    public func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
    }

    private func handle(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return
        }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags
        let isSynthetic = event.getIntegerValueField(.eventSourceUserData) == Injector.syntheticEventMarker
        let now = ProcessInfo.processInfo.systemUptime

        stateQueue.async { [weak self] in
            guard let self else { return }
            let actions: [HotkeyStateMachine.Action]
            if type == .keyDown {
                actions = self.machine.handleKeyDown(
                    keyCode: keyCode,
                    flags: flags,
                    now: now,
                    isSynthetic: isSynthetic
                )
            } else if type == .flagsChanged {
                actions = self.machine.handleFlagsChanged(
                    keyCode: keyCode,
                    flags: flags,
                    now: now
                )
            } else {
                return
            }
            self.dispatch(actions)
        }
    }

    private func dispatch(_ actions: [HotkeyStateMachine.Action]) {
        for action in actions {
            switch action {
            case .scheduleHold(let delayMs):
                pendingHoldWork?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    let fired = self.machine.handleHoldTimerFired()
                    self.dispatch(fired)
                }
                pendingHoldWork = work
                stateQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
            case .cancelPendingHold:
                pendingHoldWork?.cancel()
                pendingHoldWork = nil
            case .startRecording(let sticky):
                onHoldStart?(sticky)
            case .endRecording:
                onHoldEnd?()
            case .cancelRecording:
                onCancel?()
            case .repairLast:
                onRepairLast?()
            case .submitKey:
                onSubmitKey?()
            case .userTyping:
                onUserTyping?()
            }
        }
    }
}
