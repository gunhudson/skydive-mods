import CoreGraphics
import Darwin
import Foundation

// BluePointerTracker — tracks DoubleMouse's blue pointer overlay window directly.
// Spawned by Hammerspoon (inherits Screen Recording permission; zero new permissions needed).
// Sleeps at 0% CPU until stdin receives "START"; stops on "STOP"; exits cleanly on EOF/"QUIT".
// Never touches the system cursor or posts any input events.

typealias CGWindowListCreateImageFn = @convention(c) (CGRect, UInt32, CGWindowID, UInt32) -> Unmanaged<CGImage>?

private let cgWindowListCreateImage: CGWindowListCreateImageFn? = {
    guard let sym = dlsym(dlopen(nil, RTLD_NOW), "CGWindowListCreateImage") else { return nil }
    return unsafeBitCast(sym, to: CGWindowListCreateImageFn.self)
}()

// CGWindowListOption.optionIncludingWindow = 1 << 3 = 8
// CGWindowImageOption.boundsIgnoreFraming (1) | .nominalResolution (16) = 17
private let kOptIncludingWindow: UInt32 = 8
private let kImgNominalNoFraming: UInt32 = 17

struct OverlayWin {
    let id: CGWindowID
    let bounds: CGRect
}

func fetchDoubleMouseWindows() -> [OverlayWin] {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
        return []
    }
    var out: [OverlayWin] = []
    for info in list {
        guard (info[kCGWindowOwnerName as String] as? String) == "DoubleMouse" else { continue }
        guard let num = info[kCGWindowNumber as String] as? UInt32 else { continue }
        guard let bdict = info[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: bdict as CFDictionary) else { continue }
        if rect.width >= 100 && rect.height >= 100 {
            out.append(OverlayWin(id: num, bounds: rect))
        }
    }
    return out
}

func scanPointer(in win: OverlayWin, crop: CGRect?, step: Int) -> CGPoint? {
    guard let capture = cgWindowListCreateImage else { return nil }
    let rect: CGRect
    if let c = crop {
        let inter = c.intersection(win.bounds).integral
        if inter.isNull || inter.width < 4 || inter.height < 4 { return nil }
        rect = inter
    } else {
        rect = win.bounds
    }
    guard let img = capture(rect, kOptIncludingWindow, win.id, kImgNominalNoFraming)?.takeRetainedValue() else {
        return nil
    }
    let w = img.width
    let h = img.height
    guard w > 0, h > 0, let dp = img.dataProvider, let data = dp.data else { return nil }
    guard let ptr = CFDataGetBytePtr(data) else { return nil }
    let bpr = img.bytesPerRow
    let bpp = img.bitsPerPixel / 8
    guard bpp >= 4 else { return nil }

    // Find the top band of the blue arrow cursor.
    // On step == 1, average X weighted by alpha across the top 2 core rows to eliminate
    // +/-1-2px horizontal antialiasing jitter while staying locked onto the arrow tip.
    var coreMinY = Int.max
    var coreSumX: Double = 0
    var coreSumY: Double = 0
    var coreWeight: Double = 0
    var softMinY = Int.max
    var softTipX = Int.max

    let bandRows = (step == 1) ? 2 : max(step, 2)

    for y in stride(from: 0, to: h, by: step) {
        let row = ptr.advanced(by: y * bpr)
        for x in stride(from: 0, to: w, by: step) {
            let a = row[x * bpp + 3]
            if a > 30 {
                if y < softMinY || (y == softMinY && x < softTipX) {
                    softMinY = y
                    softTipX = x
                }
                if a > 80 {
                    if coreMinY == Int.max {
                        coreMinY = y
                    }
                    if y < coreMinY + bandRows {
                        let wt = Double(a)
                        coreSumX += Double(x) * wt
                        coreSumY += Double(y) * wt
                        coreWeight += wt
                    }
                }
            }
        }
        if coreMinY != Int.max && y >= coreMinY + bandRows {
            break
        }
    }

    let bestX: Double
    let bestY: Double
    if coreWeight > 0 {
        bestX = coreSumX / coreWeight
        bestY = Double(coreMinY) + (coreSumY / coreWeight - Double(coreMinY)) * 0.35
    } else if softMinY != Int.max {
        bestX = Double(softTipX)
        bestY = Double(softMinY)
    } else {
        return nil
    }

    let scaleX = rect.width / CGFloat(w)
    let scaleY = rect.height / CGFloat(h)
    return CGPoint(
        x: rect.origin.x + CGFloat(bestX) * scaleX,
        y: rect.origin.y + CGFloat(bestY) * scaleY
    )
}

final class Tracker {
    private var windows: [OverlayWin] = []
    private var lastWinID: CGWindowID? = nil
    private var lastPt: CGPoint? = nil
    private var velX: CGFloat = 0
    private var velY: CGFloat = 0

    func refreshWindows() {
        windows = fetchDoubleMouseWindows()
    }

    func resetVelocity() {
        velX = 0
        velY = 0
    }

    private func updatePoint(_ pt: CGPoint) {
        if let prev = lastPt {
            let dx = pt.x - prev.x
            let dy = pt.y - prev.y
            // Clamp velocity prediction to avoid overshooting on display jumps
            if abs(dx) < 250 && abs(dy) < 250 {
                velX = velX * 0.4 + dx * 0.6
                velY = velY * 0.4 + dy * 0.6
            } else {
                velX = 0
                velY = 0
            }
        }
        lastPt = pt
    }

    private func refine(win: OverlayWin, approx: CGPoint) -> CGPoint {
        let box = CGRect(x: approx.x - 36, y: approx.y - 36, width: 72, height: 72)
        return scanPointer(in: win, crop: box, step: 1) ?? approx
    }

    func locate(allowRefresh: Bool = true) -> CGPoint? {
        if windows.isEmpty {
            refreshWindows()
        }
        if windows.isEmpty { return nil }

        // 1. Fast path: tight velocity-predicted crop around last known position.
        if let wid = lastWinID, let lp = lastPt, let win = windows.first(where: { $0.id == wid }) {
            let predX = lp.x + velX * 0.65
            let predY = lp.y + velY * 0.65
            let fastBox = CGRect(x: predX - 95, y: predY - 95, width: 190, height: 190)
            if let pt = scanPointer(in: win, crop: fastBox, step: 1) {
                updatePoint(pt)
                return pt
            }
            // 2. Medium recovery: fast sweep on same display.
            let medBox = CGRect(x: lp.x - 360, y: lp.y - 360, width: 720, height: 720)
            if let approx = scanPointer(in: win, crop: medBox, step: 2) {
                let pt = refine(win: win, approx: approx)
                updatePoint(pt)
                return pt
            }
        }

        // 3. Full-window search (last display first, then remaining displays).
        let ordered: [OverlayWin]
        if let wid = lastWinID {
            ordered = windows.filter { $0.id == wid } + windows.filter { $0.id != wid }
        } else {
            ordered = windows
        }
        for win in ordered {
            if let approx = scanPointer(in: win, crop: nil, step: 4) {
                let pt = refine(win: win, approx: approx)
                lastWinID = win.id
                resetVelocity()
                lastPt = pt
                return pt
            }
        }

        // 4. Refresh overlay windows in case DoubleMouse recreated them.
        if allowRefresh {
            refreshWindows()
            return locate(allowRefresh: false)
        }
        return nil
    }
}

final class State: @unchecked Sendable {
    let lock = NSLock()
    let wake = DispatchSemaphore(value: 0)
    var running = false
    var quit = false
}

let state = State()
let tracker = Tracker()

func emit(_ line: String) {
    fputs(line + "\n", stdout)
    fflush(stdout)
}

let reader = Thread {
    while let line = readLine(strippingNewline: true) {
        let cmd = line.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if cmd == "START" {
            state.lock.lock()
            let wasRunning = state.running
            state.running = true
            state.lock.unlock()
            if !wasRunning { state.wake.signal() }
        } else if cmd == "STOP" {
            state.lock.lock()
            state.running = false
            state.lock.unlock()
        } else if cmd == "ONCE" {
            tracker.refreshWindows()
            if let pt = tracker.locate(allowRefresh: false) {
                emit(String(format: "PT %.2f %.2f", pt.x, pt.y))
            } else {
                emit("NONE")
            }
        } else if cmd == "QUIT" {
            state.lock.lock()
            state.running = false
            state.quit = true
            state.lock.unlock()
            state.wake.signal()
            return
        }
    }
    state.lock.lock()
    state.running = false
    state.quit = true
    state.lock.unlock()
    state.wake.signal()
}
reader.start()

if CommandLine.arguments.contains("--once") {
    tracker.refreshWindows()
    if let pt = tracker.locate(allowRefresh: false) {
        emit(String(format: "PT %.2f %.2f", pt.x, pt.y))
        exit(0)
    } else {
        emit("NONE")
        exit(0)
    }
}

emit("READY")

let targetInterval = 1.0 / 120.0
var refreshedOnStart = false

while true {
    state.lock.lock()
    let shouldQuit = state.quit
    let isRunning = state.running
    state.lock.unlock()

    if shouldQuit { break }
    if !isRunning {
        refreshedOnStart = false
        tracker.resetVelocity()
        state.wake.wait()
        continue
    }

    let t0 = CFAbsoluteTimeGetCurrent()
    if !refreshedOnStart {
        tracker.refreshWindows()
        tracker.resetVelocity()
        refreshedOnStart = true
    }
    if let pt = tracker.locate(allowRefresh: true) {
        emit(String(format: "PT %.2f %.2f", pt.x, pt.y))
    }

    let elapsed = CFAbsoluteTimeGetCurrent() - t0
    let remain = targetInterval - elapsed
    if remain > 0.001 {
        usleep(useconds_t(remain * 1_000_000))
    }
}
