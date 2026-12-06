// SystemMonitor.swift
// Menu bar monitor: CPU %, memory, and CPU/GPU/ANE power (watts) on Apple Silicon.
//
// Build:  swiftc -parse-as-library -O SystemMonitor.swift -o SystemMonitor
// Run:    ./SystemMonitor
// Requires macOS 13+ (MenuBarExtra) and Apple Silicon for power readings.

import SwiftUI
import Darwin
import IOKit

// MARK: - CPU usage

final class CPUSampler {
    private var prev: [Int32] = []

    /// Returns overall CPU usage in percent (0...100).
    func read() -> Double {
        var numCPU: natural_t = 0
        var info: processor_info_array_t?
        var count: mach_msg_type_number_t = 0
        let r = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &numCPU, &info, &count)
        guard r == KERN_SUCCESS, let info else { return 0 }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: info)),
                          vm_size_t(count) * vm_size_t(MemoryLayout<Int32>.stride))
        }

        let cur = Array(UnsafeBufferPointer(start: info, count: Int(count)))
        defer { prev = cur }
        guard prev.count == cur.count else { return 0 }

        let states = Int(CPU_STATE_MAX)
        var busy = 0.0, total = 0.0
        for cpu in 0..<Int(numCPU) {
            let base = cpu * states
            let user = Double(cur[base + Int(CPU_STATE_USER)] &- prev[base + Int(CPU_STATE_USER)])
            let sys  = Double(cur[base + Int(CPU_STATE_SYSTEM)] &- prev[base + Int(CPU_STATE_SYSTEM)])
            let nice = Double(cur[base + Int(CPU_STATE_NICE)] &- prev[base + Int(CPU_STATE_NICE)])
            let idle = Double(cur[base + Int(CPU_STATE_IDLE)] &- prev[base + Int(CPU_STATE_IDLE)])
            busy += user + sys + nice
            total += user + sys + nice + idle
        }
        return total > 0 ? busy / total * 100 : 0
    }
}

// MARK: - Memory

func readMemory() -> (used: Double, total: Double) {
    var stats = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
    let r = withUnsafeMutablePointer(to: &stats) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
        }
    }
    let total = Double(ProcessInfo.processInfo.physicalMemory)
    guard r == KERN_SUCCESS else { return (0, total) }
    let page = Double(vm_kernel_page_size)
    // Roughly matches Activity Monitor: app memory + wired + compressed
    let used = Double(stats.active_count + stats.wire_count + stats.compressor_page_count) * page
    return (used, total)
}

// MARK: - Power via IOReport (private API, Apple Silicon)

struct PowerReading { var cpu = 0.0, gpu = 0.0, ane = 0.0 }

final class PowerSampler {
    private typealias CopyInGroup = @convention(c) (CFString?, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFMutableDictionary>?
    private typealias CreateSub = @convention(c) (UnsafeRawPointer?, CFMutableDictionary, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>?, UInt64, CFTypeRef?) -> OpaquePointer?
    private typealias CreateSamples = @convention(c) (OpaquePointer, CFMutableDictionary?, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias CreateDelta = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias GetName = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
    private typealias GetUnit = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
    private typealias GetInt = @convention(c) (CFDictionary, Int32) -> Int64

    private var createSamples: CreateSamples?
    private var createDelta: CreateDelta?
    private var getName: GetName?
    private var getUnit: GetUnit?
    private var getInt: GetInt?

    private var sub: OpaquePointer?
    private var subbed: Unmanaged<CFMutableDictionary>?
    private var prev: CFDictionary?
    private var prevTime = Date()

    init() {
        guard let h = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW) else { return }
        func sym<T>(_ n: String, _ t: T.Type) -> T? {
            guard let p = dlsym(h, n) else { return nil }
            return unsafeBitCast(p, to: t)
        }
        guard
            let copyInGroup = sym("IOReportCopyChannelsInGroup", CopyInGroup.self),
            let createSub = sym("IOReportCreateSubscription", CreateSub.self)
        else { return }
        createSamples = sym("IOReportCreateSamples", CreateSamples.self)
        createDelta = sym("IOReportCreateSamplesDelta", CreateDelta.self)
        getName = sym("IOReportChannelGetChannelName", GetName.self)
        getUnit = sym("IOReportChannelGetUnitLabel", GetUnit.self)
        getInt = sym("IOReportSimpleGetIntegerValue", GetInt.self)

        guard let channels = copyInGroup("Energy Model" as CFString, nil, 0, 0, 0)?.takeRetainedValue() else { return }
        sub = createSub(nil, channels, &subbed, 0, nil)
        if let sub, let subbed, let s = createSamples?(sub, subbed.takeUnretainedValue(), nil) {
            prev = s.takeRetainedValue()
            prevTime = Date()
        }
    }

    /// Average watts since the previous call.
    func read() -> PowerReading? {
        guard let sub, let subbed, let createSamples, let createDelta,
              let getName, let getUnit, let getInt,
              let cur = createSamples(sub, subbed.takeUnretainedValue(), nil)?.takeRetainedValue()
        else { return nil }

        let now = Date()
        defer { prev = cur; prevTime = now }
        guard let p = prev, let delta = createDelta(p, cur, nil)?.takeRetainedValue() else { return nil }
        let dt = now.timeIntervalSince(prevTime)
        guard dt > 0.05 else { return nil }

        guard let channels = (delta as NSDictionary)["IOReportChannels"] as? [NSDictionary] else { return nil }

        var out = PowerReading()
        for ch in channels {
            let cf = ch as CFDictionary
            guard let name = getName(cf)?.takeUnretainedValue() as String? else { continue }
            let unit = (getUnit(cf)?.takeUnretainedValue() as String?) ?? "mJ"
            let raw = Double(getInt(cf, 0))
            let joules: Double
            switch unit.trimmingCharacters(in: .whitespaces) {
            case "mJ": joules = raw / 1e3
            case "uJ", "µJ": joules = raw / 1e6
            case "nJ": joules = raw / 1e9
            default: joules = raw / 1e3
            }
            let watts = joules / dt
            if name.hasSuffix("CPU Energy") { out.cpu += watts }
            else if name.hasSuffix("GPU Energy") { out.gpu += watts }
            else if name.hasPrefix("ANE") { out.ane += watts }
        }
        return out
    }
}

// MARK: - Temperature (private IOHID sensor API, Apple Silicon)

final class TempSampler {
    private typealias Create = @convention(c) (CFAllocator?) -> UnsafeMutableRawPointer?
    private typealias SetMatching = @convention(c) (UnsafeMutableRawPointer, CFDictionary) -> Int32
    private typealias CopyServices = @convention(c) (UnsafeMutableRawPointer) -> Unmanaged<CFArray>?
    private typealias CopyEvent = @convention(c) (UnsafeRawPointer, Int64, Int32, Int64) -> UnsafeMutableRawPointer?
    private typealias CopyProp = @convention(c) (UnsafeRawPointer, CFString) -> Unmanaged<CFTypeRef>?
    private typealias GetFloat = @convention(c) (UnsafeRawPointer, Int32) -> Double

    private var client: UnsafeMutableRawPointer?
    private var copyServices: CopyServices?
    private var copyEvent: CopyEvent?
    private var copyProp: CopyProp?
    private var getFloat: GetFloat?

    private let eventTypeTemperature: Int64 = 15
    private var temperatureField: Int32 { Int32(eventTypeTemperature << 16) }

    init() {
        guard let h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW) else { return }
        func sym<T>(_ n: String, _ t: T.Type) -> T? {
            guard let p = dlsym(h, n) else { return nil }
            return unsafeBitCast(p, to: t)
        }
        guard
            let create = sym("IOHIDEventSystemClientCreate", Create.self),
            let setMatching = sym("IOHIDEventSystemClientSetMatching", SetMatching.self)
        else { return }
        copyServices = sym("IOHIDEventSystemClientCopyServices", CopyServices.self)
        copyEvent = sym("IOHIDServiceClientCopyEvent", CopyEvent.self)
        copyProp = sym("IOHIDServiceClientCopyProperty", CopyProp.self)
        getFloat = sym("IOHIDEventGetFloatValue", GetFloat.self)

        guard let c = create(kCFAllocatorDefault) else { return }
        client = c
        let matching: [String: Any] = ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5]
        _ = setMatching(c, matching as CFDictionary)
    }

    /// Hottest CPU die sensor in °C, or nil if unavailable.
    func readCPU() -> Double? {
        guard let client, let copyServices, let copyEvent, let copyProp, let getFloat,
              let services = copyServices(client)?.takeRetainedValue() as? [AnyObject]
        else { return nil }

        var dieTemps: [Double] = []
        var anyTemps: [Double] = []
        for svc in services {
            let ptr = UnsafeRawPointer(Unmanaged.passUnretained(svc).toOpaque())
            guard let ev = copyEvent(ptr, eventTypeTemperature, 0, 0) else { continue }
            let value = getFloat(UnsafeRawPointer(ev), temperatureField)
            Unmanaged<AnyObject>.fromOpaque(ev).release()
            guard value > 5, value < 130 else { continue }

            let name = (copyProp(ptr, "Product" as CFString)?.takeRetainedValue() as? String) ?? ""
            anyTemps.append(value)
            if name.contains("tdie") || name.contains("MTR Temp") || name.contains("CPU") {
                dieTemps.append(value)
            }
        }
        return (dieTemps.isEmpty ? anyTemps : dieTemps).max()
    }
}

// MARK: - Battery (IOKit registry)

struct BatteryReading { var tempC: Double; var percent: Int; var charging: Bool }

func readBattery() -> BatteryReading? {
    let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
    guard svc != 0 else { return nil }
    defer { IOObjectRelease(svc) }

    var props: Unmanaged<CFMutableDictionary>?
    guard IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
          let d = props?.takeRetainedValue() as? [String: Any]
    else { return nil }

    let rawTemp = (d["Temperature"] as? NSNumber)?.doubleValue ?? 0   // hundredths of °C
    let percent = (d["CurrentCapacity"] as? NSNumber)?.intValue ?? 0
    let charging = (d["IsCharging"] as? NSNumber)?.boolValue ?? false
    return BatteryReading(tempC: rawTemp / 100.0, percent: percent, charging: charging)
}

// MARK: - Total system power (battery telemetry)

/// Whole-system power draw in watts (SoC + display + SSD + everything else), or nil on Macs without a battery.
func readSystemPower() -> Double? {
    let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
    guard svc != 0 else { return nil }
    defer { IOObjectRelease(svc) }

    var props: Unmanaged<CFMutableDictionary>?
    guard IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
          let d = props?.takeRetainedValue() as? [String: Any]
    else { return nil }

    // 1) Power telemetry (reported in mW) – works on battery and on AC
    if let t = d["PowerTelemetryData"] as? [String: Any],
       let load = (t["SystemLoad"] as? NSNumber)?.doubleValue, load > 0 {
        return load / 1000.0
    }

    // 2) Fallback when running on battery: voltage (mV) x current (mA)
    let external = (d["ExternalConnected"] as? NSNumber)?.boolValue ?? false
    if !external,
       let mv = (d["Voltage"] as? NSNumber)?.doubleValue,
       let ma = (d["InstantAmperage"] as? NSNumber)?.int64Value {
        let watts = abs(Double(ma)) * mv / 1_000_000.0
        return watts > 0 ? watts : nil
    }
    return nil
}

// MARK: - Network speed

final class NetSampler {
    private var prevIn: UInt64 = 0
    private var prevOut: UInt64 = 0
    private var prevTime = Date()
    private var primed = false

    /// Total bytes in/out across active "en*" interfaces (Wi-Fi, Ethernet).
    /// Note: these counters are 32-bit, so a wrap-around produces one 0 B/s sample.
    private func totals() -> (UInt64, UInt64) {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return (0, 0) }
        defer { freeifaddrs(addrs) }

        var rx: UInt64 = 0, tx: UInt64 = 0
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            let ifa = cur.pointee
            let name = String(cString: ifa.ifa_name)
            if let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_LINK),
               (ifa.ifa_flags & UInt32(IFF_UP)) != 0,
               name.hasPrefix("en"),
               let data = ifa.ifa_data {
                let d = data.assumingMemoryBound(to: if_data.self).pointee
                rx += UInt64(d.ifi_ibytes)
                tx += UInt64(d.ifi_obytes)
            }
            p = ifa.ifa_next
        }
        return (rx, tx)
    }

    /// Returns (upload, download) in bytes per second.
    func read() -> (up: Double, down: Double) {
        let (rx, tx) = totals()
        let now = Date()
        defer { prevIn = rx; prevOut = tx; prevTime = now; primed = true }
        guard primed else { return (0, 0) }
        let dt = now.timeIntervalSince(prevTime)
        guard dt > 0.05 else { return (0, 0) }
        let down = rx >= prevIn ? Double(rx - prevIn) / dt : 0
        let up = tx >= prevOut ? Double(tx - prevOut) / dt : 0
        return (up, down)
    }
}

func formatSpeed(_ bytesPerSec: Double) -> String {
    if bytesPerSec >= 1_000_000 { return String(format: "%.1fMB/s", bytesPerSec / 1_000_000) }
    if bytesPerSec >= 1_000 { return String(format: "%.0fKB/s", bytesPerSec / 1_000) }
    return String(format: "%.0fB/s", bytesPerSec)
}

// MARK: - Model

@MainActor
final class Monitor: ObservableObject {
    @Published var cpu = 0.0
    @Published var memUsed = 0.0
    @Published var memTotal = Double(ProcessInfo.processInfo.physicalMemory)
    @Published var power = PowerReading()
    @Published var powerAvailable = true
    @Published var cpuTemp: Double?
    @Published var battery: BatteryReading?
    @Published var sysPower: Double?
    @Published var netUp = 0.0
    @Published var netDown = 0.0

    private let cpuSampler = CPUSampler()
    private let powerSampler = PowerSampler()
    private let tempSampler = TempSampler()
    private let netSampler = NetSampler()
    private var timer: Timer?

    init() {
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func tick() {
        cpu = cpuSampler.read()
        let m = readMemory()
        memUsed = m.used
        memTotal = m.total
        if let p = powerSampler.read() {
            power = p
            powerAvailable = true
        } else if power.cpu == 0 && power.gpu == 0 {
            powerAvailable = false
        }
        cpuTemp = tempSampler.readCPU()
        battery = readBattery()
        sysPower = readSystemPower()
        let n = netSampler.read()
        netUp = n.up
        netDown = n.down
    }
}

// MARK: - UI

struct MeterRow: View {
    let title: String
    let value: String
    let fraction: Double
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text(value).font(.system(.body, design: .monospaced)).bold()
            }
            ProgressView(value: min(max(fraction, 0), 1)).tint(tint)
        }
    }
}

struct PanelView: View {
    @ObservedObject var m: Monitor

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("System Monitor").font(.headline)

            MeterRow(title: "CPU", value: String(format: "%.0f%%", m.cpu),
                     fraction: m.cpu / 100, tint: .blue)

            MeterRow(title: "Memory",
                     value: String(format: "%.1f / %.0f GB", m.memUsed / 1e9 * 0.931323, m.memTotal / 1e9 * 0.931323),
                     fraction: m.memTotal > 0 ? m.memUsed / m.memTotal : 0, tint: .green)

            Divider()

            Text("Network").font(.caption).foregroundStyle(.secondary)
            HStack {
                VStack {
                    Text("↑ " + formatSpeed(m.netUp))
                        .font(.system(.body, design: .monospaced)).bold()
                    Text("Upload").font(.caption2).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                VStack {
                    Text("↓ " + formatSpeed(m.netDown))
                        .font(.system(.body, design: .monospaced)).bold()
                    Text("Download").font(.caption2).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
            }

            Divider()

            if m.powerAvailable {
                Text("Power").font(.caption).foregroundStyle(.secondary)
                HStack {
                    watt("CPU", m.power.cpu, .orange)
                    watt("GPU", m.power.gpu, .purple)
                    watt("ANE", m.power.ane, .pink)
                }
                if let s = m.sysPower {
                    Text(String(format: "System total: %.1f W", s))
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text("Power readings unavailable on this Mac.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            if m.cpuTemp != nil || m.battery != nil {
                Divider()
                Text("Temperature").font(.caption).foregroundStyle(.secondary)
                HStack {
                    if let t = m.cpuTemp {
                        tempView("CPU", t)
                    }
                    if let b = m.battery {
                        tempView("Battery", b.tempC)
                    }
                }
                if let b = m.battery {
                    Text("Battery \(b.percent)%" + (b.charging ? " · charging" : ""))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Divider()
            Button("Quit") { NSApplication.shared.terminate(nil) }
                .keyboardShortcut("q")
        }
        .padding(14)
        .frame(width: 260)
    }

    private func tempView(_ label: String, _ c: Double) -> some View {
        let color: Color = c < 60 ? .green : (c < 80 ? .orange : .red)
        return VStack {
            Text(String(format: "%.0f°C", c))
                .font(.system(.title3, design: .monospaced)).bold()
                .foregroundStyle(color)
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private func watt(_ label: String, _ v: Double, _ color: Color) -> some View {
        VStack {
            Text(String(format: "%.2f W", v))
                .font(.system(.title3, design: .monospaced)).bold()
                .foregroundStyle(color)
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - App

@main
struct SystemMonitorApp: App {
    @StateObject private var monitor = Monitor()

    init() { NSApplication.shared.setActivationPolicy(.accessory) }

    private var menuTitle: String {
        // Prefer whole-system power; fall back to the SoC total (CPU + GPU + ANE) if unavailable.
        let watts = monitor.sysPower ?? (monitor.power.cpu + monitor.power.gpu + monitor.power.ane)
        return String(format: "CPU %.0f%%  ", monitor.cpu)
            + "↑\(formatSpeed(monitor.netUp)) ↓\(formatSpeed(monitor.netDown))"
            + String(format: "  %.1fW", watts)
    }

    var body: some Scene {
        MenuBarExtra {
            PanelView(m: monitor)
        } label: {
            Text(menuTitle)
                .font(.system(.body, design: .monospaced))
        }
        .menuBarExtraStyle(.window)
    }
}
