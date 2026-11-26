import AppKit
import Foundation
import SwiftTerm

/// `FENRIR_SELFTEST=scrolldraw`: prints a box-drawn table with wide, combining and Vietnamese text, scrolls
/// up and down, and compares what the window composited with a fresh render of the buffer.
@MainActor
enum ScrollDrawSelfTest {
    static func run(_ model: AppModel) async {
        let env = ProcessInfo.processInfo.environment
        let dir = env["FENRIR_SHOTS_DIR"] ?? SelfTest.tempDir("fenrir-shots")
        let tag = env["FENRIR_SHOT_TAG"] ?? "after"
        model.add(name: "scrolldraw", path: SelfTest.tempDir("fenrir-scrolldraw"), host: nil)
        let id = model.selectedSessionID!
        let view = model.selectedSession!.term.view
        await SelfTest.pause(3)
        NSApp.activate(ignoringOtherApps: true)
        view.window?.makeKeyAndOrderFront(nil)
        let script = SelfTest.tempDir("fenrir-scrolldraw") + "/table.sh"
        let body = """
        #!/bin/sh
        clear
        for i in $(seq 1 24); do
        printf '┌──────────────┬────────────────────┬────────┐\\n'
        printf '│ Tiếng Việt %s │ Đây là bảng có dấu │ 日本語 │\\n' $i
        printf '│ e\\314\\201 a\\314\\200 combining │ ký tự rộng ＡＢＣ  │ ✔ ok   │\\n'
        printf 'Vie\\314\\243\\314\\202t u\\314\\233\\314\\211 ⏺\\357\\270\\217 ❯ ﬁ -> == │ |\\n'
        printf '├──────────────┼────────────────────┼────────┤\\n'
        done
        printf '└──────────────┴────────────────────┴────────┘\\n'
        """
        try? body.write(toFile: script, atomically: true, encoding: .utf8)
        SelfTest.type(model, id, "sh \(script)\n")
        await SelfTest.pause(2)

        func wheel(_ dy: Int32) {
            guard let content = view.window?.contentView,
                  let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0),
                  let ev = NSEvent(cgEvent: cg) else { return }
            let pt = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: content)
            (content.hitTest(pt) ?? view).scrollWheel(with: ev)
        }
        /// Fresh render of the buffer, flattened over the terminal background, as pixel rows.
        func reference() -> NSBitmapImageRep? {
            let s = view.window?.backingScaleFactor ?? 2
            let w = Int(view.bounds.width * s), h = Int(view.bounds.height * s)
            guard let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
                                             hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
            out.size = view.bounds.size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: out)
            view.nativeBackgroundColor.setFill()
            NSRect(origin: .zero, size: view.bounds.size).fill()
            view.draw(view.bounds)
            NSGraphicsContext.restoreGraphicsState()
            return out
        }
        func screen() -> NSBitmapImageRep? {
            guard let w = view.window,
                  let img = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(w.windowNumber), [.boundsIgnoreFraming]) else { return nil }
            let s = CGFloat(img.width) / w.frame.width
            let r = view.convert(view.bounds, to: nil)
            let crop = CGRect(x: r.minX * s, y: (w.frame.height - r.maxY) * s, width: r.width * s, height: r.height * s)
            guard let c = img.cropping(to: crop) else { return nil }
            return NSBitmapImageRep(cgImage: c)
        }
        func compare(_ label: String) {
            guard let a = reference(), let b = screen() else { SelfTest.log("FAIL \(label): capture unavailable"); return }
            let w = min(a.pixelsWide, b.pixelsWide), h = min(a.pixelsHigh, b.pixelsHigh)
            // Rows (cell-height bands) whose pixels differ by more than a small tolerance; the caret row is skipped.
            let cell = Int(view.bounds.height / CGFloat(view.getTerminal().rows) * (view.window?.backingScaleFactor ?? 2))
            let caretBand = view.getTerminal().buffer.y
            func pixels(_ r: NSBitmapImageRep) -> [UInt8] {
                var buf = [UInt8](repeating: 0, count: w * h * 4)
                guard let cg = r.cgImage, let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return buf }
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
                return buf
            }
            let pa = pixels(a), pb = pixels(b)
            var badRows: [Int] = []
            var band = 0
            while band * cell < h {
                var diff = 0
                for y in (band * cell)..<min((band + 1) * cell, h) {
                    for x in 0..<w {
                        let i = (y * w + x) * 4
                        if abs(Int(pa[i]) - Int(pb[i])) + abs(Int(pa[i + 1]) - Int(pb[i + 1])) + abs(Int(pa[i + 2]) - Int(pb[i + 2])) > 300 { diff += 1 }
                    }
                }
                if diff > 40 && band != caretBand { badRows.append(band) }
                band += 1
            }
            SelfTest.log("\(badRows.isEmpty ? "PASS" : "FAIL") \(label): yDisp=\(view.getTerminal().buffer.yDisp) mismatched rows=\(badRows)")
            try? a.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(tag)-\(label)-buffer.png"))
            try? b.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(tag)-\(label)-screen.png"))
        }
        await SelfTest.pause(0.5)
        compare("bottom")
        for round in 1...3 {
            for _ in 0..<6 { wheel(30); await SelfTest.pause(0.05) }
            await SelfTest.pause(0.4)
            compare("up\(round)")
            for _ in 0..<4 { wheel(-30); await SelfTest.pause(0.05) }
            await SelfTest.pause(0.4)
            compare("down\(round)")
        }
    }
}
