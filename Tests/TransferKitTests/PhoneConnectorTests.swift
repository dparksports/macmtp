import Foundation
import os
import Testing

import MTPKit
import TransferKit

/// Drives the connector with a scripted bus and the simulated phone.
@Suite struct PhoneConnectorTests {
    private let log = DiagnosticsLog(echoToStderr: false)

    private func makeConnector(
        phone: SimulatedPhone,
        source: ScriptedDeviceSource,
        opening: PhoneConnector.Opening? = nil
    ) -> PhoneConnector {
        PhoneConnector(
            monitor: source,
            opening: opening ?? PhoneConnector.Opening(transport: { _ in phone.makeTransport() as any MTPTransport }),
            log: log,
            retryDelay: 0.05
        )
    }

    private func hasSession(_ connector: PhoneConnector) async -> Bool {
        let link = await connector.current
        return link.session != nil
    }

    private func unavailableReason(_ connector: PhoneConnector) async -> PhoneConnector.UnavailableReason? {
        let link = await connector.current
        if case .unavailable(_, let reason) = link { return reason }
        return nil
    }

    @Test func connectsWhenPluggedInAndLetsGoWhenUnplugged() async throws {
        let phone = SimulatedPhone()
        let source = ScriptedDeviceSource(devices: [], delivery: .immediate)
        let connector = makeConnector(phone: phone, source: source)
        await connector.start()
        let atStart = await hasSession(connector)
        #expect(!atStart)

        source.setDevices([.pretendKey(), .pretendPhone(registryID: 10)])
        let connected = await eventually { await hasSession(connector) }
        #expect(connected)
        let link = await connector.current
        let session = try #require(link.session)
        let model = session.info.model
        #expect(model == SimulatedPhone.model)

        source.setDevices([.pretendKey()])
        let letGo = await eventually {
            let stillOpen = await hasSession(connector)
            return !stillOpen
        }
        #expect(letGo)
        let ready = await session.isReady
        #expect(!ready)
        await connector.stop()
    }

    @Test func ignoresDevicesThatArentAPhoneWithFileTransfer() async throws {
        let phone = SimulatedPhone()
        let source = ScriptedDeviceSource(
            devices: [.pretendKey(), .pretendPhone(registryID: 11, fileTransferOn: false)],
            delivery: .immediate
        )
        let connector = makeConnector(phone: phone, source: source)
        await connector.start()
        // Long enough for several retries; nothing may be opened.
        try await Task.sleep(for: .milliseconds(200))
        let opened = await hasSession(connector)
        #expect(!opened)
        await connector.stop()
    }

    @Test func saysWhoIsHoldingThePhoneAndKeepsTrying() async throws {
        let phone = SimulatedPhone()
        let source = ScriptedDeviceSource(devices: [], delivery: .immediate)
        let held = OSAllocatedUnfairLock(initialState: true)
        let opening = PhoneConnector.Opening(transport: { _ in
            if held.withLock({ $0 }) { throw MTPTransportError.busy }
            return phone.makeTransport() as any MTPTransport
        })
        let connector = makeConnector(phone: phone, source: source, opening: opening)
        await connector.start()
        source.setDevices([.pretendPhone(registryID: 12)])

        let reported = await eventually { await unavailableReason(connector) != nil }
        #expect(reported)
        let reason = await unavailableReason(connector)
        #expect(reason == .heldByAnotherApp(nil))

        // The other app lets go; the next retry gets in.
        held.withLock { $0 = false }
        let connected = await eventually { await hasSession(connector) }
        #expect(connected)
        await connector.stop()
    }

    @Test func appliesQuirksForTheModelItFinds() async throws {
        let phone = SimulatedPhone()
        let source = ScriptedDeviceSource(devices: [], delivery: .immediate)
        let models = Recorder<String>()
        let opening = PhoneConnector.Opening(
            transport: { _ in phone.makeTransport() as any MTPTransport },
            quirks: { _, info in
                models.append(info.model)
                var quirks = DeviceQuirks()
                quirks.noRename = true
                return quirks
            }
        )
        let connector = makeConnector(phone: phone, source: source, opening: opening)
        await connector.start()
        source.setDevices([.pretendPhone(registryID: 13)])
        let connected = await eventually { await hasSession(connector) }
        #expect(connected)
        let link = await connector.current
        let session = try #require(link.session)
        #expect(session.quirks.noRename)
        #expect(session.quirks.noMove == false)
        #expect(models.values == [SimulatedPhone.model])
        await connector.stop()
    }

    @Test func opensAFreshSessionWhenThePhoneComesBackOnItsOwn() async throws {
        let phone = SimulatedPhone()
        let source = ScriptedDeviceSource(devices: [.pretendPhone(registryID: 14)], delivery: .immediate)
        let connector = makeConnector(phone: phone, source: source)
        await connector.start()
        _ = await eventually { await hasSession(connector) }
        let before = await connector.current
        let first = try #require(before.session)

        // The cable is pulled without the bus saying so first: the session notices.
        phone.unplug()
        let replaced = await eventually {
            let link = await connector.current
            return link.session != nil && link.session !== first
        }
        #expect(replaced)
        let ready = await first.isReady
        #expect(!ready)
        await connector.stop()
    }
}
