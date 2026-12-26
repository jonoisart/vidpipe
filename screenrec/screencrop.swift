// screencrop: crop a video by dragging a box over one of its frames.
//
//   screencrop in.mp4               writes in.crop.mp4 beside it
//   screencrop in.mp4 -o out.mp4
//   screencrop in.mp4 -b 1500       video bitrate in kbps (default: the source's)
//   screencrop in.mp4 --box x,y,w,h crop that box (video pixels) without opening the window
//   screencrop in.mp4 -s 360        (or --size 360) also scale the cropped video down to this short side (never up);
//                                   the default bitrate then shrinks with the pixel count
//
// In the window: drag to draw the box, drag inside it to move it, ←/→ steps through the
// video (10% per press) to pick a frame that shows what you want, Return crops, Esc cancels.
// Audio is copied as is; video is re-encoded to HEVC on the hardware encoder.
// Build: swiftc -O -swift-version 5 -o ~/.local/bin/screencrop screencrop.swift
import AppKit
import AVFoundation

func fail(_ msg: String) -> Never { FileHandle.standardError.write((msg + "\n").data(using: .utf8)!); exit(1) }

// MARK: - Options

var inPath: String?, outPath: String?, kbpsArg: Int?, shortArg: Int?, boxArg: CGRect?
var args = Array(CommandLine.arguments.dropFirst())
while !args.isEmpty {
    let a = args.removeFirst()
    switch a {
    case "-o": outPath = args.isEmpty ? nil : args.removeFirst()
    case "-b": kbpsArg = Int(args.isEmpty ? "" : args.removeFirst())
    case "--box":   // x,y,w,h in video pixels: crop without opening the window
        let v = (args.isEmpty ? "" : args.removeFirst()).split(separator: ",").compactMap { Double($0) }
        guard v.count == 4, v[2] >= 2, v[3] >= 2 else { fail("--box needs x,y,w,h") }
        boxArg = CGRect(x: v[0], y: v[1], width: Double(Int(v[2]) & ~1), height: Double(Int(v[3]) & ~1))
    case "-s", "--size": shortArg = Int(args.isEmpty ? "" : args.removeFirst())
    case "-h", "--help": print("screencrop <video> [-o out.mp4] [-b kbps] [-s short-side]"); exit(0)
    default:
        if a.hasPrefix("-") { fail("unknown option \(a). options: -o -b -s (or --size) --box -h") }
        inPath = a
    }
}
guard let inPath else { fail("usage: screencrop <video> [-o out.mp4] [-b kbps] [-s short-side]") }
if let s = shortArg, s < 100 { fail("-s is the short side in pixels, e.g. 360") }
let inURL = URL(fileURLWithPath: (inPath as NSString).expandingTildeInPath)
guard FileManager.default.fileExists(atPath: inURL.path) else { fail("no such file: \(inURL.path)") }
let outURL = outPath.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
    ?? inURL.deletingPathExtension().appendingPathExtension("crop.mp4")

// MARK: - Video facts and frames

let asset = AVURLAsset(url: inURL)
let semaphore = DispatchSemaphore(value: 0)
var videoSize = CGSize.zero, duration = 0.0, srcKbps = 600
Task {
    do {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { fail("no video track") }
        let (natural, transform, rate) = try await track.load(.naturalSize, .preferredTransform, .estimatedDataRate)
        let r = CGRect(origin: .zero, size: natural).applying(transform)
        videoSize = CGSize(width: abs(r.width), height: abs(r.height))
        duration = try await asset.load(.duration).seconds
        if rate > 0 { srcKbps = Int(rate / 1000) }
    } catch { fail("cannot read video: \(error.localizedDescription)") }
    semaphore.signal()
}
semaphore.wait()

let gen = AVAssetImageGenerator(asset: asset)
gen.appliesPreferredTrackTransform = true
gen.requestedTimeToleranceBefore = .zero
gen.requestedTimeToleranceAfter = .zero

func videoFrame(at t: Double) -> NSImage? {
    let time = CMTime(seconds: max(0, min(t, duration - 0.05)), preferredTimescale: 600)
    guard let cg = try? gen.copyCGImage(at: time, actualTime: nil) else { return nil }
    return NSImage(cgImage: cg, size: videoSize)
}

// MARK: - Crop view

final class CropView: NSView {
    var image: NSImage?
    var sel: NSRect?                       // view coordinates
    var dragStart: NSPoint?, moveOffset: NSPoint?
    var pos = 0.5                          // position in the video, 0..1
    var onDone: (CGRect?) -> Void = { _ in }

    override var acceptsFirstResponder: Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    var k: CGFloat { videoSize.width / bounds.width }   // video pixels per view point

    // Selection in video pixels, top-left origin, even sizes, clamped to the frame
    func pixelRect() -> CGRect? {
        guard let s = sel?.intersection(bounds), s.width > 4, s.height > 4 else { return nil }
        var x = (s.minX * k).rounded(), y = ((bounds.height - s.maxY) * k).rounded()
        var w = (s.width * k).rounded(), h = (s.height * k).rounded()
        w = CGFloat(Int(min(w, videoSize.width)) & ~1); h = CGFloat(Int(min(h, videoSize.height)) & ~1)
        x = min(max(0, x), videoSize.width - w); y = min(max(0, y), videoSize.height - h)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    override func mouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        if let s = sel, s.contains(p) { moveOffset = NSPoint(x: p.x - s.minX, y: p.y - s.minY) }
        else { dragStart = p; sel = nil }
    }
    override func mouseDragged(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        if let o = moveOffset, var s = sel {
            s.origin = NSPoint(x: min(max(0, p.x - o.x), bounds.width - s.width),
                               y: min(max(0, p.y - o.y), bounds.height - s.height))
            sel = s
        } else if let st = dragStart {
            let q = NSPoint(x: min(max(0, p.x), bounds.width), y: min(max(0, p.y), bounds.height))
            sel = NSRect(x: min(st.x, q.x), y: min(st.y, q.y), width: abs(q.x - st.x), height: abs(q.y - st.y))
        }
        needsDisplay = true
    }
    override func mouseUp(with e: NSEvent) { dragStart = nil; moveOffset = nil; needsDisplay = true }

    override func keyDown(with e: NSEvent) {
        switch e.keyCode {
        case 53: onDone(nil)                                   // Esc
        case 36, 76: if let r = pixelRect() { onDone(r) } else { NSSound.beep() }   // Return
        case 123, 124:                                         // ← →
            pos = min(1, max(0, pos + (e.keyCode == 124 ? 0.1 : -0.1)))
            if let img = videoFrame(at: pos * duration) { image = img }
            needsDisplay = true
        default: break
        }
    }

    override func draw(_ dirty: NSRect) {
        image?.draw(in: bounds)
        let dim = NSColor.black.withAlphaComponent(0.5)
        if let s = sel {
            // Dim everything outside the box
            let path = NSBezierPath(rect: bounds); path.append(NSBezierPath(rect: s)); path.windingRule = .evenOdd
            dim.setFill(); path.fill()
            NSColor.systemYellow.setStroke()
            let b = NSBezierPath(rect: s.insetBy(dx: 0.5, dy: 0.5)); b.lineWidth = 2; b.stroke()
        }
        let px = pixelRect()
        let t = Int(pos * duration)
        let text = (px.map { "\(Int($0.width))×\(Int($0.height)) at \(Int($0.minX)),\(Int($0.minY))   " } ?? "drag a box   ")
            + String(format: "frame %d:%02d   ←/→ change frame   Return = crop   Esc = cancel", t / 60, t % 60)
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium),
                                                    .foregroundColor: NSColor.white]
        let sz = (text as NSString).size(withAttributes: attrs)
        let box = NSRect(x: 8, y: 8, width: sz.width + 16, height: sz.height + 10)
        NSColor.black.withAlphaComponent(0.75).setFill(); NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
        (text as NSString).draw(at: NSPoint(x: box.minX + 8, y: box.minY + 5), withAttributes: attrs)
    }
}

// MARK: - Crop with ffmpeg

func ffmpegPath() -> String {
    for p in ["/opt/homebrew/opt/ffmpeg-full/bin/ffmpeg", "/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
    where FileManager.default.isExecutableFile(atPath: p) { return p }
    fail("ffmpeg not found (brew install ffmpeg)")
}

func crop(_ r: CGRect) {
    // optional downscale after the crop: even sizes, never bigger than the crop
    var outW = Int(r.width), outH = Int(r.height), scale = ""
    if let s = shortArg, min(outW, outH) > s {
        let k = Double(s) / Double(min(outW, outH))
        outW = max(2, Int((Double(outW) * k / 2).rounded()) * 2)
        outH = max(2, Int((Double(outH) * k / 2).rounded()) * 2)
        scale = ",scale=\(outW):\(outH):flags=lanczos"
    }
    let pixelRatio = Double(outW * outH) / Double(Int(videoSize.width) * Int(videoSize.height))
    let kbps = kbpsArg ?? (scale.isEmpty ? max(300, srcKbps) : max(150, Int(Double(srcKbps) * pixelRatio)))
    let part = outURL.deletingPathExtension().appendingPathExtension("part.mp4")
    print("cropping \(Int(r.width))×\(Int(r.height)) at \(Int(r.minX)),\(Int(r.minY))" + (scale.isEmpty ? "" : ", scaled to \(outW)×\(outH)") + ", \(kbps) kbps → \(outURL.path)")
    let p = Process()
    p.executableURL = URL(fileURLWithPath: ffmpegPath())
    p.arguments = ["-hide_banner", "-loglevel", "error", "-stats", "-nostdin", "-y", "-i", inURL.path,
                   "-map", "0:v:0", "-map", "0:a?",
                   "-vf", "crop=\(Int(r.width)):\(Int(r.height)):\(Int(r.minX)):\(Int(r.minY))" + scale,
                   "-fps_mode", "passthrough",
                   "-c:v", "hevc_videotoolbox", "-b:v", "\(kbps)k", "-tag:v", "hvc1",
                   "-c:a", "copy", "-movflags", "+faststart", part.path]
    do { try p.run() } catch { fail("could not run ffmpeg: \(error)") }
    p.waitUntilExit()
    guard p.terminationStatus == 0 else { try? FileManager.default.removeItem(at: part); fail("ffmpeg failed") }
    try? FileManager.default.removeItem(at: outURL)
    do { try FileManager.default.moveItem(at: part, to: outURL) } catch { fail("could not save: \(error)") }
    let mb = Double((try? FileManager.default.attributesOfItem(atPath: outURL.path)[.size] as? Int) ?? 0) / 1e6
    print(String(format: "saved %@ (%.1f MB)", outURL.path, mb))
}

// MARK: - Main

if let b = boxArg {
    guard b.maxX <= videoSize.width, b.maxY <= videoSize.height else { fail("--box is outside the \(Int(videoSize.width))×\(Int(videoSize.height)) video") }
    crop(b); exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)

// Window: the frame at up to 85% of the screen, same shape as the video
let vis = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
let fit = min(vis.width * 0.85 / videoSize.width, vis.height * 0.85 / videoSize.height, 1)
let viewSize = NSSize(width: (videoSize.width * fit).rounded(), height: (videoSize.height * fit).rounded())
let win = NSWindow(contentRect: NSRect(origin: .zero, size: viewSize), styleMask: [.titled, .closable],
                   backing: .buffered, defer: false)
win.title = "screencrop — \(inURL.lastPathComponent)  (\(Int(videoSize.width))×\(Int(videoSize.height)))"
let view = CropView(frame: NSRect(origin: .zero, size: viewSize))
view.image = videoFrame(at: duration / 2)
view.onDone = { r in
    win.orderOut(nil)
    guard let r else { print("cancelled"); exit(1) }
    DispatchQueue.global().async { crop(r); exit(0) }
}
win.contentView = view
win.center()
win.makeKeyAndOrderFront(nil)
win.makeFirstResponder(view)

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { false }
}
let delegate = AppDelegate()
app.delegate = delegate
NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: win, queue: .main) { _ in
    print("cancelled"); exit(1)
}
app.activate(ignoringOtherApps: true)
app.run()
