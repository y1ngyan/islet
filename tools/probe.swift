import Foundation
import AppKit
import IOKit
import IOKit.hid
import Darwin

// ---- IOHID private SPI via dlsym (same as python ctypes that already works) ----
typealias CreateFn     = @convention(c) (UnsafeRawPointer?) -> UnsafeMutableRawPointer?
typealias CopySvcFn    = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
typealias CopyPropFn   = @convention(c) (UnsafeMutableRawPointer?, CFString?) -> UnsafeMutableRawPointer?
typealias CopyEventFn  = @convention(c) (UnsafeMutableRawPointer?, Int64, Int64, Int64) -> UnsafeMutableRawPointer?
typealias GetFloatFn   = @convention(c) (UnsafeMutableRawPointer?, Int32) -> Double
typealias ReleaseFn    = @convention(c) (UnsafeRawPointer?) -> Void

let h = dlopen(nil, RTLD_NOW)
func sym<T>(_ name: String, _ t: T.Type) -> T? {
    guard let p = dlsym(h, name) else { return nil }
    return unsafeBitCast(p, to: T.self)
}
let fCreate = sym("IOHIDEventSystemClientCreate", CreateFn.self)
let fSvcs   = sym("IOHIDEventSystemClientCopyServices", CopySvcFn.self)
let fProp   = sym("IOHIDServiceClientCopyProperty", CopyPropFn.self)
let fEvent  = sym("IOHIDServiceClientCopyEvent", CopyEventFn.self)
let fFloat  = sym("IOHIDEventGetFloatValue", GetFloatFn.self)
let fRelease = sym("CFRelease", ReleaseFn.self)
print("symbols: create=\(fCreate != nil) svcs=\(fSvcs != nil) prop=\(fProp != nil) event=\(fEvent != nil) float=\(fFloat != nil)")

func readTemps() -> [(String, Double)] {
    var out: [(String, Double)] = []
    guard let fCreate, let fSvcs, let fProp, let fEvent, let fFloat,
          let client = fCreate(nil),
          let arrPtr = fSvcs(client) else { return out }
    let arr = unsafeBitCast(arrPtr, to: CFArray.self)
    let n = CFArrayGetCount(arr)
    for i in 0..<n {
        guard let svcRaw = CFArrayGetValueAtIndex(arr, i) else { continue }
        let svc = UnsafeMutableRawPointer(mutating: svcRaw)
        var name = ""
        if let p = fProp(svc, "Product" as CFString) {
            let cf = Unmanaged<CFString>.fromOpaque(p).takeRetainedValue()
            name = cf as String
        }
        guard let evPtr = fEvent(svc, 15, 0, 0) else { continue }
        let v = fFloat(evPtr, Int32(15 << 16))
        fRelease?(UnsafeRawPointer(evPtr))
        if v > 0 { out.append((name, v)) }
    }
    return out
}

let temps = readTemps()
print("temps: \(temps.count) sensors")
for t in temps.sorted(by: { $0.1 > $1.1 }).prefix(10) { print("  \(t.0) = \(String(format: "%.2f", t.1))") }
print("pmu-tdie max = \(temps.filter { $0.0.contains("tdie") }.map { $0.1 }.max() ?? -1)")
print("all max = \(temps.map { $0.1 }.max() ?? -1)")

// ---- 2. CPU ----
var cpuInfo: processor_info_array_t?
var numCpuInfo: mach_msg_type_number_t = 0
var numCpus: natural_t = 0
let kr = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &numCpus, &cpuInfo, &numCpuInfo)
print("cpu kr=\(kr) cpus=\(numCpus)")
if kr == KERN_SUCCESS, let info = cpuInfo {
    var user: UInt64 = 0, sys: UInt64 = 0, nice: UInt64 = 0, idle: UInt64 = 0
    for i in 0..<Int(numCpus) {
        let base = i * Int(CPU_STATE_MAX)
        user &+= UInt64(info[base + Int(CPU_STATE_USER)])
        sys  &+= UInt64(info[base + Int(CPU_STATE_SYSTEM)])
        nice &+= UInt64(info[base + Int(CPU_STATE_NICE)])
        idle &+= UInt64(info[base + Int(CPU_STATE_IDLE)])
    }
    print("cpu ticks user=\(user) sys=\(sys) nice=\(nice) idle=\(idle)")
    vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(numCpuInfo) * vm_size_t(MemoryLayout<integer_t>.size))
}

// ---- 3. Memory ----
var vmStats = vm_statistics64()
var vmCount = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
let mkr = withUnsafeMutablePointer(to: &vmStats) { p in
    p.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
        host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &vmCount)
    }
}
let pageSize = UInt64(vm_kernel_page_size)
let memUsed = (UInt64(vmStats.active_count) + UInt64(vmStats.wire_count) + UInt64(vmStats.compressor_page_count)) * pageSize
let memTotal = ProcessInfo.processInfo.physicalMemory
print("mem kr=\(mkr) used=\(memUsed/1048576)MB total=\(memTotal/1048576)MB ratio=\(Double(memUsed)/Double(memTotal))")

// ---- 4. GPU ----
var iter: io_iterator_t = 0
let gkr = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iter)
print("gpu match kr=\(gkr)")
var gpuUtil: Double = -1
while true {
    let entry = IOIteratorNext(iter)
    if entry == 0 { break }
    if let props = IORegistryEntryCreateCFProperty(entry, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any] {
        if let u = props["Device Utilization %"] as? Int { gpuUtil = Double(u) }
    }
    IOObjectRelease(entry)
}
IOObjectRelease(iter)
print("gpu util=\(gpuUtil)")

// ---- 5. Battery ----
var biter: io_iterator_t = 0
if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"), &biter) == KERN_SUCCESS {
    let entry = IOIteratorNext(biter)
    if entry != 0 {
        var props: Unmanaged<CFMutableDictionary>?
        if IORegistryEntryCreateCFProperties(entry, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
           let d = props?.takeRetainedValue() as? [String: Any] {
            let amp = (d["InstantAmperage"] as? Int64) ?? Int64((d["InstantAmperage"] as? Int) ?? 0)
            let volt = (d["AppleRawBatteryVoltage"] as? Int64) ?? Int64((d["AppleRawBatteryVoltage"] as? Int) ?? 0)
            let ext = d["ExternalConnected"] as? Bool ?? false
            print("batt amp=\(amp) volt=\(volt) ext=\(ext) power=\(Double(abs(amp)) / 1000.0 * Double(volt) / 1000.0)W")
        }
        IOObjectRelease(entry)
    }
    IOObjectRelease(biter)
}
