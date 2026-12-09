// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import AndariumCoreTestSupport
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Andarium

@MainActor
@Suite(.serialized)
struct RecoverySettingsTests {
    private let host = HostDevice(
        name: "iPhone", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 40_000_000_000
    )

    private func makeModel(withDriver: Bool = true) -> (AppModel, StubDriver?) {
        let model = AppModel(
            guest: Guest.fresh(on: host), host: host,
            system: SystemInfo(
                version: "17", release: "r2", kernel: "Linux 6.18",
                architecture: "arm64, 4 KiB pages", appVersion: "1"),
            capabilities: .device, createRequirementBytes: 1
        )
        let driver = withDriver ? StubDriver(plan: .normal) : nil
        model.driver = driver
        model.refreshPlan()
        model.start(.recovery)
        model.finishBoot(.recovery)
        return (model, driver)
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test func adbOverNetworkInRecoveryAuthenticatesWithHostKeyAndTurnsOffOnRestartOrEnd() throws {
        let (model, maybeDriver) = makeModel()
        let driver = try #require(maybeDriver)
        driver.debugging = nil

        #expect(model.adbOverNetworkAvailable)
        #expect(model.session.recoveryAdbScope == .loopbackOnly)
        model.setAdbOverNetwork(true)
        #expect(model.session.adb)
        #expect(driver.lastAdbAuthenticatedWithHostKey)
        #expect(driver.lastAdbLoopbackOnly)
        #expect(model.session.adbAddress == nil)

        // Switching to allInterfaces restarts on LAN while keeping host-key auth.
        model.setRecoveryAdbScope(.allInterfaces)
        #expect(model.session.adb)
        #expect(driver.lastAdbAuthenticatedWithHostKey)
        #expect(!driver.lastAdbLoopbackOnly)
        #expect(model.session.adbAddress == "192.0.2.23")

        // Switching back to loopbackOnly closes LAN connections and drops adbAddress.
        model.setRecoveryAdbScope(.loopbackOnly)
        #expect(model.session.adb)
        #expect(driver.lastAdbLoopbackOnly)
        #expect(model.session.adbAddress == nil)

        // Re-enable allInterfaces then verify restart resets both adb and scope.
        model.setRecoveryAdbScope(.allInterfaces)
        model.restart()
        #expect(!model.session.adb)
        #expect(model.session.adbAddress == nil)
        #expect(model.session.recoveryAdbScope == .loopbackOnly)

        model.finishBoot(.normal)
        model.session.usbDebugging = true
        model.setAdbOverNetwork(true)
        #expect(model.session.adb)
        #expect(!driver.lastAdbAuthenticatedWithHostKey)
        #expect(!driver.lastAdbLoopbackOnly)

        model.runEnded(RunEnd(result: 0), uptimeSeconds: 10)
        #expect(!model.session.adb)
        #expect(model.session.adbAddress == nil)
    }

    @Test func sideloadPickedRejectsNonZipAndStreamsValidZipToDriver() async throws {
        let (model, maybeDriver) = makeModel()
        let driver = try #require(maybeDriver)

        let txt = FileManager.default.temporaryDirectory
            .appendingPathComponent("bad-\(UUID().uuidString).txt")
        try Data("not a zip".utf8).write(to: txt)
        defer { try? FileManager.default.removeItem(at: txt) }

        model.sideloadPicked(txt)
        #expect(model.busy?.title == AppModel.sideloadFailure)
        #expect(driver.sideloadURLs.isEmpty)
        model.busy = nil

        let zip = FileManager.default.temporaryDirectory
            .appendingPathComponent("ota-\(UUID().uuidString).zip")
        try Data([0x50, 0x4B, 0x03, 0x04, 0x00]).write(to: zip)
        defer { try? FileManager.default.removeItem(at: zip) }

        model.sideloadPicked(zip)
        #expect(await eventually { model.busy?.result != nil })
        #expect(driver.sideloadURLs == [zip])
        #expect(model.busy?.title == "Package sent")
    }

    @Test func recoveryActionsDriveDriverAndPreview() async throws {
        let (model, maybeDriver) = makeModel()
        let driver = try #require(maybeDriver)

        model.rebootRecovery(to: .system)
        #expect(await eventually { driver.recoveryReboots == [.system] })

        model.rebootRecovery(to: .recovery)
        #expect(await eventually { driver.recoveryReboots == [.system, .recovery] })

        model.powerOffRecovery()
        #expect(await eventually { driver.recoveryPowerOffs == 1 })

        model.sessionSettingsOpen = true
        model.forceStopRecovery()
        #expect(!model.sessionSettingsOpen)
        #expect(driver.guestStops == 1)

        // Preview mode (no driver) handles actions directly on the model.
        let (preview, _) = makeModel(withDriver: false)
        preview.rebootRecovery(to: .recovery)
        #expect(preview.phase == .booting(.restart))
        #expect(preview.bootTracker.recovery)
        preview.finishBoot(.restart)
        #expect(preview.phase == .running(.recovery))

        preview.powerOffRecovery()
        #expect(preview.phase == .home)
    }

    @Test func saveRecoveryLogWritesReportAndPresentsShareSheet() async throws {
        let (model, _) = makeModel()
        var sharedURL: URL?
        model.presentShare = { url, finished in
            sharedURL = url
            finished()
            return true
        }
        model.saveRecoveryLog()
        #expect(await eventually { sharedURL != nil })
        #expect(sharedURL?.lastPathComponent.hasPrefix("recovery-log-") == true)
    }

    @Test func recoverySideKeysLayoutsExposeSettingsWithoutBackOrHome() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }

        func labels(for rootView: some View) async throws -> [String] {
            let controller = UIHostingController(rootView: rootView)
            lease.window.rootViewController = controller
            controller.view.frame = CGRect(x: 0, y: 0, width: 400, height: 600)
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(250))

            var found: [String] = []
            var seen = Set<ObjectIdentifier>()
            func walk(_ node: NSObject) {
                guard seen.insert(ObjectIdentifier(node)).inserted else { return }
                if let label = node.accessibilityLabel, !label.isEmpty { found.append(label) }
                var children = (node.accessibilityElements ?? []).compactMap { $0 as? NSObject }
                if let view = node as? UIView { children += view.subviews }
                children.forEach(walk)
            }
            walk(controller.view)
            return found
        }

        let actions = SideKeyActions(
            power: {}, powerHold: {}, volumeUp: {}, volumeDown: {}, back: {}, home: {}, settings: {})
        let tip = SideKeysTip(offersInstall: false)

        for view in [
            AnyView(SideKeysOverlay(mode: .recovery, lit: true, open: .constant(true), tip: tip, actions: actions)),
            AnyView(KeyRail(mode: .recovery, lit: true, actions: actions)),
            AnyView(KeyDeck(mode: .recovery, lit: true, actions: actions)),
        ] {
            let found = try await labels(for: view)
            #expect(found.contains("Settings"), "missing Settings in \(found)")
            #expect(!found.contains("Back"), "unexpected Back in \(found)")
            #expect(!found.contains("Home"), "unexpected Home in \(found)")
        }
    }
}
