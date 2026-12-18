import Foundation

/// Pointer buttons held, as `InputEvent.pointer` sends them.
public struct PointerButtons: OptionSet, Sendable, Hashable {
  public let rawValue: UInt8

  public init(rawValue: UInt8) {
    self.rawValue = rawValue
  }

  public static let left = PointerButtons(rawValue: 1 << 0)
  public static let right = PointerButtons(rawValue: 1 << 1)
  public static let middle = PointerButtons(rawValue: 1 << 2)
}

/// Where a scroll falls in a trackpad-style gesture. Apps scroll smoothly and rubber-band only with phased events.
public enum ScrollGesturePhase: UInt8, Hashable, Sendable {
  case began = 0, changed, ended
  /// The glide after a flick. The phone sends only `momentumBegan`, with the velocity, and `momentumEnded` when a touch
  /// catches the glide; the host runs it in between, keeping 0.998 of the velocity every millisecond as UIScrollView does,
  /// and ends it once it slows to a stop.
  case momentumBegan, momentum, momentumEnded
}

/// Where a magnify falls in a pinch.
public enum MagnifyPhase: UInt8, Hashable, Sendable {
  case began = 0, changed, ended
}

/// Where an Apple Pencil / stylus event falls in a stroke or hover lifecycle.
public enum StylusPhase: UInt8, Hashable, Sendable {
  case hover = 0, down, move, up, cancelled, exit
}

/// An input event, sent on the input channel as `[kind: u8][fields]` (`Host/Protocol/v1.md`, section 8). Places are
/// fractions of the session's display: 0 at its top-left to 1 at its bottom-right.
public enum InputEvent: Hashable, Sendable {
  /// Moves the pointer on the session's virtual display and holds `buttons` (bit 0 left, bit 1 right, bit 2 middle).
  case pointer(x: Double, y: Double, buttons: UInt8)
  /// Scrolls at a point, the way a trackpad does: the content follows the fingers by `dx` and `dy`, fractions of the
  /// display's width and height, positive right and down. For `momentumBegan` they are the flick's velocity per second.
  case scroll(x: Double, y: Double, dx: Double, dy: Double, phase: ScrollGesturePhase)
  /// Pinches at a point, the way a trackpad does: the content grows by `amount` since the last one, 0.1 for a tenth
  /// bigger, negative for smaller.
  case magnify(x: Double, y: Double, amount: Double, phase: MagnifyPhase)
  /// Presses or releases the key for an X11 keysym. Modifiers stay held until released.
  case key(keysym: UInt32, down: Bool)
  /// Apple Pencil / tablet stylus input with normalized pressure (`0...1`) and tilt (`-1...1`).
  case stylus(x: Double, y: Double, pressure: Float, tiltX: Float, tiltY: Float, buttons: UInt8, phase: StylusPhase)

  public func encode() -> Data {
    var payload = Data()
    switch self {
    case .pointer(let x, let y, let buttons):
      payload.append(1)
      payload.appendBigEndian(Float(x).bitPattern)
      payload.appendBigEndian(Float(y).bitPattern)
      payload.append(buttons)
    case .scroll(let x, let y, let dx, let dy, let phase):
      payload.append(2)
      for value in [x, y, dx, dy] { payload.appendBigEndian(Float(value).bitPattern) }
      payload.append(phase.rawValue)
    case .magnify(let x, let y, let amount, let phase):
      payload.append(3)
      for value in [x, y, amount] { payload.appendBigEndian(Float(value).bitPattern) }
      payload.append(phase.rawValue)
    case .key(let keysym, let down):
      payload.append(4)
      payload.appendBigEndian(keysym)
      payload.append(down ? 1 : 0)
    case .stylus(let x, let y, let pressure, let tiltX, let tiltY, let buttons, let phase):
      payload.append(5)
      payload.appendBigEndian(Float(x).bitPattern)
      payload.appendBigEndian(Float(y).bitPattern)
      payload.appendBigEndian(pressure.bitPattern)
      payload.appendBigEndian(tiltX.bitPattern)
      payload.appendBigEndian(tiltY.bitPattern)
      payload.append(buttons)
      payload.append(phase.rawValue)
    }
    return payload
  }

  public init(_ payload: Data) throws(WireError) {
    var reader = WireReader(payload, channel: .input)
    switch try reader.unsigned(UInt8.self) {
    case 1:
      let x = try reader.float()
      let y = try reader.float()
      let buttons = try reader.unsigned(UInt8.self)
      try reader.finish()
      guard buttons & ~0b111 == 0 else { throw .malformed(.input) }
      self = .pointer(x: x, y: y, buttons: buttons)
    case 2:
      let x = try reader.float()
      let y = try reader.float()
      let dx = try reader.float()
      let dy = try reader.float()
      let rawPhase = try reader.unsigned(UInt8.self)
      try reader.finish()
      guard let phase = ScrollGesturePhase(rawValue: rawPhase) else { throw .malformed(.input) }
      self = .scroll(x: x, y: y, dx: dx, dy: dy, phase: phase)
    case 3:
      let x = try reader.float()
      let y = try reader.float()
      let amount = try reader.float()
      let rawPhase = try reader.unsigned(UInt8.self)
      try reader.finish()
      guard let phase = MagnifyPhase(rawValue: rawPhase) else { throw .malformed(.input) }
      self = .magnify(x: x, y: y, amount: amount, phase: phase)
    case 4:
      let keysym = try reader.unsigned(UInt32.self)
      let down = try reader.unsigned(UInt8.self)
      try reader.finish()
      guard down <= 1 else { throw .malformed(.input) }
      self = .key(keysym: keysym, down: down == 1)
    case 5:
      let x = try reader.float()
      let y = try reader.float()
      let pressure = Float(bitPattern: try reader.unsigned(UInt32.self))
      let tiltX = Float(bitPattern: try reader.unsigned(UInt32.self))
      let tiltY = Float(bitPattern: try reader.unsigned(UInt32.self))
      let buttons = try reader.unsigned(UInt8.self)
      let rawPhase = try reader.unsigned(UInt8.self)
      try reader.finish()
      guard buttons & ~0b111 == 0, let phase = StylusPhase(rawValue: rawPhase) else { throw .malformed(.input) }
      self = .stylus(x: x, y: y, pressure: pressure, tiltX: tiltX, tiltY: tiltY, buttons: buttons, phase: phase)
    default:
      throw .malformed(.input)
    }
  }
}

/// X11 keysyms, which `InputEvent.key` carries: a few named keys, and Unicode characters as themselves below U+0100
/// and as `0x0100_0000 | scalar` above.
public enum Keysym {
  public static let backSpace: UInt32 = 0xFF08
  public static let tab: UInt32 = 0xFF09
  public static let returnKey: UInt32 = 0xFF0D
  public static let escape: UInt32 = 0xFF1B
  public static let delete: UInt32 = 0xFFFF

  public static let home: UInt32 = 0xFF50
  public static let left: UInt32 = 0xFF51
  public static let up: UInt32 = 0xFF52
  public static let right: UInt32 = 0xFF53
  public static let down: UInt32 = 0xFF54
  public static let pageUp: UInt32 = 0xFF55
  public static let pageDown: UInt32 = 0xFF56
  public static let end: UInt32 = 0xFF57

  public static let f1: UInt32 = 0xFFBE
  public static let f2: UInt32 = 0xFFBF
  public static let f3: UInt32 = 0xFFC0
  public static let f4: UInt32 = 0xFFC1
  public static let f5: UInt32 = 0xFFC2
  public static let f6: UInt32 = 0xFFC3
  public static let f7: UInt32 = 0xFFC4
  public static let f8: UInt32 = 0xFFC5
  public static let f9: UInt32 = 0xFFC6
  public static let f10: UInt32 = 0xFFC7
  public static let f11: UInt32 = 0xFFC8
  public static let f12: UInt32 = 0xFFC9

  public static let shiftLeft: UInt32 = 0xFFE1
  public static let shiftRight: UInt32 = 0xFFE2
  public static let controlLeft: UInt32 = 0xFFE3
  public static let controlRight: UInt32 = 0xFFE4
  public static let capsLock: UInt32 = 0xFFE5
  public static let optionLeft: UInt32 = 0xFFE7
  public static let optionRight: UInt32 = 0xFFE8
  public static let commandLeft: UInt32 = 0xFFEB
  public static let commandRight: UInt32 = 0xFFEC

  public static func forScalar(_ scalar: Unicode.Scalar) -> UInt32? {
    switch scalar.value {
    case 0x0A, 0x0D:
      return returnKey
    case 0x09:
      return tab
    case 0x08, 0x7F:
      return backSpace
    case 0x1B:
      return escape
    case 0x20...0x7E, 0xA0...0xFF:
      return scalar.value
    case 0x0100...0x10_FFFF:
      return 0x0100_0000 | scalar.value
    default:
      return nil
    }
  }
}
