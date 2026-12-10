import Foundation
import Testing

import MTPKit
import SupportKit
import TransferKit

@Suite struct ConnectionAdviceTests {
    private let log = DiagnosticsLog(echoToStderr: false)

    private func connectedLink(on phone: SimulatedPhone = SimulatedPhone()) async throws -> (PhoneSession, PhoneConnector.Link) {
        let session = try PhoneSession.open(transport: phone.makeTransport(), log: log)
        return (session, .connected(session, .pretendPhone(registryID: 1)))
    }

    @Test func saysSoWhenConnected() async throws {
        let (session, link) = try await connectedLink()
        let diagnosis = ConnectionAdvisor.diagnose(devices: [.pretendPhone()], link: link)
        #expect(diagnosis.isReady)
        #expect(diagnosis.issues.isEmpty)
        #expect(diagnosis.headline == "Connected to Pixel 9 (pretend).")
        await session.close()
    }

    @Test func warnsAboutAFullPhoneWhileStayingConnected() async throws {
        let (session, link) = try await connectedLink()
        let diagnosis = ConnectionAdvisor.diagnose(devices: [], link: link, phoneIsFull: true)
        #expect(diagnosis.isReady)
        #expect(diagnosis.issues == [.phoneIsFull])
        await session.close()
    }

    @Test func namesTheAppHoldingThePhone() {
        let device = USBDevice.pretendPhone(registryID: 2, interfaceHeldBy: "AppleUSBPTP", openIn: ["pid 431, ptpcamera"])
        let link = PhoneConnector.Link.unavailable(device, .heldByAnotherApp(device.mtpInterfaceOwner))
        let diagnosis = ConnectionAdvisor.diagnose(devices: [device], link: link)

        let holder = DeviceHolder(pid: 431, processName: "ptpcamera")
        #expect(diagnosis.issues == [.heldByAnotherApp(device: device, holder: holder)])
        #expect(!diagnosis.isReady)
        #expect(diagnosis.issues.first?.title == "Image Capture is using the phone")
        let mentionsActivityMonitor = diagnosis.issues.first?.steps.contains { $0.contains("Activity Monitor") } ?? false
        #expect(mentionsActivityMonitor)
        // It says that it will connect by itself, so nobody has to do anything here.
        let keepsTrying = diagnosis.issues.first?.steps.contains { $0.contains("connects by itself") } ?? false
        #expect(keepsTrying)
    }

    @Test func explainsAPhoneThatIsntAnswering() {
        let device = USBDevice.pretendPhone(registryID: 3)
        let link = PhoneConnector.Link.unavailable(device, .notResponding("The phone did not respond in time."))
        let diagnosis = ConnectionAdvisor.diagnose(devices: [device], link: link)
        #expect(diagnosis.issues == [.phoneNotResponding(device, detail: "The phone did not respond in time.")])
        #expect(diagnosis.issues.first?.title == "Pixel 9 (pretend) isn't answering")
        #expect(diagnosis.headline.contains("can't be used yet"))
    }

    @Test func tellsSomeoneToSwitchOnFileTransfer() {
        let device = USBDevice.pretendPhone(registryID: 4, fileTransferOn: false)
        let diagnosis = ConnectionAdvisor.diagnose(devices: [.pretendKey(), device], link: .disconnected)
        #expect(diagnosis.issues == [.fileTransferOff(device)])
        #expect(!diagnosis.isReady)
        #expect(diagnosis.headline == "Pixel 9 (pretend) is plugged in, but it's only charging.")
        let mentionsNotification = diagnosis.issues.first?.steps.contains { $0.contains("notification") } ?? false
        #expect(mentionsNotification)
    }

    @Test func suggestsTheCableWhenNothingIsThere() {
        let empty = ConnectionAdvisor.diagnose(devices: [], link: nil)
        #expect(empty.issues == [.noPhoneFound])
        #expect(empty.headline == "No phone found.")
        let mentionsCable = empty.issues.first?.steps.contains { $0.contains("cable") } ?? false
        #expect(mentionsCable)

        // A security key shares a vendor ID with phones, and isn't one.
        let keyOnly = ConnectionAdvisor.diagnose(devices: [.pretendKey()], link: .disconnected)
        #expect(keyOnly.issues == [.noPhoneFound])
    }

    @Test func recognisesAFolderAndroidKeepsToItself() {
        let session = try! PhoneSession.open(transport: SimulatedPhone().makeTransport(), log: log)
        let link = PhoneConnector.Link.connected(session, .pretendPhone(registryID: 5))
        let looking = ConnectionAdvisor.diagnose(devices: [], link: link, lookingIn: "Android/data/com.example.app/files")
        #expect(looking.issues == [.folderKeptByAndroid("Android/data")])
        #expect(looking.isReady)

        #expect(ConnectionIssue.folderKeptByAndroid(in: "android/OBB") == "Android/OBB")
        #expect(ConnectionIssue.folderKeptByAndroid(in: "Android") == nil)
        #expect(ConnectionIssue.folderKeptByAndroid(in: "Download/Android/data") == nil)
        #expect(ConnectionIssue.folderKeptByAndroid(in: "DCIM/Camera") == nil)
    }

    @Test func everythingItCanRaiseHasSomethingUsefulToSay() {
        let device = USBDevice.pretendPhone(registryID: 6)
        let issues: [ConnectionIssue] = [
            .noPhoneFound,
            .fileTransferOff(device),
            .heldByAnotherApp(device: device, holder: nil),
            .heldByAnotherApp(device: device, holder: DeviceHolder(pid: 7, processName: "Android File Transfer")),
            .phoneNotResponding(device, detail: "timed out"),
            .phoneIsFull,
            .folderKeptByAndroid("Android/data"),
            .finderVolumeNotEnabled,
        ]
        for issue in issues {
            #expect(!issue.title.isEmpty)
            #expect(!issue.explanation.isEmpty)
            #expect(!issue.steps.isEmpty)
        }
        // Only the Finder one has somewhere in System Settings to send someone.
        let withSettings = issues.filter { $0.settingsAddress != nil }
        #expect(withSettings == [.finderVolumeNotEnabled])
    }
}

@Suite struct DeviceHolderTests {
    @Test func readsTheKernelsOwnSpelling() throws {
        let holder = try #require(DeviceHolder(creator: "pid 431, ptpcamera"))
        #expect(holder.pid == 431)
        #expect(holder.processName == "ptpcamera")
        // A process nobody would recognise goes by the name of its app.
        #expect(holder.displayName == "Image Capture")

        #expect(DeviceHolder(creator: "431, ptpcamera") == nil)
        #expect(DeviceHolder(creator: "pid x, name") == nil)
        #expect(DeviceHolder(creator: "pid 431, ") == nil)
        #expect(DeviceHolder(creator: "") == nil)
    }

    @Test func leavesThisAppOutOfTheHolders() {
        let own = ProcessInfo.processInfo.processIdentifier
        let device = USBDevice.pretendPhone(registryID: 20, openIn: ["pid \(own), xctest", "pid 431, ptpcamera", "nonsense"])
        #expect(device.deviceHolders.count == 2)
        #expect(device.otherHolders.map(\.processName) == ["ptpcamera"])
        // With only this app holding it, nothing is in the way.
        let ours = USBDevice.pretendPhone(registryID: 21, openIn: ["pid \(own), xctest"])
        #expect(ours.otherHolders.isEmpty)
    }
}
