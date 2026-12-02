import Darwin
import Foundation
import Virtualization

let reserved = UnsafeBufferPointer(start: cch_gateway_reserved_ipv4_ranges(),
                                  count: cch_gateway_reserved_ipv4_count())
precondition(reserved.contains { $0.network == 0xC6120000 && $0.prefix == 15 })
precondition(reserved.allSatisfy { (1...32).contains($0.prefix) })

let paused = Int32(CCH_GATEWAY_PAUSED_DISCONNECTED)
let observed = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
observed.initialize(to: -1)
defer { observed.deinitialize(count: 1); observed.deallocate() }

let status: @convention(c) (Int32, UnsafeMutableRawPointer?) -> Void = { state, context in
    context!.assumingMemoryBound(to: Int32.self).pointee = state
}

var descriptors: [Int32] = [-1, -1]
precondition(descriptors.withUnsafeMutableBufferPointer {
    cch_gateway_socketpair($0.baseAddress)
} == 0)
defer { close(descriptors[1]) }
let guestHandle = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: false)
let attachment = VZFileHandleNetworkDeviceAttachment(fileHandle: guestHandle)
precondition(attachment.maximumTransmissionUnit == 1500)
precondition(attachment.fileHandle.fileDescriptor == descriptors[1])
for descriptor in descriptors {
    var sendSize: Int32 = 0
    var readSize: Int32 = 0
    var length = socklen_t(MemoryLayout<Int32>.size)
    precondition(getsockopt(descriptor, SOL_SOCKET, SO_SNDBUF, &sendSize, &length) == 0)
    precondition(getsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &readSize, &length) == 0)
    precondition(readSize >= 2 * sendSize)
    print("socketpair SO_SNDBUF=\(sendSize), SO_RCVBUF=\(readSize)")
}

var gateway: OpaquePointer?
precondition(cch_gateway_start(descriptors[0], status, UnsafeMutableRawPointer(observed), &gateway) == 0)
close(descriptors[0])
precondition(cch_gateway_set_proxy(gateway, "bad-address.invalid", 10000, nil, nil) == -1)
precondition(cch_gateway_pause(gateway) == 0)
precondition(cch_gateway_stop(gateway) == 0)
precondition(observed.pointee == paused)
print("Swift linked and exercised cch_gateway ABI")
