import ClashYuerHelperProtocol
import Darwin
import Foundation

protocol HelperTunDeviceOpening: Sendable {
    func open(device: String?) throws -> HelperOpenedTunDevice
}

struct HelperOpenedTunDevice: Sendable {
    let name: String
    let handle: FileHandle
}

struct HelperTunInterfaceIdentity: Codable, Equatable, Sendable {
    let name: String
    let index: UInt32

    static func controlUnit(for name: String) -> UInt32? {
        guard name.hasPrefix("utun"), let unit = UInt32(name.dropFirst(4)), unit < UInt32.max,
            name == "utun\(unit)"
        else { return nil }
        return unit + 1
    }

    static func observe(name: String) throws -> Self? {
        let index = Darwin.if_nametoindex(name)
        if index != 0 { return .init(name: name, index: index) }
        let failure = errno
        if failure == ENXIO { return nil }
        throw tunSystemFault("if_nametoindex", errno: failure)
    }
}

struct DarwinHelperTunDeviceOpening: HelperTunDeviceOpening {
    // CTLIOCGINFO = _IOWR('N', 3, struct ctl_info)
    private static let controlInfoRequest = DarwinIoctl.readWrite("N", 3, ctl_info.self)

    func open(device: String?) throws -> HelperOpenedTunDevice {
        let unit: UInt32
        if let device {
            guard let requested = HelperTunInterfaceIdentity.controlUnit(for: device) else {
                throw HelperFault(
                    code: .invalidInput, stage: "tun.device", message: "Invalid requested utun name")
            }
            unit = requested
        } else {
            unit = 0
        }

        let descriptor = Darwin.socket(PF_SYSTEM, SOCK_DGRAM, SYSPROTO_CONTROL)
        guard descriptor >= 0 else { throw tunSystemFault("socket", errno: errno) }

        do {
            guard Darwin.fcntl(descriptor, F_SETFD, FD_CLOEXEC) != -1 else {
                throw tunSystemFault("fcntl(FD_CLOEXEC)", errno: errno)
            }
            var info = ctl_info()
            copyName("com.apple.net.utun_control", into: &info.ctl_name)
            guard Darwin.ioctl(descriptor, Self.controlInfoRequest, &info) == 0 else {
                throw tunSystemFault("ioctl(CTLIOCGINFO)", errno: errno)
            }

            var address = sockaddr_ctl()
            address.sc_len = UInt8(MemoryLayout<sockaddr_ctl>.size)
            address.sc_family = sa_family_t(AF_SYSTEM)
            address.ss_sysaddr = UInt16(AF_SYS_CONTROL)
            address.sc_id = info.ctl_id
            address.sc_unit = unit
            try withUnsafePointer(to: address) { pointer in
                try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                    guard Darwin.connect(descriptor, socketAddress, socklen_t(address.sc_len)) == 0 else {
                        throw tunSystemFault("connect", errno: errno)
                    }
                }
            }

            var buffer = [UInt8](repeating: 0xff, count: Int(IFNAMSIZ))
            var length = socklen_t(buffer.count)
            try buffer.withUnsafeMutableBytes { bytes in
                guard
                    Darwin.getsockopt(
                        descriptor, SYSPROTO_CONTROL, UTUN_OPT_IFNAME, bytes.baseAddress, &length)
                        == 0
                else {
                    throw tunSystemFault("getsockopt(UTUN_OPT_IFNAME)", errno: errno)
                }
            }
            guard let name = Self.validatedName(in: buffer, length: Int(length)),
                device == nil || name == device
            else {
                throw HelperFault(
                    code: .integrityFailure, stage: "tun.device",
                    message: "UTUN_OPT_IFNAME did not return the requested valid interface name")
            }
            return .init(name: name, handle: FileHandle(fileDescriptor: descriptor, closeOnDealloc: true))
        } catch {
            _ = Darwin.close(descriptor)
            throw error
        }
    }

    private static func validatedName(in buffer: [UInt8], length: Int) -> String? {
        guard length > 0, length <= buffer.count, buffer[length - 1] == 0 else { return nil }
        let name = String(decoding: buffer.prefix(length - 1), as: UTF8.self)
        return HelperTunInterfaceIdentity.controlUnit(for: name) == nil ? nil : name
    }
}

private func tunSystemFault(_ operation: String, errno: Int32) -> HelperFault {
    let code: HelperFaultCode =
        switch errno {
        case EPERM, EACCES: .permissionDenied
        case EBUSY, EADDRINUSE: .resourceOccupied
        default: .io
        }
    return HelperFault(
        code: code,
        stage: "tun.device", message: "\(operation) failed (errno \(errno))")
}
