import Darwin
import Foundation

/// st_dev is assigned at mount time and may differ after every restart. Records that outlive a mount
/// store the volume UUID; comparisons within one run keep using st_dev.
public enum VolumeIdentity {
    /// The UUID of the volume holding the open file. Nil when the volume has none, or when it does not
    /// keep object ids across mounts (exFAT, most network volumes): st_ino proves nothing there.
    public static func uuid(of fd: Int32) -> UUID? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES) | attrgroup_t(ATTR_VOL_UUID)
        // Packed reply in bitmap order: UInt32 length, vol_capabilities_attr_t, uuid_t.
        let capabilitiesOffset = MemoryLayout<UInt32>.size
        let uuidOffset = capabilitiesOffset + MemoryLayout<vol_capabilities_attr_t>.size
        let size = uuidOffset + MemoryLayout<uuid_t>.size
        var reply = [UInt8](repeating: 0, count: size)
        guard fgetattrlist(fd, &request, &reply, size, 0) == 0 else { return nil }
        return reply.withUnsafeBytes { raw in
            guard raw.loadUnaligned(as: UInt32.self) == UInt32(size) else { return nil }
            let support = raw.loadUnaligned(fromByteOffset: capabilitiesOffset, as: vol_capabilities_attr_t.self)
            // Element 0 is VOL_CAPABILITIES_FORMAT.
            guard support.capabilities.0 & support.valid.0 & UInt32(VOL_CAP_FMT_PERSISTENTOBJECTIDS) != 0 else { return nil }
            let bytes = raw[uuidOffset...]
            guard bytes.contains(where: { $0 != 0 }) else { return nil }
            return UUID(uuid: raw.loadUnaligned(fromByteOffset: uuidOffset, as: uuid_t.self))
        }
    }
}
