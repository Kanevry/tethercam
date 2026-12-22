// SPDX-License-Identifier: MIT
// WiFiDiscovery.swift
// TetherCam for macOS: discovers iPhones advertising `_tethercam._tcp` over Bonjour
// and resolves their IPv4/IPv6 addresses for TCP connection.

import Darwin
import Foundation

/// One iPhone discovered on the local network via Bonjour (`_tethercam._tcp`).
public struct WiFiDevice: Equatable, Sendable, Identifiable {
    public var id: String { name }
    public var name: String
    public var host: String
    public var port: UInt16

    public init(name: String, host: String, port: UInt16) {
        self.name = name
        self.host = host
        self.port = port
    }
}

/// Discovers `_tethercam._tcp.` services on the local network using `NetServiceBrowser`
/// on a dedicated RunLoop thread so it works identically in GUI apps and headless/CLI runs.
public final class WiFiDiscovery: NSObject, @unchecked Sendable {
    public static let serviceType = "_tethercam._tcp."
    public static let shared = WiFiDiscovery()

    public var onDevicesChanged: (@Sendable ([WiFiDevice]) -> Void)?

    private let lock = NSLock()
    private var running = false
    private var thread: Thread?
    private var runLoop: RunLoop?
    private var browser: NetServiceBrowser?
    private var pendingServices: [String: NetService] = [:]
    private var resolvedDevices: [String: WiFiDevice] = [:]

    public var devices: [WiFiDevice] {
        lock.lock()
        defer { lock.unlock() }
        return resolvedDevices.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func start() {
        lock.lock()
        if running {
            lock.unlock()
            return
        }
        running = true
        let ready = DispatchSemaphore(value: 0)
        let t = Thread { [weak self] in
            guard let self else {
                ready.signal()
                return
            }
            let rl = RunLoop.current
            let b = NetServiceBrowser()
            b.delegate = self
            self.lock.lock()
            self.runLoop = rl
            self.browser = b
            let stillRunning = self.running
            self.lock.unlock()
            ready.signal()

            guard stillRunning else { return }
            b.searchForServices(ofType: Self.serviceType, inDomain: "local.")
            while self.isRunning {
                rl.run(mode: .default, before: Date(timeIntervalSinceNow: 0.25))
            }
            b.stop()
        }
        t.name = "TetherCam.WiFiDiscovery"
        thread = t
        lock.unlock()
        t.start()
        ready.wait()
    }

    public func stop() {
        lock.lock()
        guard running else {
            lock.unlock()
            return
        }
        running = false
        let rl = runLoop
        let b = browser
        let services = Array(pendingServices.values)
        pendingServices.removeAll()
        resolvedDevices.removeAll()
        browser = nil
        runLoop = nil
        thread = nil
        lock.unlock()

        if let rl {
            rl.perform {
                b?.stop()
                for s in services { s.stop() }
            }
        }
        onDevicesChanged?([])
    }

    private var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    private func notifyChanged() {
        let snapshot = devices
        onDevicesChanged?(snapshot)
    }

    /// Extracts the best numeric IP string from resolved `NetService.addresses`,
    /// preferring IPv4 over link-local/IPv6 so POSIX `connect()` works reliably.
    static func preferredHost(from addresses: [Data], fallbackHostName: String?) -> String? {
        var ipv4: String?
        var ipv6: String?
        for data in addresses {
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                let sa = base.assumingMemoryBound(to: sockaddr.self)
                switch Int32(sa.pointee.sa_family) {
                case AF_INET:
                    var addr = base.assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
                    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                        ipv4 = ipv4 ?? String(cString: buf)
                    }
                case AF_INET6:
                    var addr = base.assumingMemoryBound(to: sockaddr_in6.self).pointee.sin6_addr
                    var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    if inet_ntop(AF_INET6, &addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil {
                        let candidate = String(cString: buf)
                        // Skip link-local fe80:: without zone id since getaddrinfo needs %ifname.
                        if !candidate.hasPrefix("fe80:") {
                            ipv6 = ipv6 ?? candidate
                        }
                    }
                default:
                    break
                }
            }
        }
        if let ipv4 { return ipv4 }
        if let ipv6 { return ipv6 }
        return fallbackHostName
    }
}

extension WiFiDiscovery: NetServiceBrowserDelegate {
    public func netServiceBrowser(_ browser: NetServiceBrowser,
                                  didFind service: NetService,
                                  moreComing: Bool) {
        lock.lock()
        guard running else {
            lock.unlock()
            return
        }
        pendingServices[service.name] = service
        lock.unlock()

        service.delegate = self
        service.resolve(withTimeout: 5.0)
    }

    public func netServiceBrowser(_ browser: NetServiceBrowser,
                                  didRemove service: NetService,
                                  moreComing: Bool) {
        lock.lock()
        pendingServices.removeValue(forKey: service.name)?.stop()
        let removed = resolvedDevices.removeValue(forKey: service.name) != nil
        lock.unlock()
        if removed { notifyChanged() }
    }
}

extension WiFiDiscovery: NetServiceDelegate {
    public func netServiceDidResolveAddress(_ sender: NetService) {
        let port = sender.port > 0 ? UInt16(sender.port) : Endpoint.iucmPort
        guard let host = Self.preferredHost(from: sender.addresses ?? [],
                                            fallbackHostName: sender.hostName) else {
            return
        }
        let dev = WiFiDevice(name: sender.name, host: host, port: port)
        lock.lock()
        guard running else {
            lock.unlock()
            return
        }
        let changed = resolvedDevices[sender.name] != dev
        resolvedDevices[sender.name] = dev
        lock.unlock()
        if changed { notifyChanged() }
    }

    public func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        lock.lock()
        pendingServices.removeValue(forKey: sender.name)
        lock.unlock()
    }
}
