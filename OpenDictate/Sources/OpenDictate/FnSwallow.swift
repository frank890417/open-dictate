import AppKit

/// 前景是桌面版 Muse 時，單按 fn 在這裡「吃掉」再通知 Muse。
/// 只讓它穿過去的話，macOS 會把單按當成自己的（跳表情符號面板）；NSEvent 監聽器只能看、擋不住，要用事件攔截。
/// fn＋方向鍵／F1–F12 在鍵盤驅動層就換好鍵碼，攔這個修飾鍵事件不影響它們。
struct FnSwallow {
    static let maxHold: TimeInterval = 0.6
    static let note = Notification.Name("com.muse.dictate.fnTap")
    private var downAt: TimeInterval?
    private var dirty = false

    /// 回傳：consume＝這個事件不要往下傳；tap＝完成一次單按。
    /// otherInputSince＝按住期間有沒有按別的鍵或滑鼠（放開時才問）。
    mutating func flagsChanged(keyCode: UInt16, fn: Bool, otherModifiers: Bool, at time: TimeInterval,
                               frontWants: () -> Bool, otherInputSince: (TimeInterval) -> Bool) -> (consume: Bool, tap: Bool) {
        guard keyCode == 63 else {
            if downAt != nil { dirty = true }
            return (false, false)
        }
        if fn {
            downAt = nil      // 上一次的放開若漏掉，殘留狀態不能吃到這一次
            guard !otherModifiers, frontWants() else { return (false, false) }
            downAt = time
            dirty = false
            return (true, false)
        }
        guard let t = downAt else { return (false, false) }     // 按下沒吃（在別的 App 開始的聽寫）→ 放開照傳
        downAt = nil
        let held = time - t
        return (true, !dirty && !otherModifiers && held <= Self.maxHold && !otherInputSince(held))
    }
}

/// 事件攔截放在自己的執行緒：主執行緒忙的時候不能卡住他的鍵盤。
final class FnSwallowTap {
    var frontWants: () -> Bool = {
        DictateSettings.hotkey == HotkeyMonitor.Kind.fn.rawValue && HotkeyMonitor.frontmostAppSwallowsFn()
    }
    private var state = FnSwallow()
    private var port: CFMachPort?

    func start() {
        let thread = Thread { [weak self] in self?.run() }
        thread.name = "fn-swallow"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func run() {
        let callback: CGEventTapCallBack = { _, type, event, info in
            let me = Unmanaged<FnSwallowTap>.fromOpaque(info!).takeUnretainedValue()
            return me.handle(type, event) ? nil : Unmanaged.passUnretained(event)
        }
        let info = Unmanaged.passUnretained(self).toOpaque()
        let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue)
        var place = "HID"
        port = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                 eventsOfInterest: mask, callback: callback, userInfo: info)
        if port == nil {
            place = "session"
            port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                     eventsOfInterest: mask, callback: callback, userInfo: info)
        }
        guard let port else { return mdLog("fn 攔截掛不上 → 桌面版 Muse 自己聽 fn") }
        CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        mdLog("fn 攔截啟動（\(place)）")
        CFRunLoopRun()
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return false
        }
        let flags = event.flags
        let result = state.flagsChanged(
            keyCode: UInt16(event.getIntegerValueField(.keyboardEventKeycode)),
            fn: flags.contains(.maskSecondaryFn),
            otherModifiers: !flags.intersection([.maskCommand, .maskAlternate, .maskControl, .maskShift]).isEmpty,
            at: ProcessInfo.processInfo.systemUptime,
            frontWants: frontWants,
            otherInputSince: { held in
                [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown].contains {
                    CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) < held
                }
            })
        if result.tap {
            mdLog("fn 單按 → 交給桌面版 Muse")
            DistributedNotificationCenter.default().postNotificationName(FnSwallow.note, object: nil, userInfo: nil, deliverImmediately: true)
        }
        return result.consume
    }
}
