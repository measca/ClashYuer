import ClashYuerHelperProtocol
import Darwin

// MARK: - Shared Darwin Socket, ioctl & Routing Table Utilities

enum DarwinIoctl {
    static func write<T>(_ group: Character, _ number: UInt, _ type: T.Type) -> UInt {
        UInt(IOC_IN) | ((UInt(MemoryLayout<T>.size) & UInt(IOCPARM_MASK)) << 16)
            | (UInt(group.asciiValue!) << 8) | number
    }

    static func readWrite<T>(_ group: Character, _ number: UInt, _ type: T.Type) -> UInt {
        UInt(IOC_INOUT) | ((UInt(MemoryLayout<T>.size) & UInt(IOCPARM_MASK)) << 16)
            | (UInt(group.asciiValue!) << 8) | number
    }
}

enum DarwinRouteSocket {
    static func withSocket(
        _ family: Int32,
        _ type: Int32,
        _ proto: Int32,
        disableRouteLoopback: Bool = false,
        faultOnError: (String, Int32) -> HelperFault,
        body: (Int32) throws -> Void
    ) throws {
        let descriptor = Darwin.socket(family, type, proto)
        guard descriptor >= 0 else { throw faultOnError("socket", errno) }
        defer { _ = Darwin.close(descriptor) }
        guard Darwin.fcntl(descriptor, F_SETFD, FD_CLOEXEC) != -1 else {
            throw faultOnError("fcntl(FD_CLOEXEC)", errno)
        }
        if disableRouteLoopback {
            var zero: Int32 = 0
            _ = Darwin.setsockopt(
                descriptor, SOL_SOCKET, SO_USELOOPBACK, &zero, socklen_t(MemoryLayout<Int32>.size))
        }
        try body(descriptor)
    }

    static func dumpRouteTable(
        family: Int32,
        label: String,
        systemFault: (String, Int32) -> HelperFault
    ) throws -> [UInt8] {
        var query = [CTL_NET, PF_ROUTE, 0, family, NET_RT_DUMP2, 0]
        let queryLength = UInt32(query.count)
        let maxLimit = 4_194_304
        for attempt in 0..<4 {
            var length = 0
            guard sysctl(&query, queryLength, nil, &length, nil, 0) == 0 else {
                throw systemFault("sysctl(NET_RT_DUMP2 \(label) size)", errno)
            }
            guard (0...maxLimit).contains(length) else {
                throw tunNetworkFault(.recoveryBlocked, "\(label) routing snapshot exceeds its size limit")
            }
            if length == 0 { return [] }
            let headroom = max(length / 4, 4096)
            let capacity = min(maxLimit, max(length + headroom, 1))
            var sysctlErrno: Int32 = 0
            var succeeded = false
            let bytes = [UInt8](unsafeUninitializedCapacity: capacity) { buffer, initializedCount in
                var outLength = capacity
                let status = sysctl(&query, queryLength, buffer.baseAddress, &outLength, nil, 0)
                if status == 0 && (0...capacity).contains(outLength) {
                    initializedCount = outLength
                    succeeded = true
                } else {
                    sysctlErrno = status == 0 ? EINVAL : errno
                    initializedCount = 0
                }
            }
            if succeeded {
                return bytes.count == capacity ? bytes : Array(bytes)
            }
            if sysctlErrno == ENOMEM && attempt < 3 { continue }
            if sysctlErrno == EINVAL {
                throw tunNetworkFault(.recoveryBlocked, "Invalid Darwin \(label) route snapshot")
            }
            throw systemFault("sysctl(NET_RT_DUMP2 \(label))", sysctlErrno)
        }
        throw systemFault("sysctl(NET_RT_DUMP2 \(label))", ENOMEM)
    }
}

// MARK: - Unified Darwin IPv4 & IPv6 TUN System Calls (`[5.3]`, `[6.2]`)

struct DarwinHelperTunNetworkSystemCalls: HelperTunNetworkSystemCalls {
    func interface(named name: String) throws -> HelperTunInterfaceIdentity? {
        try HelperTunInterfaceIdentity.observe(name: name)
    }

    func mtu(on name: String) throws -> Int32 {
        var request = ifreq()
        copyName(name, into: &request.ifr_name)
        try withSocket(PF_INET, SOCK_DGRAM, 0) { descriptor in
            let operation = DarwinIoctl.readWrite("i", 51, ifreq.self)  // SIOCGIFMTU
            guard Darwin.ioctl(descriptor, operation, &request) == 0 else {
                throw networkSystemFault("ioctl(SIOCGIFMTU)", errno: errno)
            }
        }
        return request.ifr_ifru.ifru_mtu
    }

    func setMTU(_ mtu: Int32, on name: String) throws {
        var request = ifreq()
        copyName(name, into: &request.ifr_name)
        request.ifr_ifru.ifru_mtu = mtu
        try withSocket(PF_INET, SOCK_DGRAM, 0) { descriptor in
            guard Darwin.ioctl(descriptor, DarwinIoctl.write("i", 52, ifreq.self), &request) == 0 else {
                throw networkSystemFault("ioctl(SIOCSIFMTU)", errno: errno)
            }
        }
    }

    private func ensureInterfaceUp(on name: String) throws {
        try withSocket(PF_INET, SOCK_DGRAM, 0) { descriptor in
            var flagsReq = ifreq()
            copyName(name, into: &flagsReq.ifr_name)
            guard Darwin.ioctl(descriptor, DarwinIoctl.readWrite("i", 17, ifreq.self), &flagsReq) == 0 else {
                throw networkSystemFault("ioctl(SIOCGIFFLAGS)", errno: errno)
            }
            let upFlag = UInt16(truncatingIfNeeded: IFF_UP)
            let currentFlags = UInt16(bitPattern: flagsReq.ifr_ifru.ifru_flags)
            if (currentFlags & upFlag) == 0 {
                flagsReq.ifr_ifru.ifru_flags = Int16(bitPattern: currentFlags | upFlag)
                guard Darwin.ioctl(descriptor, DarwinIoctl.write("i", 16, ifreq.self), &flagsReq) == 0 else {
                    throw networkSystemFault("ioctl(SIOCSIFFLAGS)", errno: errno)
                }
            }
        }
    }

    func addresses(on name: String) throws -> [HelperTunIPv4InterfaceAddress] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { throw networkSystemFault("getifaddrs", errno: errno) }
        defer { freeifaddrs(head) }
        var result: [HelperTunIPv4InterfaceAddress] = []
        var next = head
        while let current = next?.pointee {
            next = current.ifa_next
            if let address = try Self.interfaceAddress(from: current, on: name) {
                result.append(address)
            }
        }
        return result
    }

    func ipv6Addresses(matching local: HelperTunIPv6Value, on interface: HelperTunInterfaceIdentity) throws
        -> [HelperTunIPv6AddressEntry]
    {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { throw ipv6SystemFault("getifaddrs", errno: errno) }
        defer { freeifaddrs(head) }
        var entries: [HelperTunIPv6AddressEntry] = []
        var next = head
        while let entry = next?.pointee {
            next = entry.ifa_next
            if let address = try Self.ipv6AddressEntry(from: entry, matching: local, on: interface) {
                entries.append(address)
            }
        }
        return entries
    }

    static func interfaceAddress(from entry: ifaddrs, on name: String) throws
        -> HelperTunIPv4InterfaceAddress?
    {
        guard let namePointer = entry.ifa_name, String(cString: namePointer) == name,
            socketAddressFamily(entry.ifa_addr) == UInt8(AF_INET)
        else { return nil }
        guard entry.ifa_flags & UInt32(IFF_POINTOPOINT) != 0,
            let local = readIPv4(entry.ifa_addr), let peer = readIPv4(entry.ifa_dstaddr),
            let maskAddress = entry.ifa_netmask
        else { throw tunNetworkFault(.recoveryBlocked, "Incomplete IPv4 point-to-point address readback") }

        let maskSize = Int(UnsafeRawPointer(maskAddress).load(as: UInt8.self))
        let maskBytes = UnsafeRawBufferPointer(start: maskAddress, count: maskSize)
        guard let mask = readNetmask(in: maskBytes, offset: 0, size: maskSize) else {
            throw tunNetworkFault(.recoveryBlocked, "Invalid IPv4 interface netmask readback")
        }
        return .init(local: local, peer: peer, netmask: mask)
    }

    static func ipv6AddressEntry(
        from entry: ifaddrs, matching local: HelperTunIPv6Value, on interface: HelperTunInterfaceIdentity
    ) throws -> HelperTunIPv6AddressEntry? {
        guard let namePointer = entry.ifa_name, String(cString: namePointer) == interface.name,
            let source = entry.ifa_addr, source.pointee.sa_family == AF_INET6
        else { return nil }
        let srcBytes = UnsafeRawBufferPointer(start: source, count: Int(source.pointee.sa_len))
        guard let observed = HelperTunIPv6Sockaddr.address(in: srcBytes, on: interface.index) else {
            throw tunNetworkFault(.recoveryBlocked, "Invalid IPv6 interface address readback")
        }
        guard observed == local else { return nil }
        guard entry.ifa_flags & UInt32(IFF_POINTOPOINT) != 0, let mask = entry.ifa_netmask else {
            throw tunNetworkFault(.recoveryBlocked, "Invalid IPv6 point-to-point netmask readback")
        }
        let maskBytes = UnsafeRawBufferPointer(start: mask, count: Int(mask.pointee.sa_len))
        guard let prefixLength = HelperTunIPv6Sockaddr.prefixLength(in: maskBytes) else {
            throw tunNetworkFault(.recoveryBlocked, "Invalid IPv6 point-to-point netmask readback")
        }

        var peer: HelperTunIPv6Value?
        if let destination = entry.ifa_dstaddr, destination.pointee.sa_len >= 2,
            destination.pointee.sa_family != AF_UNSPEC
        {
            let dstBytes = UnsafeRawBufferPointer(start: destination, count: Int(destination.pointee.sa_len))
            guard let address = HelperTunIPv6Sockaddr.address(in: dstBytes, on: interface.index) else {
                throw tunNetworkFault(.recoveryBlocked, "Invalid IPv6 point-to-point peer readback")
            }
            if address.value != 0 { peer = address }
        }
        return .init(prefixLength: prefixLength, peer: peer)
    }

    func dumpRouteTable() throws -> [UInt8] {
        try DarwinRouteSocket.dumpRouteTable(
            family: AF_INET,
            label: "IPv4",
            systemFault: { networkSystemFault($0, errno: $1) })
    }

    func dumpIPv6RouteTable() throws -> [UInt8] {
        try DarwinRouteSocket.dumpRouteTable(
            family: AF_INET6,
            label: "IPv6",
            systemFault: { ipv6SystemFault($0, errno: $1) })
    }

    func add(_ change: HelperTunNetworkChange, on interface: HelperTunInterfaceIdentity) throws {
        switch change {
        case .address(let address):
            var request = ifaliasreq()
            copyName(interface.name, into: &request.ifra_name)
            request.ifra_addr = toSockaddr(socketAddress(address.local))
            request.ifra_broadaddr = toSockaddr(socketAddress(address.peer))
            request.ifra_mask = toSockaddr(socketAddress(address.netmask))
            try withSocket(PF_INET, SOCK_DGRAM, 0) { descriptor in
                guard Darwin.ioctl(descriptor, DarwinIoctl.write("i", 26, ifaliasreq.self), &request) == 0
                else {
                    throw networkSystemFault("ioctl(SIOCAIFADDR)", errno: errno)
                }
            }
        case .route(let route):
            try withRouteSocket(family: AF_INET) { descriptor in
                try Self.writeRoute(route, on: interface, type: RTM_ADD, seq: 1, descriptor: descriptor)
            }
        case .ipv6(.address(let address)):
            var request = Self.ipv6AddressRequest(address, on: interface)
            try DarwinRouteSocket.withSocket(
                PF_INET6, SOCK_DGRAM, 0, faultOnError: { ipv6SystemFault($0, errno: $1) }
            ) { descriptor in
                guard Darwin.ioctl(descriptor, DarwinIoctl.write("i", 26, in6_aliasreq.self), &request) == 0
                else {
                    throw ipv6AddFault("ioctl(SIOCAIFADDR_IN6)", errno: errno)
                }
            }
        case .ipv6(.route(let route)):
            try withRouteSocket(family: AF_INET6) { descriptor in
                try Self.writeIPv6Route(route, on: interface, type: RTM_ADD, seq: 1, descriptor: descriptor)
            }
        }
    }

    func delete(_ change: HelperTunNetworkChange, on interface: HelperTunInterfaceIdentity) throws {
        switch change {
        case .address(let address):
            var request = ifreq()
            copyName(interface.name, into: &request.ifr_name)
            request.ifr_ifru.ifru_addr = toSockaddr(socketAddress(address.local))
            try withSocket(PF_INET, SOCK_DGRAM, 0) { descriptor in
                guard Darwin.ioctl(descriptor, DarwinIoctl.write("i", 25, ifreq.self), &request) == 0 else {
                    throw networkSystemFault("ioctl(SIOCDIFADDR)", errno: errno)
                }
            }
        case .route(let route):
            try withRouteSocket(family: AF_INET) { descriptor in
                try Self.writeRoute(route, on: interface, type: RTM_DELETE, seq: 1, descriptor: descriptor)
            }
        case .ipv6(.address(let address)):
            var request = in6_ifreq()
            copyName(interface.name, into: &request.ifr_name)
            request.ifr_ifru.ifru_addr = address.local.socketAddress(scopedTo: interface.index)
            try DarwinRouteSocket.withSocket(
                PF_INET6, SOCK_DGRAM, 0, faultOnError: { ipv6SystemFault($0, errno: $1) }
            ) { descriptor in
                guard Darwin.ioctl(descriptor, DarwinIoctl.write("i", 25, in6_ifreq.self), &request) == 0
                else {
                    throw ipv6SystemFault("ioctl(SIOCDIFADDR_IN6)", errno: errno)
                }
            }
        case .ipv6(.route(let route)):
            try withRouteSocket(family: AF_INET6) { descriptor in
                try Self.writeIPv6Route(
                    route, on: interface, type: RTM_DELETE, seq: 1, descriptor: descriptor)
            }
        }
    }

    static func ipv6AddressRequest(
        _ address: HelperTunIPv6InterfaceAddress, on interface: HelperTunInterfaceIdentity
    ) -> in6_aliasreq {
        var request = in6_aliasreq()
        copyName(interface.name, into: &request.ifra_name)
        request.ifra_addr = address.local.socketAddress(scopedTo: interface.index)
        request.ifra_prefixmask = HelperTunIPv6Value.netmask(address.prefixLength).socketAddress
        if let peer = address.peer {
            request.ifra_broadaddr = peer.socketAddress(scopedTo: interface.index)
        }
        request.ifra_flags = IN6_IFF_NODAD | IN6_IFF_SECURED
        request.ifra_lifetime.ia6t_vltime = UInt32.max
        request.ifra_lifetime.ia6t_pltime = UInt32.max
        return request
    }

    func applyBatch(
        _ changes: [HelperTunNetworkChange],
        on interface: HelperTunInterfaceIdentity,
        written: inout [HelperTunNetworkChange]
    ) throws {
        var seq: Int32 = 1
        let needRouteSocket = changes.contains {
            switch $0 {
            case .route, .ipv6(.route): true
            default: false
            }
        }
        if !needRouteSocket {
            for change in changes {
                try add(change, on: interface)
                written.append(change)
            }
            try ensureInterfaceUp(on: interface.name)
            return
        }

        try withRouteSocket(family: AF_UNSPEC) { routeFD in
            for change in changes {
                try recordAdd(change, on: interface, written: &written) {
                    switch change {
                    case .address, .ipv6(.address):
                        try add(change, on: interface)
                    case .route(let r4):
                        try Self.writeRoute(r4, on: interface, type: RTM_ADD, seq: seq, descriptor: routeFD)
                    case .ipv6(.route(let r6)):
                        try Self.writeIPv6Route(
                            r6, on: interface, type: RTM_ADD, seq: seq, descriptor: routeFD)
                    }
                }
                seq &+= 1
            }
        }
        try ensureInterfaceUp(on: interface.name)
    }

    func rollbackBatch(
        _ changes: inout [HelperTunNetworkChange],
        on interface: HelperTunInterfaceIdentity
    ) throws {
        var seq: Int32 = 1
        try withRouteSocket(family: AF_UNSPEC) { routeFD in
            while let item = changes.last {
                switch item {
                case .address, .ipv6(.address):
                    try delete(item, on: interface)
                case .route(let r4):
                    try Self.writeRoute(r4, on: interface, type: RTM_DELETE, seq: seq, descriptor: routeFD)
                    seq &+= 1
                case .ipv6(.route(let r6)):
                    try Self.writeIPv6Route(
                        r6, on: interface, type: RTM_DELETE, seq: seq, descriptor: routeFD)
                    seq &+= 1
                }
                changes.removeLast()
            }
        }
    }

    private static func writeRoute(
        _ route: HelperTunIPv4Route,
        on interface: HelperTunInterfaceIdentity,
        type: Int32,
        seq: Int32,
        descriptor: Int32
    ) throws {
        let (count, expectedCount) = HelperTunRouteMessages.withEncodedRequest(
            route, index: UInt16(interface.index), type: type, seq: seq
        ) { buffer in
            (Darwin.write(descriptor, buffer.baseAddress, buffer.count), buffer.count)
        }
        guard count >= 0 else {
            let failure = errno
            if type == RTM_ADD && failure == EEXIST {
                throw tunNetworkFault(.resourceOccupied, "The IPv4 route already exists")
            }
            if type == RTM_DELETE && failure == ESRCH { return }
            throw networkSystemFault(
                type == RTM_ADD ? "write(RTM_ADD)" : "write(RTM_DELETE)", errno: failure)
        }
        guard count == expectedCount else {
            throw tunNetworkFault(.recoveryBlocked, "Darwin returned a short route message write")
        }
    }

    private static func writeIPv6Route(
        _ route: HelperTunIPv6Route,
        on interface: HelperTunInterfaceIdentity,
        type: Int32,
        seq: Int32,
        descriptor: Int32
    ) throws {
        let (count, expectedCount) = HelperTunRouteMessages.withEncodedIPv6Request(
            route, index: UInt16(interface.index), type: type, seq: seq
        ) { buffer in
            (Darwin.write(descriptor, buffer.baseAddress, buffer.count), buffer.count)
        }
        guard count >= 0 else {
            let failure = errno
            if type == RTM_ADD {
                throw ipv6AddFault("write(RTM_ADD IPv6)", errno: failure)
            }
            if type == RTM_DELETE && failure == ESRCH { return }
            throw ipv6SystemFault("write(RTM_DELETE IPv6)", errno: failure)
        }
        guard count == expectedCount else {
            throw tunNetworkFault(.recoveryBlocked, "Darwin returned a short IPv6 route write")
        }
    }

    private func withSocket(_ family: Int32, _ type: Int32, _ proto: Int32, body: (Int32) throws -> Void)
        throws
    {
        try DarwinRouteSocket.withSocket(
            family, type, proto, faultOnError: { networkSystemFault($0, errno: $1) }, body: body)
    }

    private func withRouteSocket(family: Int32, body: (Int32) throws -> Void) throws {
        try DarwinRouteSocket.withSocket(
            PF_ROUTE, SOCK_RAW, family,
            disableRouteLoopback: true,
            faultOnError: { networkSystemFault($0, errno: $1) },
            body: body)
    }
}

enum HelperTunRouteMessages {
    private static func linkAddress(index: UInt16) -> sockaddr_dl {
        var link = sockaddr_dl()
        link.sdl_len = UInt8(MemoryLayout<sockaddr_dl>.size)
        link.sdl_family = UInt8(AF_LINK)
        link.sdl_index = index
        return link
    }

    /// Encodes a BSD direct interface route (`AF_LINK` `sockaddr_dl` gateway, no `RTF_GATEWAY`) on stack (`[1.6]`).
    static func withEncodedRequest<R>(
        _ route: HelperTunIPv4Route,
        index: UInt16,
        type: Int32,
        seq: Int32 = 1,
        body: (UnsafeRawBufferPointer) throws -> R
    ) rethrows -> R {
        try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 256) { buf in
            let rawBuf = UnsafeMutableRawBufferPointer(buf)
            let hdrSize = MemoryLayout<rt_msghdr>.size
            var offset = hdrSize
            func put<T>(_ value: T) {
                withUnsafeBytes(of: value) { src in
                    UnsafeMutableRawBufferPointer(rebasing: rawBuf[offset..<(offset + src.count)])
                        .copyBytes(from: src)
                    offset += src.count
                }
            }
            put(socketAddress(route.destination.rawAddress))
            put(linkAddress(index: index))
            if route.destination.length < 32 {
                put(socketAddress(route.destination.netmask))
            }
            if type == RTM_ADD {
                put(linkAddress(index: index))
                put(socketAddress(route.gateway))
            }

            var header = rt_msghdr()
            header.rtm_msglen = UInt16(offset)
            header.rtm_version = UInt8(RTM_VERSION)
            header.rtm_type = UInt8(type)
            header.rtm_index = index
            header.rtm_flags = route.flags
            header.rtm_addrs = RTA_DST | RTA_GATEWAY
            if route.destination.length < 32 { header.rtm_addrs |= RTA_NETMASK }
            if type == RTM_ADD { header.rtm_addrs |= RTA_IFP | RTA_IFA }
            header.rtm_seq = seq
            withUnsafeBytes(of: header) { src in
                UnsafeMutableRawBufferPointer(rebasing: rawBuf[0..<hdrSize]).copyBytes(from: src)
            }
            return try body(UnsafeRawBufferPointer(rebasing: rawBuf[0..<offset]))
        }
    }

    static func request(_ route: HelperTunIPv4Route, index: UInt16, type: Int32, seq: Int32 = 1) -> [UInt8] {
        withEncodedRequest(route, index: index, type: type, seq: seq) { Array($0) }
    }

    static func withEncodedIPv6Request<R>(
        _ route: HelperTunIPv6Route,
        index: UInt16,
        type: Int32,
        seq: Int32 = 1,
        body: (UnsafeRawBufferPointer) throws -> R
    ) rethrows -> R {
        try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 256) { buf in
            let rawBuf = UnsafeMutableRawBufferPointer(buf)
            let hdrSize = MemoryLayout<rt_msghdr>.size
            var offset = hdrSize
            func put<T>(_ value: T) {
                withUnsafeBytes(of: value) { src in
                    UnsafeMutableRawBufferPointer(rebasing: rawBuf[offset..<(offset + src.count)])
                        .copyBytes(from: src)
                    offset += src.count
                }
            }
            put(route.network.socketAddress(scopedTo: UInt32(index)))
            put(linkAddress(index: index))
            if route.prefixLength < 128 {
                put(HelperTunIPv6Value.netmask(route.prefixLength).socketAddress)
            }
            if type == RTM_ADD {
                put(linkAddress(index: index))
                put(route.nextHop.socketAddress(scopedTo: UInt32(index)))
            }

            var header = rt_msghdr()
            header.rtm_msglen = UInt16(offset)
            header.rtm_version = UInt8(RTM_VERSION)
            header.rtm_type = UInt8(type)
            header.rtm_index = index
            header.rtm_flags = route.flags
            header.rtm_addrs = RTA_DST | RTA_GATEWAY
            if route.prefixLength < 128 { header.rtm_addrs |= RTA_NETMASK }
            if type == RTM_ADD { header.rtm_addrs |= RTA_IFP | RTA_IFA }
            header.rtm_seq = seq
            withUnsafeBytes(of: header) { src in
                UnsafeMutableRawBufferPointer(rebasing: rawBuf[0..<hdrSize]).copyBytes(from: src)
            }
            return try body(UnsafeRawBufferPointer(rebasing: rawBuf[0..<offset]))
        }
    }

    static func ipv6Request(_ route: HelperTunIPv6Route, index: UInt16, type: Int32, seq: Int32 = 1)
        -> [UInt8]
    {
        withEncodedIPv6Request(route, index: index, type: type, seq: seq) { Array($0) }
    }

    /// The first requested address at or above a network is sufficient to test containment.
    /// Keep one address per request instead of materializing every possible IPv6 ancestor.
    private static func containsTarget<Address: FixedWidthInteger>(
        network: Address, mask: Address, sorted: [Address]
    ) -> Bool {
        var low = 0
        var high = sorted.count
        while low < high {
            let middle = low + (high - low) / 2
            if sorted[middle] < network { low = middle + 1 } else { high = middle }
        }
        return low < sorted.count && (sorted[low] & mask) == network
    }

    static func index(
        in bytes: ArraySlice<UInt8>,
        onlyPrefixes: Set<TunIPv4Prefix>? = nil,
        includeConflictingRoutes: Bool = false
    ) throws -> [TunIPv4Prefix: [HelperTunRouteEntry]] {
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            var table: [TunIPv4Prefix: [HelperTunRouteEntry]] = [:]
            let targets = includeConflictingRoutes ? onlyPrefixes?.map(\.rawAddress).sorted() ?? [] : []
            let headerLength = MemoryLayout<rt_msghdr2>.size
            if let onlyPrefixes {
                table.reserveCapacity(min(onlyPrefixes.count + 4, raw.count / headerLength))
            }
            while offset < raw.count {
                guard raw.count - offset >= headerLength else { throw invalidRouteSnapshot("IPv4") }
                let header = raw.loadUnaligned(fromByteOffset: offset, as: rt_msghdr2.self)
                let length = Int(header.rtm_msglen)
                guard length >= headerLength, length <= raw.count - offset else {
                    throw invalidRouteSnapshot("IPv4")
                }
                let end = offset + length
                guard header.rtm_version == RTM_VERSION,
                    header.rtm_type == RTM_GET2,
                    (header.rtm_flags & RTF_WASCLONED) == 0,
                    (header.rtm_flags & RTF_UP) != 0,
                    (header.rtm_flags & RTF_IFSCOPE) == 0
                else {
                    offset = end
                    continue
                }
                var cursor = offset + headerLength
                var destination: UInt32?
                var mask: UInt32?
                var gateway: UInt32?
                var malformedEntry = false
                for slot in 0..<RTAX_MAX where header.rtm_addrs & (1 << slot) != 0 {
                    guard cursor < end else {
                        malformedEntry = true
                        break
                    }
                    let size = Int(raw[cursor])
                    let padded = max(4, (size + 3) & ~3)
                    guard padded <= end - cursor else {
                        malformedEntry = true
                        break
                    }
                    switch slot {
                    case RTAX_DST: destination = address(in: raw, offset: cursor, size: size)
                    case RTAX_GATEWAY: gateway = address(in: raw, offset: cursor, size: size)
                    case RTAX_IFA where gateway == nil && header.rtm_flags & RTF_STATIC != 0:
                        // Direct static routes use AF_LINK for the gateway and carry the bound IP in RTA_IFA.
                        gateway = address(in: raw, offset: cursor, size: size)
                    case RTAX_NETMASK: mask = readNetmask(in: raw, offset: cursor, size: size)
                    default: break
                    }
                    cursor += padded
                }
                if malformedEntry {
                    offset = end
                    continue
                }
                if header.rtm_flags & RTF_HOST != 0 { mask = UInt32.max }
                if let destination, let mask, let prefixLen = prefixLength(forMask: mask),
                    let prefix = TunIPv4Prefix(rawAddress: destination & mask, length: prefixLen),
                    onlyPrefixes == nil
                        || onlyPrefixes!.contains(prefix)
                        || (includeConflictingRoutes && prefixLen <= 4)
                        || containsTarget(network: prefix.rawAddress, mask: mask, sorted: targets)
                {
                    table[prefix, default: []].append(
                        .init(interfaceIndex: header.rtm_index, gateway: gateway, flags: header.rtm_flags))
                }
                offset = end
            }
            return table
        }
    }

    static func entries(in bytes: ArraySlice<UInt8>, matching prefix: TunIPv4Prefix) throws
        -> [HelperTunRouteEntry]
    {
        try index(in: bytes, onlyPrefixes: [prefix])[prefix] ?? []
    }

    static func ipv6Index(
        in bytes: ArraySlice<UInt8>,
        interfaceIndex: UInt16? = nil,
        onlyKeys: Set<HelperTunIPv6RouteKey>? = nil,
        includeConflictingRoutes: Bool = false
    ) throws -> [HelperTunIPv6RouteKey: [HelperTunIPv6RouteEntry]] {
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            var table: [HelperTunIPv6RouteKey: [HelperTunIPv6RouteEntry]] = [:]
            let targets = includeConflictingRoutes ? onlyKeys?.map(\.network.value).sorted() ?? [] : []
            let headerLength = MemoryLayout<rt_msghdr2>.size
            if let onlyKeys {
                table.reserveCapacity(min(onlyKeys.count + 4, raw.count / headerLength))
            }
            while offset < raw.count {
                guard raw.count - offset >= headerLength else { throw invalidRouteSnapshot("IPv6") }
                let header = raw.loadUnaligned(fromByteOffset: offset, as: rt_msghdr2.self)
                let length = Int(header.rtm_msglen)
                guard length >= headerLength, length <= raw.count - offset else {
                    throw invalidRouteSnapshot("IPv6")
                }
                let end = offset + length
                guard header.rtm_version == RTM_VERSION,
                    header.rtm_type == RTM_GET2,
                    (header.rtm_flags & RTF_WASCLONED) == 0,
                    (header.rtm_flags & RTF_UP) != 0
                else {
                    offset = end
                    continue
                }
                let isForeignScoped =
                    (header.rtm_flags & RTF_IFSCOPE != 0)
                    && (interfaceIndex.map { header.rtm_index != $0 } ?? true)
                if !isForeignScoped,
                    let entry = decodeIPv6(
                        header, body: .init(rebasing: raw[(offset + headerLength)..<end]))
                {
                    let key = HelperTunIPv6RouteKey(
                        network: entry.destination, prefixLength: entry.prefixLength)
                    if onlyKeys == nil
                        || onlyKeys!.contains(key)
                        || (includeConflictingRoutes && entry.prefixLength <= 4)
                        || containsTarget(
                            network: key.network.value,
                            mask: HelperTunIPv6Value.netmask(entry.prefixLength).value, sorted: targets)
                    {
                        table[key, default: []].append(entry.route)
                    }
                }
                offset = end
            }
            return table
        }
    }

    static func ipv6Entries(
        in bytes: ArraySlice<UInt8>, matching route: HelperTunIPv6Route, interfaceIndex: UInt16? = nil
    ) throws -> [HelperTunIPv6RouteEntry] {
        let table = try ipv6Index(in: bytes, interfaceIndex: interfaceIndex, onlyKeys: [route.key])
        return (table[route.key] ?? []).filter {
            !route.network.isScoped || interfaceIndex == nil || $0.scope == interfaceIndex.map(UInt32.init)
        }
    }

    private static func decodeIPv6(_ header: rt_msghdr2, body: UnsafeRawBufferPointer) -> (
        destination: HelperTunIPv6Value,
        prefixLength: UInt8,
        route: HelperTunIPv6RouteEntry
    )? {
        var cursor = 0
        var destination: HelperTunIPv6Sockaddr.Endpoint?
        var gateway: HelperTunIPv6Value?
        var prefixLength: UInt8?
        for slot in 0..<RTAX_MAX where header.rtm_addrs & (1 << slot) != 0 {
            guard cursor < body.count else { return nil }
            let size = Int(body[cursor])
            let padded = max(4, (size + 3) & ~3)
            guard padded <= body.count - cursor else { return nil }
            let address = UnsafeRawBufferPointer(rebasing: body[cursor..<(cursor + size)])
            switch slot {
            case RTAX_DST:
                destination = HelperTunIPv6Sockaddr.endpoint(
                    in: address, defaultScope: UInt32(header.rtm_index))
            case RTAX_GATEWAY:
                gateway = HelperTunIPv6Sockaddr.address(in: address, on: UInt32(header.rtm_index))
            case RTAX_IFA where gateway == nil && header.rtm_flags & RTF_STATIC != 0:
                gateway = HelperTunIPv6Sockaddr.address(in: address, on: UInt32(header.rtm_index))
            case RTAX_NETMASK:
                guard let length = HelperTunIPv6Sockaddr.prefixLength(in: address) else { return nil }
                prefixLength = length
            default: break
            }
            cursor += padded
        }
        guard cursor <= body.count, let destination else { return nil }
        if header.rtm_flags & RTF_HOST != 0 { prefixLength = 128 }
        guard let prefixLength else { return nil }
        return (
            destination.value.masked(to: prefixLength),
            prefixLength,
            .init(
                interfaceIndex: header.rtm_index,
                gateway: gateway,
                flags: header.rtm_flags,
                scope: destination.scope)
        )
    }

    private static func prefixLength(forMask mask: UInt32) -> UInt8? {
        if mask == 0 { return 0 }
        let inverted = ~mask
        guard (inverted & (inverted &+ 1)) == 0 else { return nil }
        return UInt8(32 - mask.trailingZeroBitCount)
    }

    private static func append<T>(_ address: T, to bytes: inout [UInt8]) {
        withUnsafeBytes(of: address) { bytes.append(contentsOf: $0) }
    }

    private static func address(in bytes: UnsafeRawBufferPointer, offset: Int, size: Int) -> UInt32? {
        guard size >= 8, bytes[offset + 1] == UInt8(AF_INET) else { return nil }
        return UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self))
    }
}

private enum HelperTunIPv6Sockaddr {
    struct Endpoint {
        let value: HelperTunIPv6Value
        let scope: UInt32?
    }

    static func endpoint(in bytes: UnsafeRawBufferPointer, defaultScope: UInt32) -> Endpoint? {
        guard bytes.count == MemoryLayout<sockaddr_in6>.size, bytes[1] == AF_INET6 else { return nil }
        let address = HelperTunIPv6Value(
            UInt128(bigEndian: bytes.loadUnaligned(fromByteOffset: 8, as: UInt128.self)))
        let explicitScope = bytes.loadUnaligned(fromByteOffset: 24, as: UInt32.self)
        guard address.isScoped else {
            return .init(value: address, scope: explicitScope == 0 ? nil : explicitScope)
        }
        let embedded = UInt32(address.embeddedScope)
        guard explicitScope == 0 || embedded == 0 || explicitScope == embedded else { return nil }
        let scope = explicitScope != 0 ? explicitScope : embedded != 0 ? embedded : defaultScope
        return .init(value: address.removingEmbeddedScope, scope: scope)
    }

    static func address(in bytes: UnsafeRawBufferPointer, on index: UInt32) -> HelperTunIPv6Value? {
        guard let endpoint = endpoint(in: bytes, defaultScope: index),
            endpoint.scope == nil || endpoint.scope == index
        else { return nil }
        return endpoint.value
    }

    static func prefixLength(in bytes: UnsafeRawBufferPointer) -> UInt8? {
        if bytes.count == 0 { return 0 }
        guard bytes.count >= 2,
            bytes.count <= MemoryLayout<sockaddr_in6>.size,
            [UInt8(AF_UNSPEC), UInt8(AF_INET6), UInt8.max].contains(bytes[1])
        else { return nil }
        if bytes.count <= 8 { return 0 }
        let maskBytes = bytes.dropFirst(8).prefix(16)
        var length: UInt8 = 0
        var reachedZero = false
        for byte in maskBytes {
            for shift in (0..<8).reversed() {
                if byte & (1 << shift) == 0 {
                    reachedZero = true
                } else {
                    guard !reachedZero else { return nil }
                    length += 1
                }
            }
        }
        return length
    }
}

private func readNetmask(in bytes: UnsafeRawBufferPointer, offset: Int, size: Int) -> UInt32? {
    if size == 0 { return 0 }
    guard size >= 2, [UInt8(AF_UNSPEC), UInt8(AF_INET), UInt8.max].contains(bytes[offset + 1]) else {
        return nil
    }
    var value: UInt32 = 0
    for byte in 4..<max(4, min(8, size)) {
        value |= UInt32(bytes[offset + byte]) << ((7 - byte) * 8)
    }
    return value
}

private func invalidRouteSnapshot(_ label: String) -> HelperFault {
    tunNetworkFault(.recoveryBlocked, "Invalid Darwin \(label) route snapshot")
}

private func socketAddress(_ address: UInt32) -> sockaddr_in {
    var value = sockaddr_in()
    value.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    value.sin_family = sa_family_t(AF_INET)
    value.sin_addr.s_addr = address.bigEndian
    return value
}

private func toSockaddr(_ sin: sockaddr_in) -> sockaddr {
    var out = sockaddr()
    withUnsafeMutableBytes(of: &out) { dst in
        withUnsafeBytes(of: sin) { src in
            dst.copyBytes(from: src.prefix(dst.count))
        }
    }
    return out
}

private func readIPv4(_ address: UnsafeMutablePointer<sockaddr>?) -> UInt32? {
    guard let address, socketAddressFamily(address) == UInt8(AF_INET),
        Int(UnsafeRawPointer(address).load(as: UInt8.self)) >= MemoryLayout<sockaddr_in>.size
    else { return nil }
    let value = UnsafeRawPointer(address).loadUnaligned(as: sockaddr_in.self)
    return UInt32(bigEndian: value.sin_addr.s_addr)
}

private func socketAddressFamily(_ address: UnsafeMutablePointer<sockaddr>?) -> UInt8? {
    guard let address else { return nil }
    let bytes = UnsafeRawPointer(address)
    guard bytes.load(as: UInt8.self) >= 2 else { return nil }
    return bytes.load(fromByteOffset: 1, as: UInt8.self)
}

func copyName<T>(_ name: String, into bytes: inout T) {
    withUnsafeMutableBytes(of: &bytes) { buffer in
        guard buffer.count > 0 else { return }
        buffer.initializeMemory(as: UInt8.self, repeating: 0)
        let utf8 = Array(name.utf8.prefix(buffer.count - 1))
        for (i, byte) in utf8.enumerated() {
            buffer[i] = byte
        }
    }
}

private func networkSystemFault(_ operation: String, errno: Int32) -> HelperFault {
    let code: HelperFaultCode = errno == EPERM || errno == EACCES ? .permissionDenied : .io
    return tunNetworkFault(code, "\(operation) failed (errno \(errno))")
}

private func ipv6AddFault(_ operation: String, errno: Int32) -> HelperFault {
    if errno == EEXIST { return tunNetworkFault(.resourceOccupied, "The IPv6 TUN entry already exists") }
    return ipv6SystemFault(operation, errno: errno)
}

private func ipv6SystemFault(_ operation: String, errno: Int32) -> HelperFault {
    tunNetworkFault(.recoveryBlocked, "\(operation) failed with POSIX error \(errno)")
}
