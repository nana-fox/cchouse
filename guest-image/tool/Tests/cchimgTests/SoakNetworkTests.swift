import Virtualization
import XCTest
@testable import cchimg

final class SoakNetworkTests: XCTestCase {
    func testBootConfigurationHasOneIsolatedNIC() throws {
        let config = VZVirtualMachineConfiguration()
        let peer = try configureSoakNetwork(config)
        let devices = config.networkDevices
        XCTAssertEqual(devices.count, 1)
        let attachment = try XCTUnwrap(devices.first?.attachment as? VZFileHandleNetworkDeviceAttachment)
        let fd = attachment.fileHandle.fileDescriptor
        var type: Int32 = 0
        var size = socklen_t(MemoryLayout.size(ofValue: type))
        XCTAssertEqual(getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &size), 0)
        XCTAssertEqual(type, SOCK_DGRAM)
        var address = sockaddr()
        var length = socklen_t(MemoryLayout.size(ofValue: address))
        XCTAssertEqual(getpeername(fd, &address, &length), 0)
        XCTAssertEqual(Int32(address.sa_family), AF_UNIX)

        var byte: UInt8 = 42
        XCTAssertEqual(send(fd, &byte, 1, MSG_DONTWAIT), 1)
        byte = 0
        XCTAssertEqual(recv(peer.fileDescriptor, &byte, 1, MSG_DONTWAIT), 1)
        XCTAssertEqual(byte, 42)
    }
}
