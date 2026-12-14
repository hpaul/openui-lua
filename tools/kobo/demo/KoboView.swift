// The window of tools/kobo/mirror.sh: shows the Kobo's screen, sharp on a
// Retina display (one Kobo pixel per screen pixel at the default size).
// Development tooling. mirror.mts builds it with swiftc into
// .local/kobo-demo/ and feeds it on stdin:
//
//   "F" u16 width, u16 height, then width*height grey bytes   a frame
//   "T" u16 length, then UTF-8 text                           the subtitle
//
// It exits when stdin ends or the window is closed.
//
//   KoboView [content height in points]

import AppKit

final class Viewer: NSObject, NSApplicationDelegate, NSWindowDelegate {
  let window: NSWindow
  let layer = CALayer()
  var size = NSSize(width: 1264, height: 1680)

  init(height: CGFloat) {
    let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let h = min(height, screen.height - 40)
    let w = (h * size.width / size.height).rounded()
    let rect = NSRect(x: screen.maxX - w - 12, y: screen.maxY - h - 40, width: w, height: h)
    window = NSWindow(contentRect: rect, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                      backing: .buffered, defer: false)
    super.init()
    window.title = "Kobo"
    window.contentAspectRatio = size
    window.isReleasedWhenClosed = false
    window.delegate = self
    let view = NSView(frame: NSRect(origin: .zero, size: rect.size))
    view.wantsLayer = true
    layer.backgroundColor = NSColor.white.cgColor
    layer.contentsGravity = .resizeAspect
    layer.magnificationFilter = .linear
    layer.minificationFilter = .trilinear
    view.layer = layer
    window.contentView = view
  }

  func applicationDidFinishLaunching(_ note: Notification) {
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    Thread { self.readLoop() }.start()
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }

  func show(_ image: CGImage, _ w: Int, _ h: Int) {
    if CGFloat(w) != size.width || CGFloat(h) != size.height {
      size = NSSize(width: w, height: h)
      window.contentAspectRatio = size
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.contents = image
    CATransaction.commit()
  }

  func readLoop() {
    let input = FileHandle.standardInput
    func exact(_ n: Int) -> Data? {
      var data = Data()
      while data.count < n {
        guard let chunk = try? input.read(upToCount: n - data.count), !chunk.isEmpty else { return nil }
        data.append(chunk)
      }
      return data
    }
    func u16(_ d: Data, _ at: Int) -> Int { Int(d[d.startIndex + at]) | Int(d[d.startIndex + at + 1]) << 8 }
    while let kind = exact(1) {
      if kind.first == UInt8(ascii: "F") {
        guard let head = exact(4) else { break }
        let w = u16(head, 0), h = u16(head, 2)
        guard w > 0, h > 0, let pixels = exact(w * h), let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { break }
        DispatchQueue.main.async { self.show(image, w, h) }
      } else if kind.first == UInt8(ascii: "T") {
        guard let head = exact(2) else { break }
        let n = u16(head, 0)
        guard let text = n > 0 ? exact(n) : Data() else { break }
        let s = String(decoding: text, as: UTF8.self)
        DispatchQueue.main.async { self.window.subtitle = s }
      } else {
        break
      }
    }
    DispatchQueue.main.async { NSApp.terminate(nil) }
  }
}

let height = CommandLine.arguments.count > 1 ? CGFloat(Double(CommandLine.arguments[1]) ?? 840) : 840
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let viewer = Viewer(height: height)
app.delegate = viewer
app.run()
