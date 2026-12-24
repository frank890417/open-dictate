import Foundation
import XCTest
@testable import OpenDictate

/// 會議偵測的純邏輯：誰算會議 App、連續多久才問、同一場只問一次、隔多久算下一場。
final class MeetingDetectorTests: XCTestCase {

    func testMeetingAppsMatchByPrefixIncludingHelpers() {
        XCTAssertEqual(MeetingDetector.meetingAppName(for: "us.zoom.xos"), "Zoom")
        XCTAssertEqual(MeetingDetector.meetingAppName(for: "com.google.Chrome.helper"), "Chrome")
        XCTAssertEqual(MeetingDetector.meetingAppName(for: "com.microsoft.teams2"), "Teams")
        XCTAssertEqual(MeetingDetector.meetingAppName(for: "com.tinyspeck.slackmacgap.helper"), "Slack")
    }

    func testRecordingAndCreativeAppsAreNotMeetings() {
        for id in ["com.obsproject.obs-studio", "ca.derivative.TouchDesigner", "com.anthropic.claudefordesktop",
                   "com.muse.dictate.shell", "com.muse.meeting", "", "us.zoom.xosx"] {
            XCTAssertNil(MeetingDetector.meetingAppName(for: id), id)
        }
    }

    func testAsksOnceAfterSustainedUse() {
        var d = MeetingDetector.Debouncer()
        let t0 = Date(timeIntervalSince1970: 1_000)
        XCTAssertNil(d.feed(["Zoom"], at: t0))
        XCTAssertNil(d.feed(["Zoom"], at: t0.addingTimeInterval(10)))
        XCTAssertEqual(d.feed(["Zoom"], at: t0.addingTimeInterval(20)), "Zoom")
        XCTAssertNil(d.feed(["Zoom"], at: t0.addingTimeInterval(25)))          // 同一場不再問
        XCTAssertEqual(d.active(at: t0.addingTimeInterval(25)), "Zoom")
    }

    func testShortUseNeverAsks() {
        var d = MeetingDetector.Debouncer()
        let t0 = Date(timeIntervalSince1970: 1_000)
        XCTAssertNil(d.feed(["FaceTime"], at: t0))
        XCTAssertNil(d.feed(["FaceTime"], at: t0.addingTimeInterval(15)))
        XCTAssertNil(d.feed([], at: t0.addingTimeInterval(20)))
        XCTAssertNil(d.active(at: t0.addingTimeInterval(20)))
    }

    func testBriefDropIsTheSameMeetingButALongGapIsANewOne() {
        var d = MeetingDetector.Debouncer()
        let t0 = Date(timeIntervalSince1970: 1_000)
        _ = d.feed(["Zoom"], at: t0)
        XCTAssertEqual(d.feed(["Zoom"], at: t0.addingTimeInterval(20)), "Zoom")
        XCTAssertNil(d.feed([], at: t0.addingTimeInterval(40)))                   // 放掉 20 秒（靜音、換裝置）
        XCTAssertNil(d.feed(["Zoom"], at: t0.addingTimeInterval(60)))             // 還是同一場：不再問
        XCTAssertNil(d.feed([], at: t0.addingTimeInterval(200)))                  // 放掉超過 60 秒＝散會
        XCTAssertNil(d.feed(["Zoom"], at: t0.addingTimeInterval(210)))
        XCTAssertEqual(d.feed(["Zoom"], at: t0.addingTimeInterval(230)), "Zoom")  // 下一場再問一次
    }

    func testTwoAppsAreTrackedSeparately() {
        var d = MeetingDetector.Debouncer()
        let t0 = Date(timeIntervalSince1970: 1_000)
        _ = d.feed(["Zoom"], at: t0)
        XCTAssertEqual(d.feed(["Zoom", "Chrome"], at: t0.addingTimeInterval(20)), "Zoom")
        XCTAssertNil(d.feed(["Zoom", "Chrome"], at: t0.addingTimeInterval(30)))
        XCTAssertEqual(d.feed(["Zoom", "Chrome"], at: t0.addingTimeInterval(40)), "Chrome")
    }

    // MARK: - 收音的是誰、連續多久（chief-1224-61）

    private func client(_ bundle: String, owner: String) -> MeetingDetector.InputClient {
        MeetingDetector.InputClient(bundleID: bundle, pid: 100, ownerBundleID: owner, ownerPID: 99)
    }

    func testWebKitHelpersAreJudgedByTheirOwner() {
        let gpu = "com.apple.WebKit.GPU"
        XCTAssertNil(MeetingDetector.meetingAppName(for: client(gpu, owner: "com.cheyuwu.muse.desktop")))
        XCTAssertEqual(MeetingDetector.meetingAppName(for: client(gpu, owner: "com.apple.Safari")), "Safari")
        XCTAssertNil(MeetingDetector.meetingAppName(for: client(gpu, owner: "com.apple.CoreSimulator.SimulatorTrampoline")))
        XCTAssertNil(MeetingDetector.meetingAppName(for: client(gpu, owner: "")))
        XCTAssertEqual(MeetingDetector.meetingAppName(for: client("us.zoom.xos", owner: "us.zoom.xos")), "Zoom")
        XCTAssertEqual(MeetingDetector.meetingAppName(for: client("com.google.Chrome.helper", owner: "com.google.Chrome")), "Chrome")
    }

    /// 每 5 秒餵一次，回傳提醒發生在第幾秒
    private func prompts(_ d: inout MeetingDetector.Debouncer, seconds: ClosedRange<Int>, app: String = "Chrome",
                         tab: MeetingDetector.TabKind = .other, on: (Int) -> Bool = { _ in true }) -> [Int] {
        stride(from: seconds.lowerBound, through: seconds.upperBound, by: 5).filter { t in
            d.feed(on(t) ? [app] : [], at: Date(timeIntervalSince1970: Double(t)), tabs: on(t) ? [app: tab] : [:]) != nil
        }
    }

    func testIntermittentDictationNeverAsks() {
        var d = MeetingDetector.Debouncer.production
        XCTAssertEqual(prompts(&d, seconds: 0...600, on: { $0 % 30 < 15 }), [])
    }

    func testContinuousCallAsksOncePerSegment() {
        var d = MeetingDetector.Debouncer.production
        XCTAssertEqual(prompts(&d, seconds: 0...300, app: "Zoom"), [45])
        XCTAssertEqual(prompts(&d, seconds: 305...400, app: "Zoom", on: { $0 >= 335 }), [])     // 靜音 30 秒：同一段
        XCTAssertEqual(prompts(&d, seconds: 405...600, app: "Zoom", on: { $0 >= 500 }), [545])  // 放掉超過一分鐘：新的一段
    }

    func testOneMissedSampleStillCountsAsContinuous() {
        var d = MeetingDetector.Debouncer.production
        XCTAssertEqual(prompts(&d, seconds: 0...60, on: { $0 != 20 }), [45])
    }

    func testDashboardTabIsQuietForTheWholeSegment() {
        var d = MeetingDetector.Debouncer.production
        XCTAssertEqual(prompts(&d, seconds: 0...20, tab: .ownSite), [])
        XCTAssertEqual(prompts(&d, seconds: 25...200), [])                      // 切到別的分頁，還是同一段
        XCTAssertNil(d.active(at: Date(timeIntervalSince1970: 200)))
        XCTAssertEqual(prompts(&d, seconds: 205...260, tab: .meetingSite), [205])
    }

    /// 走 app 自己的 dlsym 路徑：找不到函式會回 0，Safari 開會就認不到
    func testResponsiblePIDResolvesOnThisSystem() {
        XCTAssertGreaterThan(MeetingDetector.responsiblePID(for: getpid()), 0)
    }

    func testTabKind() {
        func kind(_ s: String) -> MeetingDetector.TabKind { MeetingDetector.tabKind(for: URL(string: s)) }
        XCTAssertEqual(kind("https://dashboard.cheyuwu.com/talk"), .ownSite)
        XCTAssertEqual(kind("https://meet.google.com/abc"), .meetingSite)
        XCTAssertEqual(kind("https://us02web.zoom.us/wc/1"), .meetingSite)
        XCTAssertEqual(kind("https://dashboard.cheyuwu.com.evil.test/"), .other)
    }

    func testFnGoesToMuseDesktopOnlyWhenItSaysItHandlesIt() {
        let yes: [String: Any] = ["MuseFnTalkToggle": true]
        XCTAssertTrue(HotkeyMonitor.wantsFn(bundleID: "com.cheyuwu.muse.desktop", infoPlist: yes))
        XCTAssertFalse(HotkeyMonitor.wantsFn(bundleID: "com.cheyuwu.muse.desktop", infoPlist: [:]))
        XCTAssertFalse(HotkeyMonitor.wantsFn(bundleID: "com.apple.Safari", infoPlist: yes))
        XCTAssertFalse(HotkeyMonitor.wantsFn(bundleID: nil, infoPlist: nil))
    }

    /// 1.5 與並存的 2.0 都認；fn 給哪一個看誰在前景，所以一次只有一個接
    func testBothMuseDesktopIDs() {
        let yes: [String: Any] = ["MuseFnTalkToggle": true]
        for id in ["com.cheyuwu.muse.desktop", "com.cheyuwu.muse.desktop.next"] {
            XCTAssertTrue(HotkeyMonitor.wantsFn(bundleID: id, infoPlist: yes), id)
            XCTAssertFalse(HotkeyMonitor.wantsFn(bundleID: id, infoPlist: [:]), id)
            let web = MeetingDetector.InputClient(bundleID: "com.apple.WebKit.GPU", pid: 2, ownerBundleID: id, ownerPID: 1)
            XCTAssertNil(MeetingDetector.meetingAppName(for: web), id)
            XCTAssertNil(MeetingDetector.meetingAppName(for: MeetingDetector.InputClient(bundleID: id, pid: 1)), id)
        }
        XCTAssertFalse(HotkeyMonitor.wantsFn(bundleID: "com.cheyuwu.muse.desktop.test", infoPlist: yes))
    }

    func testFnPassThroughKeepsAnOngoingDictationEnding() {
        let monitor = HotkeyMonitor()
        var front = false, downs = 0, ups = 0
        monitor.frontAppWantsFn = { front }
        monitor.onDown = { downs += 1 }
        monitor.onUp = { ups += 1 }
        monitor.keyChanged(down: true, as: .fn)
        front = true                                   // 聽寫中切到 Muse
        monitor.keyChanged(down: false, as: .fn)
        XCTAssertEqual([downs, ups], [1, 1])
        monitor.keyChanged(down: true, as: .fn)        // 在 Muse 裡按 fn：不聽寫
        monitor.keyChanged(down: false, as: .fn)
        XCTAssertEqual([downs, ups], [1, 1])
        monitor.keyChanged(down: true, as: .rightOption)
        XCTAssertEqual(downs, 2)
    }
}
