import Cocoa
import IOKit
import IOKit.hid
import Darwin

// ============================================================
//  Islet — 顶部悬浮「灵动岛」硬件监视器
//  Mac17,5 / A18 Pro / 6C + 5C GPU / 8GB / 无风扇 / 1408x881
// ============================================================

let IS_DEMO = ProcessInfo.processInfo.environment["ISLET_DEMO"] == "1"
let STATE_PATH = NSString(string: "~/Library/Logs/Islet.state.json").expandingTildeInPath

// ---------------- IOHID private SPI (dlsym) ----------------
typealias CreateFn    = @convention(c) (UnsafeRawPointer?) -> UnsafeMutableRawPointer?
typealias CopySvcFn   = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
typealias CopyPropFn  = @convention(c) (UnsafeMutableRawPointer?, CFString?) -> UnsafeMutableRawPointer?
typealias CopyEventFn = @convention(c) (UnsafeMutableRawPointer?, Int64, Int64, Int64) -> UnsafeMutableRawPointer?
typealias GetFloatFn  = @convention(c) (UnsafeMutableRawPointer?, Int32) -> Double
typealias ReleaseFn   = @convention(c) (UnsafeRawPointer?) -> Void

private let hidHandle = dlopen(nil, RTLD_NOW)
private func hidSym<T>(_ name: String, _ type: T.Type) -> T? {
    guard let p = dlsym(hidHandle, name) else { return nil }
    return unsafeBitCast(p, to: T.self)
}

final class TempReader {
    private let fSvcs  = hidSym("IOHIDEventSystemClientCopyServices", CopySvcFn.self)
    private let fProp  = hidSym("IOHIDServiceClientCopyProperty", CopyPropFn.self)
    private let fEvent = hidSym("IOHIDServiceClientCopyEvent", CopyEventFn.self)
    private let fFloat = hidSym("IOHIDEventGetFloatValue", GetFloatFn.self)
    private let fRel   = hidSym("CFRelease", ReleaseFn.self)
    private let client: UnsafeMutableRawPointer?

    init() {
        let fCreate = hidSym("IOHIDEventSystemClientCreate", CreateFn.self)
        client = fCreate?(nil)
    }

    /// returns (dieMax, allMax) in °C, -1 when unavailable
    func read() -> (die: Double, all: Double) {
        guard let client, let fSvcs, let fProp, let fEvent, let fFloat,
              let raw = fSvcs(client) else { return (-1, -1) }
        let arr = Unmanaged<CFArray>.fromOpaque(raw).takeRetainedValue()
        var dieMax: Double = -1
        var allMax: Double = -1
        for i in 0..<CFArrayGetCount(arr) {
            guard let svcRaw = CFArrayGetValueAtIndex(arr, i) else { continue }
            let svc = UnsafeMutableRawPointer(mutating: svcRaw)
            var name = ""
            if let p = fProp(svc, "Product" as CFString) {
                name = (Unmanaged<CFString>.fromOpaque(p).takeRetainedValue() as String)
            }
            guard let ev = fEvent(svc, 15, 0, 0) else { continue }
            let v = fFloat(ev, Int32(15 << 16))
            fRel?(UnsafeRawPointer(ev))
            guard v > 0, v < 150 else { continue }
            if v > allMax { allMax = v }
            if name.lowercased().contains("tdie") && v > dieMax { dieMax = v }
        }
        return (dieMax, allMax)
    }
}

// ---------------- CPU ----------------
final class CPUSampler {
    private var last: (u: UInt64, s: UInt64, n: UInt64, i: UInt64)?
    func sample() -> Double {
        var info: processor_info_array_t?
        var count: mach_msg_type_number_t = 0
        var ncpu: natural_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &ncpu, &info, &count) == KERN_SUCCESS,
              let info else { return 0 }
        var u: UInt64 = 0, s: UInt64 = 0, n: UInt64 = 0, i: UInt64 = 0
        for c in 0..<Int(ncpu) {
            let b = c * Int(CPU_STATE_MAX)
            u &+= UInt64(info[b + Int(CPU_STATE_USER)])
            s &+= UInt64(info[b + Int(CPU_STATE_SYSTEM)])
            n &+= UInt64(info[b + Int(CPU_STATE_NICE)])
            i &+= UInt64(info[b + Int(CPU_STATE_IDLE)])
        }
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info),
                      vm_size_t(count) * vm_size_t(MemoryLayout<integer_t>.size))
        let cur = (u, s, n, i)
        defer { last = cur }
        guard let prev = last else { return 0 }
        let dUser = u >= prev.u ? u - prev.u : 0
        let dSys  = s >= prev.s ? s - prev.s : 0
        let dNice = n >= prev.n ? n - prev.n : 0
        let dIdle = i >= prev.i ? i - prev.i : 0
        let busy = dUser + dSys + dNice
        let total = busy + dIdle
        return total > 0 ? 100.0 * Double(busy) / Double(total) : 0
    }
}

// ---------------- Memory ----------------
func readMemory() -> (used: UInt64, total: UInt64) {
    var st = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &st) { p in
        p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return (0, ProcessInfo.processInfo.physicalMemory) }
    let page = UInt64(vm_kernel_page_size)
    let used = (UInt64(st.active_count) + UInt64(st.wire_count) + UInt64(st.compressor_page_count)) * page
    return (used, ProcessInfo.processInfo.physicalMemory)
}

// ---------------- Snapshot ----------------
struct TopProc { var name: String; var pct: Double }

struct Snapshot {
    var cpu: Double = 0
    var gpu: Double = -1
    var memUsed: UInt64 = 0
    var memTotal: UInt64 = 1
    var tempDie: Double = -1
    var tempHot: Double = -1
    var power: Double = 0
    var charging: Bool = false
    var battPct: Double = 0
    var top: [TopProc] = []
    var updated = Date()
}

// ---------------- Monitor ----------------
final class Monitor {
    private let temps = TempReader()
    private let cpu = CPUSampler()
    private var gpuEntry: io_object_t = 0
    private var battEntry: io_object_t = 0
    private var lastBattFetch = Date.distantPast
    private var lastTopFetch = Date.distantPast
    private var battCache: (power: Double, charging: Bool, pct: Double) = (0, false, 0)
    private(set) var topCache: [TopProc] = []
    private(set) var history: [[Double]] = [[], [], [], []]   // cpu, gpu, temp, mem%
    private(set) var snapshot = Snapshot()
    private let topQueue = DispatchQueue(label: "islet.top", qos: .utility)
    private var topBusy = false
    private var primed = false

    var historyCapacity = 60

    func tick() {
        var s = snapshot
        s.cpu = cpu.sample()

        let t = temps.read()
        s.tempDie = t.die
        s.tempHot = t.all

        let m = readMemory()
        s.memUsed = m.used
        s.memTotal = max(m.total, 1)

        s.gpu = readGPU()

        if Date().timeIntervalSince(lastBattFetch) > 2 {
            lastBattFetch = Date()
            battCache = readBattery()
        }
        s.power = battCache.power
        s.charging = battCache.charging
        s.battPct = battCache.pct

        if Date().timeIntervalSince(lastTopFetch) > 3, !topBusy {
            lastTopFetch = Date()
            fetchTop()
        }
        s.top = topCache
        s.updated = Date()
        snapshot = s

        let memPct = s.memTotal > 0 ? 100.0 * Double(s.memUsed) / Double(s.memTotal) : 0
        if !primed {
            // pre-fill the sparklines so the first frame already reads as a chart
            primed = true
            history[0] = Array(repeating: max(0, s.cpu), count: historyCapacity - 1)
            history[1] = Array(repeating: max(0, s.gpu), count: historyCapacity - 1)
            history[2] = Array(repeating: max(0, s.tempDie), count: historyCapacity - 1)
            history[3] = Array(repeating: memPct, count: historyCapacity - 1)
        }
        history[0].append(max(0, s.cpu))
        history[1].append(max(0, s.gpu))
        history[2].append(max(0, s.tempDie))
        history[3].append(memPct)
        for i in 0..<history.count where history[i].count > historyCapacity {
            history[i].removeFirst(history[i].count - historyCapacity)
        }
    }

    // ---- GPU ----
    private func readGPU() -> Double {
        if gpuEntry == 0 { gpuEntry = firstService("IOAccelerator") }
        guard gpuEntry != 0 else { return -1 }
        guard let props = IORegistryEntryCreateCFProperty(gpuEntry, "PerformanceStatistics" as CFString,
                                                          kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any] else {
            IOObjectRelease(gpuEntry); gpuEntry = 0
            return -1
        }
        if let v = props["Device Utilization %"] as? Int { return Double(v) }
        if let v = props["Device Utilization %"] as? Int64 { return Double(v) }
        return -1
    }

    // ---- battery ----
    private func readBattery() -> (power: Double, charging: Bool, pct: Double) {
        if battEntry == 0 { battEntry = firstService("AppleSmartBattery") }
        guard battEntry != 0 else { return (0, false, 0) }
        func num(_ key: String) -> Int64 {
            guard let v = IORegistryEntryCreateCFProperty(battEntry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else { return 0 }
            if let n = v as? Int64 { return n }
            if let n = v as? Int { return Int64(n) }
            if let n = v as? NSNumber { return n.int64Value }
            return 0
        }
        let amp = num("InstantAmperage")
        let volt = num("AppleRawBatteryVoltage")
        let pctRaw = num("CurrentCapacity")
        let maxCap = max(1, num("MaxCapacity"))
        var ext = false
        if let v = IORegistryEntryCreateCFProperty(battEntry, "ExternalConnected" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool {
            ext = v
        }
        // InstantAmperage wraps as two's complement when discharging; CFNumber may hand it
        // back as a negative Int64, so abs() is the reliable magnitude.
        let watts = Double(abs(amp)) / 1000.0 * (Double(volt) / 1000.0)
        let charging = ext && amp > 0
        return (watts, charging, 100.0 * Double(pctRaw) / Double(maxCap))
    }

    private func firstService(_ cls: String) -> io_object_t {
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(cls), &iter) == KERN_SUCCESS else { return 0 }
        var first: io_object_t = 0
        while true {
            let e = IOIteratorNext(iter)
            if e == 0 { break }
            if first == 0 { first = e } else { IOObjectRelease(e) }
        }
        IOObjectRelease(iter)
        return first
    }

    // ---- top applications (helper processes merged into their owning .app) ----
    private func fetchTop() {
        topBusy = true
        // snapshot running apps on the main thread; NSWorkspace is read here, not in the worker
        var nameByPid: [Int32: String] = [:]
        var nameByPath: [String: String] = [:]
        for a in NSWorkspace.shared.runningApplications where a.activationPolicy == .regular {
            guard let n = a.localizedName, !n.isEmpty else { continue }
            nameByPid[a.processIdentifier] = n
            if let p = a.bundleURL?.path { nameByPath[p] = n }
        }
        topQueue.async { [weak self] in
            guard let self else { return }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/ps")
            p.arguments = ["-Ao", "pcpu=,pid=,ppid=,comm=", "-r"]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            var pctByPid: [Int32: Double] = [:]
            var parentByPid: [Int32: Int32] = [:]
            var pathByPid: [Int32: String] = [:]
            var order: [Int32] = []
            do {
                try p.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                if let text = String(data: data, encoding: .utf8) {
                    for line in text.split(separator: "\n") {
                        let s = String(line).trimmingCharacters(in: .whitespaces)
                        let cols = s.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true).map(String.init)
                        guard cols.count == 4,
                              let pct = Double(cols[0]),
                              let pid = Int32(cols[1]),
                              let ppid = Int32(cols[2]) else { continue }
                        pctByPid[pid] = pct
                        parentByPid[pid] = ppid
                        pathByPid[pid] = cols[3]
                        order.append(pid)
                    }
                }
            } catch { /* ignore */ }

            var totals: [String: Double] = [:]
            for pid in order {
                guard let pct = pctByPid[pid], pct > 0 else { continue }
                var name: String?
                // walk the parent chain until we hit a regular app's process
                var cur = pid
                var depth = 0
                while depth < 25 {
                    if let n = nameByPid[cur], n != "Islet" { name = n; break }
                    guard let parent = parentByPid[cur], parent > 1, parent != cur else { break }
                    cur = parent
                    depth += 1
                }
                // fall back to the outermost .app bundle in the executable path
                if name == nil, let path = pathByPid[pid], let appPath = Self.outermostAppPath(path) {
                    if let n = nameByPath[appPath] {
                        name = n
                    } else {
                        let base = (appPath as NSString).lastPathComponent
                        name = (base as NSString).deletingPathExtension
                    }
                }
                guard let n = name, !n.isEmpty, n != "Islet" else { continue }
                totals[n, default: 0] += pct
            }

            var out = totals.map { TopProc(name: $0.key, pct: $0.value) }.sorted { $0.pct > $1.pct }
            if out.count > 5 { out = Array(out.prefix(5)) }
            for i in out.indices where out[i].name.count > 18 {
                out[i].name = String(out[i].name.prefix(17)) + "…"
            }
            DispatchQueue.main.async {
                self.topCache = out
                self.topBusy = false
            }
        }
    }

    /// "/Applications/X.app/Contents/Frameworks/X Helper.app/..." -> "/Applications/X.app"
    static func outermostAppPath(_ path: String) -> String? {
        if let r = path.range(of: ".app/") {
            return String(path[path.startIndex..<r.lowerBound]) + ".app"
        }
        return path.hasSuffix(".app") ? path : nil
    }
}

// ============================================================
//  View
// ============================================================

let COL_BG      = NSColor(calibratedWhite: 0.035, alpha: 0.97)
let COL_WHITE   = NSColor(calibratedWhite: 0.97, alpha: 1)
let COL_DIM     = NSColor(calibratedWhite: 0.62, alpha: 1)
let COL_FAINT   = NSColor(calibratedWhite: 0.48, alpha: 1)
let COL_GREEN   = NSColor(calibratedRed: 0.35, green: 0.90, blue: 0.55, alpha: 1)
let COL_BLUE    = NSColor(calibratedRed: 0.36, green: 0.68, blue: 1.00, alpha: 1)
let COL_PURPLE  = NSColor(calibratedRed: 0.72, green: 0.52, blue: 1.00, alpha: 1)
let COL_AMBER   = NSColor(calibratedRed: 1.00, green: 0.70, blue: 0.28, alpha: 1)
let COL_RED     = NSColor(calibratedRed: 1.00, green: 0.36, blue: 0.34, alpha: 1)

func tempColor(_ t: Double) -> NSColor {
    if t < 0 { return COL_FAINT }
    if t >= 88 { return COL_RED }
    if t >= 75 { return COL_AMBER }
    return COL_WHITE
}

func mono(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
    NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
}
func uiFont(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
    NSFont.systemFont(ofSize: size, weight: weight)
}

final class IsletView: NSView {
    weak var panel: IsletPanel?
    var progress: CGFloat = 0
    var snap = Snapshot()
    var history: [[Double]] = [[], [], [], []]
    var pinned = false
    var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseEntered(with event: NSEvent) { panel?.hoverEnter() }
    override func mouseExited(with event: NSEvent) { panel?.hoverExit() }
    override func mouseDown(with event: NSEvent) { panel?.beginDrag(event) }
    override func mouseDragged(with event: NSEvent) { panel?.dragUpdate(event) }
    override func mouseUp(with event: NSEvent) { panel?.endDrag(event) }
    override func rightMouseDown(with event: NSEvent) { panel?.showMenu(at: event) }

    // ---------- draw ----------
    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let p = progress
        let radius: CGFloat = 12 + 10 * p
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let bg = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        COL_BG.setFill()
        bg.fill()
        NSColor(calibratedWhite: 1, alpha: 0.10).setStroke()
        bg.lineWidth = 1
        bg.stroke()

        if p < 0.35 {
            drawCollapsed(alpha: 1 - p / 0.35)
        } else {
            let a = min(1, (p - 0.35) / 0.5)
            ctx.saveGState()
            ctx.setAlpha(a)
            drawExpanded()
            ctx.restoreGState()
            drawCollapsed(alpha: max(0, 1 - p / 0.35) * 0.0)
        }
    }

    private func text(_ s: String, _ pt: NSPoint, _ font: NSFont, _ color: NSColor, kern: CGFloat = 0) {
        var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        if kern != 0 { attrs[.kern] = kern }
        (s as NSString).draw(at: pt, withAttributes: attrs)
    }

    private func textW(_ s: String, _ font: NSFont, kern: CGFloat = 0) -> CGFloat {
        var attrs: [NSAttributedString.Key: Any] = [.font: font]
        if kern != 0 { attrs[.kern] = kern }
        return (s as NSString).size(withAttributes: attrs).width
    }

    private func drawCollapsed(alpha: CGFloat) {
        guard alpha > 0.01 else { return }
        let ctx = NSGraphicsContext.current!.cgContext
        ctx.setAlpha(alpha)
        let y = max(2, (bounds.height - 14) / 2)

        let t = snap.tempDie
        let tempStr = t < 0 ? "—" : String(format: "%.1f°", t)
        let cpuStr = String(format: "%.0f%%", snap.cpu)
        let tf = mono(11.5, .semibold)
        let dotW: CGFloat = 5
        let gap: CGFloat = 7
        let sepGap: CGFloat = 7
        let tempW = textW(tempStr, tf)
        let cpuW = textW(cpuStr, tf)
        let sepW = textW("·", tf)
        let barW: CGFloat = 2.5, barGap: CGFloat = 2.5
        let barsW = barW * 3 + barGap * 2
        let total = dotW + gap + tempW + sepGap + sepW + sepGap + cpuW + gap + barsW
        var x = (bounds.width - total) / 2

        let dotColor = t < 0 ? COL_FAINT : (t >= 88 ? COL_RED : (t >= 75 ? COL_AMBER : COL_GREEN))
        let dot = NSBezierPath(ovalIn: NSRect(x: x, y: y + 4.5, width: dotW, height: dotW))
        dotColor.setFill()
        dot.fill()
        x += dotW + gap

        text(tempStr, NSPoint(x: x, y: y), tf, tempColor(t))
        x += tempW + sepGap

        text("·", NSPoint(x: x, y: y), tf, COL_FAINT)
        x += sepW + sepGap

        text(cpuStr, NSPoint(x: x, y: y), tf, COL_WHITE)
        x += cpuW + gap

        let lit = max(1, min(3, Int(ceil(snap.cpu / 34.0))))
        for i in 0..<3 {
            let h: CGFloat = CGFloat(3 + i * 3)
            let r = NSRect(x: x + CGFloat(i) * (barW + barGap), y: y + 12 - h, width: barW, height: h)
            (i < lit ? COL_GREEN : COL_FAINT.withAlphaComponent(0.30)).setFill()
            NSBezierPath(roundedRect: r, xRadius: 1, yRadius: 1).fill()
        }
    }

    private func drawExpanded() {
        let W = bounds.width
        let pad: CGFloat = 12
        let gap: CGFloat = 8
        let cardW = (W - pad * 2 - gap) / 2

        // header
        text("ISLET", NSPoint(x: pad, y: 8), uiFont(8.5, .semibold), COL_FAINT, kern: 1.2)
        let sub = "实时 · 每 1s"
        text(sub, NSPoint(x: pad + 39, y: 8), uiFont(8, .regular), COL_FAINT.withAlphaComponent(0.75))
        // pin
        let pinStr = pinned ? "已钉住" : "点按钉住"
        let pf = uiFont(8.5, .medium)
        text(pinStr, NSPoint(x: W - pad - textW(pinStr, pf), y: 8), pf, pinned ? COL_BLUE : COL_FAINT)

        // cards
        let tempSeries = history.count > 2 ? history[2] : []
        let cards: [(String, String, String, NSColor, NSColor, [Double], Double, Double)] = [
            ("TEMP", snap.tempDie < 0 ? "—" : String(format: "%.1f", snap.tempDie), "°C",
             tempColor(snap.tempDie), tempColor(snap.tempDie), tempSeries, 0, 0),   // 0,0 => adaptive
            ("CPU", String(format: "%.0f", snap.cpu), "%", COL_WHITE, COL_GREEN, history[0], 0, 100),
            ("GPU", snap.gpu < 0 ? "—" : String(format: "%.0f", snap.gpu), "%", COL_WHITE, COL_BLUE, history[1], 0, 100),
            ("MEM", String(format: "%.1f", Double(snap.memUsed) / 1073741824.0), "GB", COL_WHITE, COL_PURPLE, history[3], 0, 0)
        ]
        for (i, c) in cards.enumerated() {
            let col = i % 2, row = i / 2
            let x = pad + CGFloat(col) * (cardW + gap)
            let y: CGFloat = 20 + CGFloat(row) * 68
            drawCard(rect: NSRect(x: x, y: y, width: cardW, height: 64), title: c.0, value: c.1,
                     unit: c.2, valueColor: c.3, tint: c.4, series: c.5, lo: c.6, hi: c.7)
        }

        // divider
        let dy: CGFloat = 160
        NSColor(calibratedWhite: 1, alpha: 0.08).setStroke()
        let line = NSBezierPath()
        line.move(to: NSPoint(x: pad, y: dy))
        line.line(to: NSPoint(x: W - pad, y: dy))
        line.lineWidth = 1
        line.stroke()

        // stats line
        let pwr: String
        if snap.power > 0.2 {
            pwr = String(format: "%@ %.1fW", snap.charging ? "⚡ 充电" : "🔋 功耗", snap.power)
        } else {
            pwr = "外接电源"
        }
        let memStr = String(format: "内存 %.1f / %.1f GB", Double(snap.memUsed) / 1073741824.0,
                            Double(snap.memTotal) / 1073741824.0)
        let statLine = "\(pwr)   ·   \(String(format: "%.0f%%", snap.battPct)) 电量   ·   \(memStr)"
        text(statLine, NSPoint(x: pad, y: dy + 6), uiFont(9, .regular), COL_DIM)

        // top processes
        text("吃 CPU 的应用", NSPoint(x: pad, y: dy + 22), uiFont(8, .semibold), COL_FAINT, kern: 0.6)
        let tops = Array(snap.top.prefix(3))
        let nf = mono(10, .regular)
        let nmf = uiFont(10, .regular)
        for (i, tp) in tops.enumerated() {
            let yy = dy + 36 + CGFloat(i) * 14
            let pctStr = String(format: "%.1f%%", tp.pct)
            text(tp.name, NSPoint(x: pad, y: yy), nmf, COL_WHITE.withAlphaComponent(0.82))
            text(pctStr, NSPoint(x: W - pad - textW(pctStr, nf), y: yy), nf, COL_DIM)
        }
        if tops.isEmpty {
            text("采样中…", NSPoint(x: pad, y: dy + 36), uiFont(10, .regular), COL_FAINT)
        }
    }

    private func drawCard(rect: NSRect, title: String, value: String, unit: String,
                          valueColor: NSColor, tint: NSColor, series: [Double], lo: Double, hi: Double) {
        let bg = NSBezierPath(roundedRect: rect, xRadius: 9, yRadius: 9)
        NSColor(calibratedWhite: 1, alpha: 0.055).setFill()
        bg.fill()

        // title with dot
        let dot = NSBezierPath(ovalIn: NSRect(x: rect.minX + 8, y: rect.minY + 8, width: 4, height: 4))
        tint.setFill()
        dot.fill()
        text(title, NSPoint(x: rect.minX + 15, y: rect.minY + 4.5), uiFont(7.9, .semibold),
             COL_FAINT, kern: 0.8)

        // value + unit
        let vf = mono(17.5, .semibold)
        text(value, NSPoint(x: rect.minX + 8, y: rect.minY + 15), vf, valueColor)
        let vw = textW(value, vf)
        text(unit, NSPoint(x: rect.minX + 10 + vw, y: rect.minY + 24), uiFont(7.5, .medium), COL_DIM)

        // sparkline
        let sr = NSRect(x: rect.minX + 8, y: rect.minY + 42, width: rect.width - 16, height: 16)
        drawSpark(series, sr, lo, hi, tint)
    }

    private func drawSpark(_ values: [Double], _ rect: NSRect,
                           _ lo: Double, _ hi: Double, _ color: NSColor) {
        guard values.count > 1 else { return }
        var loV = lo, hiV = hi
        if hiV <= loV {
            let mn = values.min() ?? 0
            let mx = values.max() ?? 1
            let pad = max(1.2, (mx - mn) * 0.35)
            loV = mn - pad
            hiV = mx + pad
        }
        let cap = 60
        let offset = cap - values.count
        let span = max(0.0001, hiV - loV)
        func pt(_ i: Int, _ v: Double) -> NSPoint {
            let x = rect.minX + rect.width * CGFloat(offset + i) / CGFloat(cap - 1)
            let norm = max(0, min(1, (v - loV) / span))
            let y = rect.maxY - CGFloat(norm) * rect.height
            return NSPoint(x: x, y: y)
        }
        let line = NSBezierPath()
        line.move(to: pt(0, values[0]))
        for i in 1..<values.count { line.line(to: pt(i, values[i])) }
        line.lineWidth = 1.5
        line.lineJoinStyle = .round
        line.lineCapStyle = .round
        color.setStroke()
        line.stroke()

        // fill under curve
        let fill = line.copy() as! NSBezierPath
        fill.line(to: NSPoint(x: pt(values.count - 1, values[values.count - 1]).x, y: rect.maxY))
        fill.line(to: NSPoint(x: pt(0, values[0]).x, y: rect.maxY))
        fill.close()
        color.withAlphaComponent(0.16).setFill()
        fill.fill()

        // live dot at the newest sample
        let last = pt(values.count - 1, values[values.count - 1])
        let dot = NSBezierPath(ovalIn: NSRect(x: last.x - 1.5, y: last.y - 1.5, width: 3, height: 3))
        color.setFill()
        dot.fill()
    }
}

// ============================================================
//  Panel
// ============================================================

final class IsletPanel: NSPanel {
    let view = IsletView()
    let monitor = Monitor()
    private var refreshTimer: Timer?
    private var animTimer: Timer?
    private var collapseWork: DispatchWorkItem?
    private var progress: CGFloat = 0
    private var expanded = false
    private var pinned = false
    private var interval: TimeInterval = 1.0
    private var stateTimer: Timer?
    private var demoTimer: Timer?

    // drag & anchor: anchor = (centerX, top) of the island, in screen coords
    private var anchor: NSPoint = .zero
    private var dragStartMouse: NSPoint?
    private var dragStartAnchor: NSPoint?
    private var didDrag = false
    private var restoreAfterDrag = false

    static let collapsedSize = NSSize(width: 136, height: 24)
    static let expandedSize = NSSize(width: 260, height: 248)
    static let topMargin: CGFloat = 6

    init() {
        super.init(contentRect: NSRect(origin: .zero, size: IsletPanel.collapsedSize),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        ignoresMouseEvents = false
        view.frame = NSRect(origin: .zero, size: IsletPanel.collapsedSize)
        view.panel = self
        view.wantsLayer = true
        contentView = view
        loadAnchor()
        applyFrame(progress: 0)
        start()
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    // ---------- lifecycle ----------
    private func start() {
        monitor.tick()   // prime CPU deltas
        refresh()
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(t, forMode: .common)
        refreshTimer = t

        let st = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in self?.writeState() }
        RunLoop.main.add(st, forMode: .common)
        stateTimer = st
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(onWake), name: NSWorkspace.didWakeNotification, object: nil)

        if IS_DEMO {
            let d = Timer(timeInterval: 1.4, repeats: false) { [weak self] _ in
                self?.setPinned(true)
            }
            RunLoop.main.add(d, forMode: .common)
            demoTimer = d
        }
    }

    @objc private func onWake() { refresh() }

    private func refresh() {
        monitor.tick()
        view.snap = monitor.snapshot
        view.history = monitor.history
        view.needsDisplay = true
        writeState()
    }

    // ---------- geometry ----------
    private func loadAnchor() {
        let d = UserDefaults.standard
        if d.object(forKey: "anchorX") != nil {
            anchor = NSPoint(x: d.double(forKey: "anchorX"), y: d.double(forKey: "anchorY"))
        } else if let s = NSScreen.main {
            // default sit centered in the gap between the app menus and the status items
            // (right status items start ~640pt; a 136pt pill sits at 502..638) 
            anchor = NSPoint(x: s.frame.midX - 134, y: s.frame.maxY - IsletPanel.topMargin)
        }
        anchor = clampAnchor(anchor)
    }

    private func clampAnchor(_ p: NSPoint) -> NSPoint {
        guard let s = NSScreen.main else { return p }
        let minX = s.frame.minX + 24
        let maxX = s.frame.maxX - 24
        let minY = s.frame.minY + 40
        let maxY = s.frame.maxY - IsletPanel.topMargin
        return NSPoint(x: min(max(p.x, minX), maxX), y: min(max(p.y, minY), maxY))
    }

    private func applyFrame(progress p: CGFloat) {
        guard let screen = NSScreen.main else { return }
        let a = IsletPanel.collapsedSize, b = IsletPanel.expandedSize
        let w = a.width + (b.width - a.width) * p
        let h = a.height + (b.height - a.height) * p
        var top = anchor.y
        var x = anchor.x - w / 2
        // if dragged near an edge, nudge the expanded panel back inside the screen
        if top - h < screen.frame.minY + 4 { top = screen.frame.minY + 4 + h }
        if x < screen.frame.minX + 4 { x = screen.frame.minX + 4 }
        if x + w > screen.frame.maxX - 4 { x = screen.frame.maxX - 4 - w }
        let frame = NSRect(x: x, y: top - h, width: w, height: h)
        setFrame(frame, display: true)
        view.progress = p
        view.needsDisplay = true
    }

    private func animate(to target: CGFloat, duration: TimeInterval = 0.20) {
        animTimer?.invalidate()
        let startP = progress
        let startT = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            let e = min(1.0, (CACurrentMediaTime() - startT) / duration)
            let k = 1 - pow(1 - e, 3)
            self.progress = startP + (target - startP) * CGFloat(k)
            self.applyFrame(progress: self.progress)
            if e >= 1 { t.invalidate() }
        }
        RunLoop.main.add(timer, forMode: .common)
        animTimer = timer
    }

    // ---------- interaction ----------
    // ---------- drag ----------
    func beginDrag(_ event: NSEvent) {
        let m = NSEvent.mouseLocation
        restoreAfterDrag = expanded || pinned
        collapseWork?.cancel()
        if expanded || progress > 0.01 {
            // dragging always happens on the small pill: collapse under the pointer first
            expanded = false
            anchor = clampAnchor(NSPoint(x: m.x, y: m.y + IsletPanel.collapsedSize.height / 2))
            progress = 0
            applyFrame(progress: 0)
        }
        dragStartMouse = m
        dragStartAnchor = anchor
        didDrag = false
        writeState()
    }

    func dragUpdate(_ event: NSEvent) {
        guard let m0 = dragStartMouse, let a0 = dragStartAnchor else { return }
        let p = NSEvent.mouseLocation
        let dx = p.x - m0.x
        let dy = p.y - m0.y
        if !didDrag && (abs(dx) > 2 || abs(dy) > 2) { didDrag = true }
        guard didDrag else { return }
        anchor = clampAnchor(NSPoint(x: a0.x + dx, y: a0.y + dy))
        applyFrame(progress: 0)
    }

    func endDrag(_ event: NSEvent) {
        if didDrag {
            UserDefaults.standard.set(anchor.x, forKey: "anchorX")
            UserDefaults.standard.set(anchor.y, forKey: "anchorY")
            if restoreAfterDrag {
                expanded = true
                animate(to: 1)
            }
            writeState()
        } else {
            togglePin()
        }
        restoreAfterDrag = false
        dragStartMouse = nil
        dragStartAnchor = nil
        didDrag = false
    }

    func resetPosition() {
        guard let s = NSScreen.main else { return }
        anchor = NSPoint(x: s.frame.midX, y: s.frame.maxY - IsletPanel.topMargin)
        UserDefaults.standard.removeObject(forKey: "anchorX")
        UserDefaults.standard.removeObject(forKey: "anchorY")
        applyFrame(progress: progress)
        writeState()
    }

    func hoverEnter() {
        collapseWork?.cancel()
        guard !expanded else { return }
        expanded = true
        animate(to: 1)
    }

    func hoverExit() {
        guard !pinned, !didDrag else { return }
        collapseWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, !self.pinned else { return }
            self.expanded = false
            self.animate(to: 0)
        }
        collapseWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: w)
    }

    func togglePin() {
        setPinned(!pinned)
    }

    private func setPinned(_ on: Bool) {
        pinned = on
        view.pinned = on
        collapseWork?.cancel()
        if on {
            expanded = true
            animate(to: 1)
        } else {
            // keep expanded while the pointer is still inside; collapse later otherwise
            let w = DispatchWorkItem { [weak self] in
                guard let self, !self.pinned else { return }
                if NSMouseInRect(NSEvent.mouseLocation, self.frame, false) { return }
                self.expanded = false
                self.animate(to: 0)
            }
            collapseWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: w)
        }
        view.needsDisplay = true
    }

    // ---------- menu ----------
    func showMenu(at event: NSEvent) {
        let menu = NSMenu()
        let it1 = NSMenuItem(title: "每秒刷新", action: #selector(setInterval1), keyEquivalent: "")
        let it2 = NSMenuItem(title: "每 2 秒刷新", action: #selector(setInterval2), keyEquivalent: "")
        let it5 = NSMenuItem(title: "每 5 秒刷新", action: #selector(setInterval5), keyEquivalent: "")
        for item in [it1, it2, it5] { item.target = self; menu.addItem(item) }
        it1.state = interval == 1 ? .on : .off
        it2.state = interval == 2 ? .on : .off
        it5.state = interval == 5 ? .on : .off
        menu.addItem(.separator())

        let auto = NSMenuItem(title: "开机自启", action: #selector(toggleAutoStart), keyEquivalent: "")
        auto.target = self
        auto.state = IsletPanel.autoStartEnabled() ? .on : .off
        menu.addItem(auto)
        menu.addItem(.separator())
        let reset = NSMenuItem(title: "复位到顶部中央", action: #selector(doResetPosition), keyEquivalent: "")
        reset.target = self
        menu.addItem(reset)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出 Islet", action: #selector(quitApp), keyEquivalent: "")
        quit.target = self
        menu.addItem(quit)
        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }

    @objc private func setInterval1() { setInterval(1) }
    @objc private func setInterval2() { setInterval(2) }
    @objc private func setInterval5() { setInterval(5) }

    private func setInterval(_ s: TimeInterval) {
        interval = s
        refreshTimer?.invalidate()
        let t = Timer(timeInterval: s, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(t, forMode: .common)
        refreshTimer = t
        writeState()
    }

    @objc private func quitApp() { NSApp.terminate(nil) }
    @objc private func doResetPosition() { resetPosition() }

    // ---------- autostart ----------
    static var plistPath: String {
        NSString(string: "~/Library/LaunchAgents/com.y1ngyan.islet.plist").expandingTildeInPath
    }

    static func autoStartEnabled() -> Bool {
        FileManager.default.fileExists(atPath: plistPath)
    }

    /// 写/删 Login Item。开启时只落 plist（下次登录生效），不 bootstrap，
    /// 避免当场拉起第二个实例；关闭时顺手 bootout。
    @discardableResult
    static func setAutoStart(_ on: Bool) -> Bool {
        let fm = FileManager.default
        if !on {
            try? fm.removeItem(atPath: plistPath)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            p.arguments = ["bootout", "gui/\(getuid())/com.y1ngyan.islet"]
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
            return true
        }
        guard Bundle.main.bundlePath.hasSuffix(".app") else { return false }
        let exe = Bundle.main.executablePath ?? ""
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <key>Label</key><string>com.y1ngyan.islet</string>
          <key>ProgramArguments</key>
          <array><string>\(exe)</string></array>
          <key>RunAtLoad</key><true/>
          <key>ProcessType</key><string>Interactive</string>
        </dict>
        </plist>
        """
        return (try? plist.write(toFile: plistPath, atomically: true, encoding: .utf8)) != nil
    }

    @objc private func toggleAutoStart() {
        IsletPanel.setAutoStart(!IsletPanel.autoStartEnabled())
    }

    // ---------- state ----------
    private func writeState() {
        let s = monitor.snapshot
        let f = frame
        var topArr: [[Any]] = []
        for t in s.top.prefix(3) { topArr.append([t.name, t.pct]) }
        let dict: [String: Any] = [
            "cpu": round(s.cpu * 10) / 10,
            "gpu": round(s.gpu * 10) / 10,
            "memUsedMB": s.memUsed / 1048576,
            "memTotalMB": s.memTotal / 1048576,
            "tempDie": round(s.tempDie * 10) / 10,
            "tempHot": round(s.tempHot * 10) / 10,
            "power": round(s.power * 10) / 10,
            "charging": s.charging,
            "battPct": round(s.battPct),
            "top": topArr,
            "expanded": expanded,
            "pinned": pinned,
            "progress": Double(progress),
            "anchor": [anchor.x, anchor.y],
            "window": [f.origin.x, f.origin.y, f.size.width, f.size.height],
            "screenH": NSScreen.main?.frame.height ?? 0,
            "screenW": NSScreen.main?.frame.width ?? 0,
            "interval": interval,
            "updated": ISO8601DateFormatter().string(from: Date())
        ]
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted]) {
            try? data.write(to: URL(fileURLWithPath: STATE_PATH))
        }
    }
}

// ============================================================
//  App
// ============================================================

let app = NSApplication.shared

// CLI escape hatch so autostart can be verified without driving the menu:
//   Islet --autostart on|off
if let i = CommandLine.arguments.firstIndex(of: "--autostart"),
   CommandLine.arguments.count > i + 1 {
    let on = CommandLine.arguments[i + 1] == "on"
    let ok = IsletPanel.setAutoStart(on)
    print(ok ? "autostart \(on ? "on" : "off") -> \(IsletPanel.plistPath)" : "autostart failed (run from inside Islet.app)")
    exit(ok ? 0 : 1)
}

app.setActivationPolicy(.accessory)
let panel = IsletPanel()
panel.orderFrontRegardless()
panel.makeKeyAndOrderFront(nil)
app.run()
