import ApplicationServices
import Carbon
import Foundation

public final class HotkeyMonitor: @unchecked Sendable {
    public var onHoldStart: (@Sendable () -> Void)?
    public var onHoldEnd: (@Sendable () -> Void)?
    public var onCancel: (@Sendable () -> Void)?

    private var config: VoxConfig.HotkeyConfig
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    private let stateQueue = DispatchQueue(label: "dev.vox.hotkey")
    private var optionDown = false
    private var activeRecording = false
    private var chordCancelled = false
    private var pendingHoldWork: DispatchWorkItem?

    private static let leftOptionKeyCode: Int64 = 58
    private static let rightOptionKeyCode: Int64 = 61
    private static let escapeKeyCode: Int64 = 53

    public init(config: VoxConfig.HotkeyConfig) {
        self.config = config
    }

    public func updateConfig(_ config: VoxConfig.HotkeyConfig) {
        stateQueue.async {
            self.config = config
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

        stateQueue.async { [weak self] in
            guard let self else { return }
            if type == .keyDown {
                if self.activeRecording && keyCode == Self.escapeKeyCode {
                    self.activeRecording = false
                    self.chordCancelled = true
                    self.pendingHoldWork?.cancel()
                    self.pendingHoldWork = nil
                    self.onCancel?()
                    return
                }
                if self.optionDown && !self.activeRecording {
                    // User pressed Option+<other key> (e.g. Option+Backspace); don't trigger dictation.
                    self.chordCancelled = true
                    self.pendingHoldWork?.cancel()
                    self.pendingHoldWork = nil
                }
                return
            }

            guard type == .flagsChanged else { return }
            VoxLog.info("flagsChanged keyCode=\(keyCode) flags=\(flags.rawValue) watchedKey=\(self.config.key.rawValue)")

            let isWatchedKey: Bool
            switch self.config.key {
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

            if optionPressed && isWatchedKey && !hasOtherModifier && !self.optionDown {
                self.optionDown = true
                self.chordCancelled = false
                self.activeRecording = false

                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    guard self.optionDown && !self.chordCancelled && !self.activeRecording else { return }
                    self.activeRecording = true
                    self.onHoldStart?()
                }
                self.pendingHoldWork = work
                let delay = DispatchTimeInterval.milliseconds(max(40, self.config.holdThresholdMs))
                self.stateQueue.asyncAfter(deadline: .now() + delay, execute: work)
            } else if !optionPressed && self.optionDown {
                self.optionDown = false
                self.pendingHoldWork?.cancel()
                self.pendingHoldWork = nil

                if self.activeRecording {
                    self.activeRecording = false
                    self.onHoldEnd?()
                }
                self.chordCancelled = false
            } else if hasOtherModifier && self.optionDown && !self.activeRecording {
                self.chordCancelled = true
                self.pendingHoldWork?.cancel()
                self.pendingHoldWork = nil
            }
        }
    }
}
