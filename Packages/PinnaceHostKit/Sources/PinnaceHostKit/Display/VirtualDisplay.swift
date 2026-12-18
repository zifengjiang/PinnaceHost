import AppKit
import CGVirtualDisplay
// Its key constants are C globals Swift takes for mutable state; ColorSync never changes them.
@preconcurrency import ColorSync
import CoreGraphics
import Foundation
import OSLog
import PinnaceProtocol

private let log = Logger.host("VirtualDisplay")

/// A display that exists only for the phone, HiDPI where macOS allows it, made with CoreGraphics' private virtual
/// display API.
///
/// It goes away when this object does, except while the Mac's own displays sleep: WindowServer then puts off removing
/// it until they wake. So the host keeps them awake until it lets its last display go.
@MainActor
public final class VirtualDisplay {
  private let display: CGVirtualDisplay
  public private(set) var geometry: DisplaySize
  /// HDR only when the phone shows it: apps draw differently on an HDR display, and pay for it, as Mail's web views do
  /// moving onto one, even when the stream would show none of it.
  public let highDynamicRange: Bool
  /// Points at the bottom of the display that no window and no pointer uses and the stream leaves out. The Dock comes
  /// up on a display when the pointer reaches its bottom edge, which the pointer then can't.
  public nonisolated static let dockStrip = 32
  /// The menu bar's height in points when macOS puts one on the display, 0 when it doesn't (and 0 in `.fullDesktop`).
  public private(set) var menuBarHeight = 0
  private var savedSingleAppMenuBarHeight = 0
  public private(set) var desktopMode: DesktopMode = .singleApp

  public struct FullDesktopModeSpec: Equatable, Sendable {
    public var pointWidth: Int
    public var pointHeight: Int
    public var pixelsPerPoint: Int
    public var pixelSize: DisplaySize {
      DisplaySize(width: pointWidth * pixelsPerPoint, height: pointHeight * pixelsPerPoint)
    }

    public init(pointWidth: Int, pointHeight: Int, pixelsPerPoint: Int) {
      self.pointWidth = pointWidth
      self.pointHeight = pointHeight
      self.pixelsPerPoint = pixelsPerPoint
    }
  }

  public var id: CGDirectDisplayID { display.displayID }

  public init?(_ geometry: DisplaySize, highDynamicRange: Bool) async {
    let descriptor = CGVirtualDisplayDescriptor()
    descriptor.queue = .main
    descriptor.name = "Pinnace"
    descriptor.maxPixelsWide = 4096
    descriptor.maxPixelsHigh = 4096
    descriptor.sizeInMillimeters = CGSize(width: 70, height: 150)
    descriptor.vendorID = 0x5049
    descriptor.productID = 0x4E41
    // Display P3, an iPhone screen's gamut.
    descriptor.redPrimary = CGPoint(x: 0.680, y: 0.320)
    descriptor.greenPrimary = CGPoint(x: 0.265, y: 0.690)
    descriptor.bluePrimary = CGPoint(x: 0.150, y: 0.060)
    descriptor.whitePoint = CGPoint(x: 0.3127, y: 0.3290)
    descriptor.terminationHandler = { _, _ in }
    // ColorSync registers a device for good for every serial it sees, and after any display change reads its whole
    // registry once per device. Input methods wait for that, and every app coming forward waits for its input method:
    // 10 s and more with a couple of hundred devices. So displays share the lowest serials, each taking the first that
    // no other display holds, one still held being refused, and the host never adds more than 4 devices: one phone's,
    // the spare, and one of each still going away.
    guard let display = (1...4).firstNonNil({ (serial: UInt32) -> CGVirtualDisplay? in
      descriptor.serialNum = serial
      return CGVirtualDisplay(descriptor: descriptor)
    }) else { return nil }
    log.notice("Display \(display.displayID) made with serial \(descriptor.serialNum)")
    self.display = display
    self.geometry = geometry
    self.highDynamicRange = highDynamicRange
    // The first mode a new display gets is its 1x one, however HiDPI its settings; only a later change picks the
    // HiDPI mode. Start one point narrower (so 4096-capped widths never overflow 4096) and then apply the real size.
    let initial = usablePoints(for: geometry, chrome: Self.dockStrip)
    let probeWidth = max(1, initial.width - 1)
    await apply(width: probeWidth, height: initial.height + Self.dockStrip)
    menuBarHeight = measureMenuBar()
    savedSingleAppMenuBarHeight = menuBarHeight
    // Virtual machines that ignore `hiDPI = 1` outright already settle at `probeWidth` 1x here, avoiding an extra pass.
    if let mode = CGDisplayCopyDisplayMode(id), mode.width == probeWidth, mode.pixelWidth == mode.width {
      log.notice("Display \(self.id) has no HiDPI mode; using 1x mode with 1.25x point density")
      supportsHiDPI = false
      pixelsPerPoint = 1
    }
    await resize(to: geometry)
    // Other Macs without HiDPI give a 1x mode at twice the points on the second apply; switch them to 1.25x density too.
    if pixelsPerPoint == 2, let mode = CGDisplayCopyDisplayMode(id), mode.pixelWidth == mode.width {
      log.notice("Display \(self.id) has no HiDPI mode; using 1x mode with 1.25x point density")
      supportsHiDPI = false
      pixelsPerPoint = 1
      await resize(to: geometry)
    }
  }

  /// Whether macOS supports 2x HiDPI on this virtual display (false on some VMs).
  private var supportsHiDPI = true
  /// Two when macOS gives the display its HiDPI mode, one when it doesn't (where logical points are boosted 1.25x in
  /// `.singleApp` so apps rasterize ~56% more real pixels per glyph, or 1:1 native points in 1080p `.fullDesktop`).
  private var pixelsPerPoint = 2

  /// How many displays ColorSync keeps registered that aren't connected. Each one slows every app coming forward after
  /// a display change (see `init`); other tools that make virtual displays with new serials each time add them, and
  /// only root can take them out, with `scripts/forget-displays.swift`. Takes seconds when there are hundreds.
  public nonisolated static func disconnectedColorSyncDisplays() -> Int {
    final class Found { var ids: Set<String> = [] }
    let found = Found()
    ColorSyncIterateDeviceProfiles({ info, context in
      let entry = info! as NSDictionary
      guard (entry[kColorSyncDeviceClass.takeUnretainedValue()] as? String)
        == (kColorSyncDisplayDeviceClass.takeUnretainedValue() as String),
        let id = entry[kColorSyncDeviceID.takeUnretainedValue()]
      else { return true }
      Unmanaged<Found>.fromOpaque(context!).takeUnretainedValue().ids.insert(CFUUIDCreateString(nil, (id as! CFUUID)) as String)
      return true
    }, Unmanaged.passUnretained(found).toOpaque())
    var online = [CGDirectDisplayID](repeating: 0, count: 32)
    var count: UInt32 = 0
    CGGetOnlineDisplayList(32, &online, &count)
    let connected = online.prefix(Int(count)).compactMap { CGDisplayCreateUUIDFromDisplayID($0)?.takeRetainedValue() }
      .map { CFUUIDCreateString(nil, $0) as String }
    return found.ids.subtracting(connected).count
  }

  /// How many points the display has for each it has at the phone's size: above 1 while it makes room for a window
  /// that can't be made as small as the phone's screen, which shows all of it, smaller. The stream stays the phone's
  /// size either way. Set by `fit(_:)` for each window placed on the display.
  public private(set) var pointScale = 1.0

  /// The part of the display where windows go, in global coordinates, top-left origin, as `CGDisplayBounds` gives
  /// them: below the menu bar and above the strip.
  public var area: CGRect {
    let bounds = CGDisplayBounds(id)
    let menuBar = CGFloat(menuBarHeight)
    return CGRect(
      x: bounds.minX,
      y: bounds.minY + menuBar,
      width: bounds.width,
      height: bounds.height - menuBar - CGFloat(Self.dockStrip)
    )
  }

  /// Usable window-area size in points for `geometry`, clamped within `CGVirtualDisplay`'s 4096-pixel side limit
  /// including `chrome`. On a 1x display without HiDPI, logical points are boosted 1.25x (`geometry * 0.625`, even-
  /// aligned) so CoreText/AppKit rasterize ~56% more real pixels per glyph while `ScreenStreamer` captures 1:1.
  private func evenIf1x(_ value: Int, roundingUp: Bool = false) -> Int {
    pixelsPerPoint == 1 ? ((value + (roundingUp ? 1 : 0)) & ~1) : value
  }

  private func usablePoints(for geometry: DisplaySize, chrome: Int) -> (width: Int, height: Int) {
    let factor = pixelsPerPoint == 2 ? 0.5 : 0.625
    let rawWidth = Double(geometry.width) * factor
    let rawHeight = Double(geometry.height) * factor
    let most = Double(4096 / pixelsPerPoint)
    let scale = min(1, most / max(rawWidth, 1), max(2, most - Double(chrome)) / max(rawHeight, 1))
    return (
      max(2, evenIf1x(Int((rawWidth * scale).rounded()))),
      max(2, evenIf1x(Int((rawHeight * scale).rounded())))
    )
  }

  /// Full bounds of the display in global coordinates, top-left origin.
  public var fullBounds: CGRect {
    CGDisplayBounds(id)
  }

  /// Active interaction bounds for pointer/text mapping (`fullBounds` in `.fullDesktop`, window `area` in `.singleApp`).
  public var interactionArea: CGRect {
    desktopMode == .fullDesktop ? fullBounds : area
  }

  /// Computes point geometry and HiDPI scale for a requested external display pixel size in `.fullDesktop` mode.
  public nonisolated static func fullDesktopModeSpec(
    for geometry: DisplaySize,
    supportsHiDPI: Bool
  ) -> FullDesktopModeSpec {
    let rawW = Double(max(2, geometry.width))
    let rawH = Double(max(2, geometry.height))
    let scale = min(1.0, 4096.0 / rawW, 4096.0 / rawH)
    let clampedW = max(2, Int((rawW * scale).rounded()) & ~1)
    let clampedH = max(2, Int((rawH * scale).rounded()) & ~1)
    let useHiDPI = supportsHiDPI && clampedW >= 2200 && clampedH >= 1400
    if useHiDPI {
      return FullDesktopModeSpec(
        pointWidth: min(2048, max(2, clampedW / 2)),
        pointHeight: min(2048, max(2, clampedH / 2)),
        pixelsPerPoint: 2
      )
    }
    return FullDesktopModeSpec(
      pointWidth: min(4096, max(2, clampedW & ~1)),
      pointHeight: min(4096, max(2, clampedH & ~1)),
      pixelsPerPoint: 1
    )
  }

  /// Switches the virtual display between `.singleApp` (cropped virtual stage) and `.fullDesktop` (full desktop canvas),
  /// returning the resulting effective pixel geometry.
  @discardableResult
  public func setDesktopMode(_ mode: DesktopMode, geometry newGeometry: DisplaySize? = nil) async -> DisplaySize {
    desktopMode = mode
    pointScale = 1
    switch mode {
    case .fullDesktop:
      menuBarHeight = 0
      let target = newGeometry ?? geometry
      let spec = Self.fullDesktopModeSpec(for: target, supportsHiDPI: supportsHiDPI)
      pixelsPerPoint = spec.pixelsPerPoint
      geometry = spec.pixelSize
      await applyWithHiDPIGuard(width: spec.pointWidth, height: spec.pointHeight)
      return geometry
    case .singleApp:
      pixelsPerPoint = supportsHiDPI ? 2 : 1
      menuBarHeight = savedSingleAppMenuBarHeight
      let target = newGeometry ?? geometry
      await resize(to: target)
      let measured = measureMenuBar()
      if measured != menuBarHeight {
        menuBarHeight = measured
        savedSingleAppMenuBarHeight = measured
        await resize(to: target)
      }
      return geometry
    }
  }

  /// Gives the display a new size and returns once CoreGraphics and AppKit have settled on it.
  public func resize(to geometry: DisplaySize) async {
    self.geometry = geometry
    pointScale = 1
    if desktopMode == .fullDesktop {
      let spec = Self.fullDesktopModeSpec(for: geometry, supportsHiDPI: supportsHiDPI)
      pixelsPerPoint = spec.pixelsPerPoint
      self.geometry = spec.pixelSize
      await applyWithHiDPIGuard(width: spec.pointWidth, height: spec.pointHeight)
      return
    }
    let chrome = menuBarHeight + Self.dockStrip
    let usable = usablePoints(for: geometry, chrome: chrome)
    await applyWithHiDPIGuard(width: usable.width, height: usable.height + chrome)
  }

  /// Gives `area` just the room for `size` in points, keeping the display's shape, and no less than the phone's own size,
  /// and returns once the display has it: larger for a window that can't be made as small as the phone's screen, back
  /// to the phone's size for one that can. Returns whether the display's points changed.
  @discardableResult
  public func fit(_ size: CGSize) async -> Bool {
    guard desktopMode == .singleApp else { return false }
    let chrome = menuBarHeight + Self.dockStrip
    let usable = usablePoints(for: geometry, chrome: chrome)
    let width = Double(usable.width)
    let height = Double(usable.height)
    // The descriptor allows 4096 pixels a side, menu bar and strip included.
    let most = Double(4096 / pixelsPerPoint)
    let scale = min(max(size.width / width, size.height / height, 1), most / width, (most - Double(chrome)) / height)
    guard scale != pointScale else { return false }
    pointScale = scale
    await apply(
      width: evenIf1x(Int((width * scale).rounded(.up)), roundingUp: true),
      height: evenIf1x(Int((height * scale).rounded(.up)), roundingUp: true) + chrome
    )
    return true
  }

  /// The mode's transfer function that makes the display HDR, with five times SDR white's headroom, so apps draw
  /// highlights brighter than white on it; 0 is SDR. Found by trying: the private API names neither.
  private static let perceptualQuantizer: UInt32 = 1

  private func applyWithHiDPIGuard(width: Int, height: Int) async {
    await apply(width: width, height: height)
    if pixelsPerPoint == 2,
       let mode = CGDisplayCopyDisplayMode(id),
       mode.pixelWidth == mode.width,
       width > 2 {
      await apply(width: width - 1, height: height)
      await apply(width: width, height: height)
    }
  }

  /// Gives the display one mode `width` by `height` points, `pixelsPerPoint` pixels to each, and returns once it has it.
  private func apply(width: Int, height: Int) async {
    guard !isSettled(width: width, height: height, allowFallback1x: false) else { return }
    keepPointerInside(width: width, height: height)
    let settings = CGVirtualDisplaySettings()
    settings.hiDPI = pixelsPerPoint == 2 ? 1 : 0
    settings.modes = [
      CGVirtualDisplayMode(
        width: UInt(width), height: UInt(height), refreshRate: 60,
        transferFunction: highDynamicRange ? Self.perceptualQuantizer : 0
      )
    ]
    display.apply(settings)
    for _ in 0..<80 where !isSettled(width: width, height: height, allowFallback1x: true) {
      try? await Task.sleep(for: .milliseconds(25))
    }
  }

  /// Pulls a pointer on this display into the usable area of `width` by `height` points so a shrink never clamps it
  /// onto the bottom edge and wakes the Dock in `.singleApp` mode.
  private func keepPointerInside(width: Int, height: Int) {
    let bounds = CGDisplayBounds(id)
    guard let cursor = CGEvent(source: nil)?.location, bounds.contains(cursor) else { return }
    let safe: CGRect
    if desktopMode == .fullDesktop {
      safe = CGRect(x: bounds.minX, y: bounds.minY, width: CGFloat(width), height: CGFloat(height))
    } else {
      let menuBar = CGFloat(menuBarHeight)
      safe = CGRect(
        x: bounds.minX,
        y: bounds.minY + menuBar,
        width: CGFloat(width),
        height: CGFloat(height - menuBarHeight - Self.dockStrip)
      )
    }
    guard safe.width > 0, safe.height > 0, !safe.contains(cursor) else { return }
    CGWarpMouseCursorPosition(CGPoint(
      x: min(max(cursor.x, safe.minX), safe.maxX - 1),
      y: min(max(cursor.y, safe.minY), safe.maxY - 1)
    ))
  }

  /// Whether CoreGraphics and AppKit have both settled on the requested mode (`width * pixelsPerPoint` pixels, or
  /// `width` 1x pixels when a VM ignores `hiDPI = 1`): `CGDisplayCopyDisplayMode` updates before `CGDisplayBounds`
  /// and `NSScreen` do, and sizing windows or cropping the stream before those follow clamps both to the old bounds.
  private func isSettled(width: Int, height: Int, allowFallback1x: Bool) -> Bool {
    let pixelWidth = width * pixelsPerPoint
    let pixelHeight = height * pixelsPerPoint
    guard let mode = CGDisplayCopyDisplayMode(id) else { return false }
    let matchesTarget = mode.pixelWidth == pixelWidth && mode.pixelHeight == pixelHeight
    let matchesFallback1x = allowFallback1x && pixelsPerPoint == 2
      && mode.width == width && mode.height == height
      && mode.pixelWidth == width && mode.pixelHeight == height
    guard matchesTarget || matchesFallback1x else { return false }
    let bounds = CGDisplayBounds(id)
    guard Int(bounds.width.rounded()) == mode.width,
          Int(bounds.height.rounded()) == mode.height,
          let screen = NSScreen.screens.first(where: { $0.displayID == id })
    else { return false }
    return Int(screen.frame.width.rounded()) == mode.width
      && Int(screen.frame.height.rounded()) == mode.height
  }

  /// The menu bar's height from its screen's frame and visible frame, which differ at the top by the bar.
  private func measureMenuBar() -> Int {
    guard let screen = NSScreen.screens.first(where: { $0.displayID == id }) else {
      log.error("Display \(self.id) not in AppKit's screens; taken to have no menu bar")
      return 0
    }
    let height = Int((screen.frame.maxY - screen.visibleFrame.maxY).rounded())
    log.notice("Menu bar on display \(self.id): \(height) points")
    return height
  }
}
