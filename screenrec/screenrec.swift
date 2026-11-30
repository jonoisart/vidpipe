// screenrec: record a window, an area or a whole display, with system audio, via ScreenCaptureKit.
//
//   screenrec            pick on screen: click a window (PiP players too), drag an area,
//                        Return = whole display under the cursor, Esc = cancel
//   screenrec -d         whole main display, no picker
//   screenrec -m         also record the microphone (its own audio track)
//   screenrec -A         an area records every app's sound (default: only the app under the area)
//   screenrec -s 1080    output short side in pixels (default 540, never upscales)
//   screenrec -b 1500    video bitrate in kbps (default 600)
//   screenrec -f 60      frame rate (default 30)
//   screenrec -o x.mp4   output file (default ~/Movies/screenrec_<date>.mp4)
//
// Sound: a window records its app's sound; an area records the app whose window is under its
// middle; the whole screen records everything. macOS separates sound by app, not by window.
// Stop with Ctrl-C. Recording also stops if the window being recorded closes.
// Build: swiftc -O -swift-version 5 -o ~/.local/bin/screenrec screenrec.swift
import AppKit
import CoreAudio
import AVFoundation
import ScreenCaptureKit

// MARK: - Options

var fps = 30, useMic = false, wholeDisplay = false
var shortSide = 540, kbps = 600, allAudio = false
var outURL: URL = {
    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd_HH.mm.ss"
    return FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Movies/screenrec_\(f.string(from: Date())).mp4")
}()

var args = Array(CommandLine.arguments.dropFirst())
while !args.isEmpty {
    let a = args.removeFirst()
    switch a {
    case "-m": useMic = true
    case "-A": allAudio = true
    case "-d": wholeDisplay = true
    case "-f": fps = Int(args.isEmpty ? "" : args.removeFirst()) ?? 30
    case "-s": shortSide = Int(args.isEmpty ? "" : args.removeFirst()) ?? 540
    case "-b": kbps = Int(args.isEmpty ? "" : args.removeFirst()) ?? 600
    case "-o": outURL = URL(fileURLWithPath: (args.isEmpty ? "" : args.removeFirst() as NSString).expandingTildeInPath)
    default:
        print("""
        screenrec [-d] [-m] [-A] [-s short_side] [-b kbps] [-f fps] [-o file.mp4]
          (no flags)  pick: click a window, drag an area, Return = whole display, Esc = cancel
          -d          whole main display, no picker
          -m          also record the microphone (own audio track)
          -A          an area records every app's sound (default: the app under the area)
          -s 1080     output short side in pixels (default 540, never upscales)
          -b 1500     video bitrate in kbps (default 600)
        Ctrl-C stops.
        """)
        exit(a == "-h" ? 0 : 2)
    }
}

enum Target {
    case window(SCWindow)
    case region(SCDisplay, CGRect, SCRunningApplication?)   // rect in the display's points, top-left origin; app = sound source
    case display(SCDisplay)
}

func fail(_ msg: String) -> Never { FileHandle.standardError.write((msg + "\n").data(using: .utf8)!); exit(1) }

// Global coordinates: ScreenCaptureKit and CGWindowList use points with a top-left origin on the
// primary display; AppKit uses a bottom-left origin. Flip y with the primary screen's height.
let primaryH = NSScreen.screens[0].frame.height
func toCG(_ p: NSPoint) -> CGPoint { CGPoint(x: p.x, y: primaryH - p.y) }
func toCocoa(_ r: CGRect) -> NSRect { NSRect(x: r.minX, y: primaryH - r.maxY, width: r.width, height: r.height) }

// MARK: - Picker overlay

final class KeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

final class PickerView: NSView {
    var hover: CGRect?                  // CG global
    var dragStart: CGPoint?, dragNow: CGPoint?
    var onPick: (Target?) -> Void = { _ in }
    var windows: [(SCWindow, CGRect)] = []   // front to back
    var displays: [SCDisplay] = []

    override var acceptsFirstResponder: Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    func globalPoint(_ e: NSEvent) -> CGPoint { toCG(window!.convertPoint(toScreen: e.locationInWindow)) }
    func viewRect(_ cg: CGRect) -> NSRect { window!.convertFromScreen(toCocoa(cg)) }
    func display(at p: CGPoint) -> SCDisplay? { displays.first { $0.frame.contains(p) } ?? displays.first }

    func updateHover(_ p: CGPoint) {
        hover = windows.first { $0.1.contains(p) }?.1
        for w in NSApp.windows { w.contentView?.needsDisplay = true }   // every screen redraws
    }
    override func mouseMoved(with e: NSEvent) { updateHover(globalPoint(e)) }
    override func mouseDown(with e: NSEvent) { dragStart = globalPoint(e); dragNow = dragStart }
    override func mouseDragged(with e: NSEvent) {
        dragNow = globalPoint(e)
        for w in NSApp.windows { w.contentView?.needsDisplay = true }
    }
    override func mouseUp(with e: NSEvent) {
        let p = globalPoint(e)
        guard let s = dragStart else { return }
        let r = CGRect(x: min(s.x, p.x), y: min(s.y, p.y), width: abs(p.x - s.x), height: abs(p.y - s.y))
        if r.width > 8 && r.height > 8, let d = display(at: CGPoint(x: r.midX, y: r.midY)) {
            let clipped = r.intersection(d.frame)
            // Sound comes from the app whose window is frontmost under the middle of the area
            let app = allAudio ? nil : windows.first(where: { $0.1.contains(CGPoint(x: r.midX, y: r.midY)) })?.0.owningApplication
            onPick(.region(d, clipped.offsetBy(dx: -d.frame.minX, dy: -d.frame.minY), app))
        } else if let w = windows.first(where: { $0.1.contains(p) })?.0 {
            onPick(.window(w))
        } else if let d = display(at: p) {
            onPick(.display(d))
        }
    }
    override func keyDown(with e: NSEvent) {
        switch e.keyCode {
        case 53: onPick(nil)                                              // Esc
        case 36, 76: onPick(display(at: toCG(NSEvent.mouseLocation)).map { .display($0) })  // Return
        default: break
        }
    }

    override func draw(_ dirty: NSRect) {
        NSColor.black.withAlphaComponent(0.25).setFill(); bounds.fill()
        var sel: CGRect?
        if let s = dragStart, let n = dragNow, abs(n.x - s.x) > 8 || abs(n.y - s.y) > 8 {
            sel = CGRect(x: min(s.x, n.x), y: min(s.y, n.y), width: abs(n.x - s.x), height: abs(n.y - s.y))
        } else { sel = hover }
        if let sel {
            let r = viewRect(sel)
            NSColor.systemBlue.withAlphaComponent(0.18).setFill(); r.fill(using: .copy)
            NSColor.systemBlue.setStroke()
            let path = NSBezierPath(rect: r.insetBy(dx: 1, dy: 1)); path.lineWidth = 3; path.stroke()
            let label = "\(Int(sel.width)) × \(Int(sel.height))" as NSString
            label.draw(at: NSPoint(x: r.minX + 8, y: r.maxY - 24), withAttributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.white])
        }
        if window?.screen == NSScreen.screens[0] {
            let hint = "click a window  ·  drag an area  ·  Return = whole screen  ·  Esc = cancel" as NSString
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 15, weight: .medium),
                                                        .foregroundColor: NSColor.white]
            let sz = hint.size(withAttributes: attrs)
            let box = NSRect(x: (bounds.width - sz.width) / 2 - 14, y: bounds.height - 90, width: sz.width + 28, height: sz.height + 14)
            NSColor.black.withAlphaComponent(0.7).setFill(); NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8).fill()
            hint.draw(at: NSPoint(x: box.minX + 14, y: box.minY + 7), withAttributes: attrs)
        }
    }
}

var overlayWindows: [NSWindow] = []

func pick(_ content: SCShareableContent, done: @escaping (Target?) -> Void) {
    // On-screen windows front to back (CGWindowList order), matched to ScreenCaptureKit windows.
    let byID = Dictionary(uniqueKeysWithValues: content.windows.map { ($0.windowID, $0) })
    let skipOwners: Set<String> = ["Dock", "Window Server", "Control Center", "SystemUIServer", "Notification Center"]
    let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    var wins: [(SCWindow, CGRect)] = []
    for i in info {
        guard let id = i[kCGWindowNumber as String] as? CGWindowID, let w = byID[id],
              let layer = i[kCGWindowLayer as String] as? Int, layer < 24,
              (i[kCGWindowOwnerPID as String] as? pid_t) != getpid(),
              !skipOwners.contains(i[kCGWindowOwnerName as String] as? String ?? ""),
              let b = i[kCGWindowBounds as String] as? NSDictionary,
              let r = CGRect(dictionaryRepresentation: b), r.width > 40, r.height > 40 else { continue }
        wins.append((w, r))
    }
    for screen in NSScreen.screens {
        let w = KeyWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.level = .screenSaver; w.isOpaque = false; w.backgroundColor = .clear
        w.acceptsMouseMovedEvents = true; w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let v = PickerView(frame: NSRect(origin: .zero, size: screen.frame.size))
        v.windows = wins; v.displays = content.displays
        v.onPick = { t in
            for o in overlayWindows { o.orderOut(nil) }
            overlayWindows.removeAll()
            done(t)
        }
        w.contentView = v
        w.setFrame(screen.frame, display: true)
        w.makeKeyAndOrderFront(nil)
        overlayWindows.append(w)
    }
    NSApp.activate(ignoringOtherApps: true)
    if let main = overlayWindows.first { main.makeKey(); main.makeFirstResponder(main.contentView) }
}

// MARK: - Who is playing sound

let pipBundle = "com.apple.PIPAgent"

/// Apps currently sending out sound, as ScreenCaptureKit apps. Uses Core Audio's process list
/// (macOS 14.2+). Helper processes are mapped to their app: Chrome-style helpers by bundle-ID
/// prefix, WebKit's media process to Safari.
func appsPlayingSound(_ content: SCShareableContent) -> [SCRunningApplication] {
    func get<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ initial: T) -> T {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var v = initial; var size = UInt32(MemoryLayout<T>.size)
        _ = withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, $0) }
        return v
    }
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                          mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    let sys = AudioObjectID(kAudioObjectSystemObject)
    guard AudioObjectGetPropertyDataSize(sys, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(sys, &addr, 0, nil, &size, &ids) == noErr else { return [] }

    var found: [SCRunningApplication] = []
    for id in ids where get(id, kAudioProcessPropertyIsRunningOutput, UInt32(0)) != 0 {
        let pid: pid_t = get(id, kAudioProcessPropertyPID, pid_t(0))
        guard pid != getpid() else { continue }
        let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
        let app = content.applications.first { $0.processID == pid }
            ?? content.applications.first { !$0.bundleIdentifier.isEmpty && bundle.hasPrefix($0.bundleIdentifier + ".") }
            ?? (bundle.hasPrefix("com.apple.WebKit") ? content.applications.first { $0.bundleIdentifier == "com.apple.Safari" } : nil)
        if let app, app.bundleIdentifier != pipBundle, !found.contains(where: { $0.processID == app.processID }) {
            found.append(app)
        }
    }
    return found
}

// MARK: - Recording

// ScreenCaptureKit delivers frames and audio; AVAssetWriter encodes them at the size and
// bitrate we choose (SCRecordingOutput can't set a bitrate). All callbacks run on `q`.
final class Recorder: NSObject, SCStreamDelegate, SCStreamOutput {
    var stream: SCStream?
    var audioStream: SCStream?          // area mode: only the chosen app's sound
    var writer: AVAssetWriter?
    var vIn: AVAssetWriterInput?, sysIn: AVAssetWriterInput?, micIn: AVAssetWriterInput?
    var sessionStarted = false
    let q = DispatchQueue(label: "screenrec.capture")
    var started = Date(), stoppedAt: Date?
    var timer: Timer?
    var stopping = false, finished = false

    func start(_ target: Target) async throws {
        let cfg = SCStreamConfiguration()
        let filter: SCContentFilter
        let size: CGSize
        let what: String
        var soundApps: (SCDisplay, [SCRunningApplication])?   // set: a separate audio-only stream
        var soundName = "all"
        var pip = false
        switch target {
        case .window(let w):
            filter = SCContentFilter(desktopIndependentWindow: w); size = w.frame.size
            what = "window '\(w.title ?? "")' (\(w.owningApplication?.applicationName ?? "?"))"
            soundName = w.owningApplication?.applicationName ?? "this window's app"
            pip = w.owningApplication?.bundleIdentifier == pipBundle
        case .display(let d):
            filter = SCContentFilter(display: d, excludingWindows: []); size = d.frame.size
            what = "whole display"
        case .region(let d, let r, let app):
            filter = SCContentFilter(display: d, excludingWindows: []); size = r.size
            if let app {
                if app.bundleIdentifier == pipBundle { pip = true }
                else { soundApps = (d, [app]); soundName = app.applicationName }
            }
            cfg.sourceRect = r
            what = "area \(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))×\(Int(r.height))"
        }
        // A PiP window belongs to PIPAgent, which makes no sound: record whichever apps are playing
        if pip {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            let d: SCDisplay? = {
                if case .region(let d, _, _) = target { return d }
                if case .window(let w) = target { return content.displays.first { $0.frame.contains(CGPoint(x: w.frame.midX, y: w.frame.midY)) } ?? content.displays.first }
                return nil
            }()
            let playing = allAudio ? [] : appsPlayingSound(content)
            if let d {
                soundApps = (d, playing)                  // empty list = every app
                soundName = playing.isEmpty ? "all" : playing.map(\.applicationName).joined(separator: ", ")
            }
            print(playing.isEmpty ? "picture-in-picture: nothing playing yet, recording every app's sound"
                                  : "picture-in-picture: recording sound from \(soundName)")
        }

        // Output size: short side = shortSide (never upscale), same shape as the source, even numbers
        let scale = CGFloat(filter.pointPixelScale)
        let srcW = size.width * scale, srcH = size.height * scale
        let k = min(1, CGFloat(shortSide) / min(srcW, srcH))
        let w = max(2, Int((srcW * k).rounded()) & ~1), h = max(2, Int((srcH * k).rounded()) & ~1)

        cfg.width = w; cfg.height = h
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        cfg.showsCursor = true
        cfg.queueDepth = 6
        cfg.capturesAudio = soundApps == nil               // system audio, no loopback driver needed
        cfg.excludesCurrentProcessAudio = true
        cfg.sampleRate = 48000; cfg.channelCount = 2
        cfg.captureMicrophone = useMic

        // Writer: HEVC at the chosen bitrate, system audio and mic as separate AAC tracks
        try? FileManager.default.removeItem(at: outURL)
        let wr = try AVAssetWriter(outputURL: outURL, fileType: .mp4)
        wr.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)   // playable if killed
        let v = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: w, AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: kbps * 1000,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: fps * 2,
            ],
        ])
        v.expectsMediaDataInRealTime = true
        func aac(_ ch: Int, _ bps: Int) -> AVAssetWriterInput {
            let i = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: ch, AVEncoderBitRateKey: bps])
            i.expectsMediaDataInRealTime = true
            return i
        }
        let sys = aac(2, 96_000)
        wr.add(v); wr.add(sys)
        if useMic { let m = aac(1, 64_000); wr.add(m); micIn = m }
        guard wr.startWriting() else { throw wr.error ?? NSError(domain: "screenrec", code: 1) }
        writer = wr; vIn = v; sysIn = sys

        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: q)
        try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: q)
        if useMic { try s.addStreamOutput(self, type: .microphone, sampleHandlerQueue: q) }
        if let (d, apps) = soundApps {
            // Audio-only stream filtered to these apps (none = every app); its tiny video is never read
            let acfg = SCStreamConfiguration()
            acfg.width = 2; acfg.height = 2
            acfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            acfg.capturesAudio = true; acfg.excludesCurrentProcessAudio = true
            acfg.sampleRate = 48000; acfg.channelCount = 2
            let af = apps.isEmpty ? SCContentFilter(display: d, excludingApplications: [], exceptingWindows: [])
                                  : SCContentFilter(display: d, including: apps, exceptingWindows: [])
            let a = SCStream(filter: af, configuration: acfg, delegate: self)
            try a.addStreamOutput(self, type: .audio, sampleHandlerQueue: q)
            try await a.startCapture()
            audioStream = a
        }
        try await s.startCapture()
        stream = s
        started = Date()
        print("recording \(what), \(w)×\(h) @ \(fps) fps, \(kbps) kbps, audio: \(soundName == "all" ? "all apps" : soundName)\(useMic ? " + mic" : "")")
        print("→ \(outURL.path)   (Ctrl-C to stop)")
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            let t = Int(Date().timeIntervalSince(self.started))
            FileHandle.standardOutput.write(String(format: "\r  %02d:%02d:%02d ", t / 3600, t / 60 % 60, t % 60).data(using: .utf8)!)
        }
    }

    // SCStreamOutput: runs on q
    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let wr = writer, wr.status == .writing, !stopping, sb.isValid else { return }
        switch type {
        case .screen:
            // Only complete frames carry an image (others are idle/blank notices)
            guard let info = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
                  let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete else { return }
            if !sessionStarted { wr.startSession(atSourceTime: sb.presentationTimeStamp); sessionStarted = true }
            if vIn!.isReadyForMoreMediaData { vIn!.append(sb) }
        case .audio:
            if sessionStarted, sysIn!.isReadyForMoreMediaData { sysIn!.append(sb) }
        case .microphone:
            if sessionStarted, let m = micIn, m.isReadyForMoreMediaData { m.append(sb) }
        @unknown default: break
        }
    }

    func stop() {
        if stopping { return }                      // a second Ctrl-C or a stream error while stopping
        stopping = true
        guard let s = stream else { exit(0) }       // stopped before recording began
        stoppedAt = Date()
        timer?.invalidate()
        Task {
            try? await s.stopCapture()
            try? await self.audioStream?.stopCapture()
            self.q.async {                          // after the last sample has been handled
                guard let wr = self.writer, wr.status == .writing else {
                    DispatchQueue.main.async { self.finish(self.writer?.error) }; return
                }
                [self.vIn, self.sysIn, self.micIn].forEach { $0?.markAsFinished() }
                wr.finishWriting { DispatchQueue.main.async { self.finish(wr.status == .completed ? nil : wr.error) } }
            }
        }
    }

    func finish(_ err: Error?) {
        guard !finished else { return }
        finished = true
        if let err { fail("\nrecording failed: \(err.localizedDescription)") }
        let t = (stoppedAt ?? Date()).timeIntervalSince(started)
        let mb = Double((try? FileManager.default.attributesOfItem(atPath: outURL.path)[.size] as? Int) ?? 0) / 1e6
        print(String(format: "\nsaved %@  (%.1fs, %.1f MB)", outURL.path, t, mb))
        exit(0)
    }

    // SCStreamDelegate: e.g. the recorded window closed
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { if !self.stopping { print("\nstream stopped: \(error.localizedDescription)") }; self.stop() }
    }
}

// MARK: - Main

let recorder = Recorder()
var sigSources: [DispatchSourceSignal] = []
for sig in [SIGINT, SIGTERM] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler { recorder.stop() }
    src.resume()
    sigSources.append(src)
}

func begin(_ target: Target?) {
    guard let target else { print("cancelled"); exit(1) }
    // Give the overlay a moment to leave the screen so it isn't in the first frames
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
        Task { @MainActor in
            do { try await recorder.start(target) }
            catch { fail("could not start: \(error.localizedDescription)") }
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
Task { @MainActor in
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        if wholeDisplay {
            let mainID = CGMainDisplayID()
            begin((content.displays.first { $0.displayID == mainID } ?? content.displays.first).map { .display($0) })
        } else {
            pick(content, done: begin)
        }
    } catch {
        fail("no screen access: \(error.localizedDescription)\nAllow your terminal under System Settings → Privacy & Security → Screen Recording.")
    }
}
app.run()
