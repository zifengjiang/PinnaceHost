import AppKit
import CoreGraphics
import Foundation
import PinnaceHostKit
import PinnaceProtocol
import Testing

@Suite("StylusInjector")
nonisolated struct StylusInjectorTests {
  @Test("Stylus lifecycle emits proximity, clamped pressure/tilt, drag/up, and exit")
  func stylusLifecycleEmitsExpectedTabletEvents() throws {
    var posted: [CGEvent] = []
    var injector = PointerInjector { posted.append($0) }

    // 1. Hover enters tablet proximity and posts tabletPoint mouseMoved with zero pressure.
    injector.stylus(
      at: CGPoint(x: 100, y: 200),
      pressure: 0,
      tiltX: 0.25,
      tiltY: -0.5,
      buttons: 0,
      phase: .hover
    )
    #expect(posted.count == 2)
    #expect(posted[0].type == .tabletProximity)
    #expect(posted[0].getIntegerValueField(.tabletProximityEventEnterProximity) == 1)
    let enterNS = try #require(NSEvent(cgEvent: posted[0]))
    #expect(enterNS.type == .tabletProximity)
    #expect(enterNS.isEnteringProximity)
    #expect(enterNS.pointingDeviceType == .pen)

    #expect(posted[1].type == .mouseMoved)
    #expect(posted[1].getIntegerValueField(.mouseEventSubtype) == Int64(CGEventMouseSubtype.tabletPoint.rawValue))
    #expect(abs(posted[1].getDoubleValueField(.mouseEventPressure) - 0.0) < 0.001)
    #expect(abs(posted[1].getDoubleValueField(.tabletEventPointPressure) - 0.0) < 0.001)
    #expect(abs(posted[1].getDoubleValueField(.tabletEventTiltX) - 0.25) < 0.001)
    #expect(abs(posted[1].getDoubleValueField(.tabletEventTiltY) - (-0.5)) < 0.001)

    // 2. Down (with buttons: 0) defaults to left button and clamps out-of-range values.
    injector.stylus(
      at: CGPoint(x: 102, y: 204),
      pressure: 1.5,
      tiltX: -2.0,
      tiltY: 3.0,
      buttons: 0,
      phase: .down
    )
    #expect(posted.count == 3)
    #expect(posted[2].type == .leftMouseDown)
    #expect(posted[2].getIntegerValueField(.tabletEventPointButtons) == 1)
    #expect(abs(posted[2].getDoubleValueField(.mouseEventPressure) - 1.0) < 0.001)
    #expect(abs(posted[2].getDoubleValueField(.tabletEventPointPressure) - 1.0) < 0.001)
    #expect(abs(posted[2].getDoubleValueField(.tabletEventTiltX) - (-1.0)) < 0.001)
    #expect(abs(posted[2].getDoubleValueField(.tabletEventTiltY) - 1.0) < 0.001)
    #expect(injector.isPressing)

    // 3. Move while down posts leftMouseDragged with updated AppKit + CG pressure and non-finite guard.
    injector.stylus(
      at: CGPoint(x: 120, y: 220),
      pressure: 0.65,
      tiltX: .nan,
      tiltY: .infinity,
      buttons: 1,
      phase: .move
    )
    #expect(posted.count == 4)
    #expect(posted[3].type == .leftMouseDragged)
    #expect(abs(posted[3].getDoubleValueField(.mouseEventPressure) - 0.65) < 0.01)
    #expect(abs(posted[3].getDoubleValueField(.tabletEventPointPressure) - 0.65) < 0.001)
    #expect(abs(posted[3].getDoubleValueField(.tabletEventTiltX) - 0.0) < 0.001)
    #expect(abs(posted[3].getDoubleValueField(.tabletEventTiltY) - 0.0) < 0.001)
    let moveNS = try #require(NSEvent(cgEvent: posted[3]))
    #expect(moveNS.subtype == .tabletPoint)
    #expect(abs(Double(moveNS.pressure) - 0.65) < 0.01)

    // 4. Up releases left button with zero pressure while staying in proximity.
    injector.stylus(
      at: CGPoint(x: 120, y: 220),
      pressure: 0.3,
      tiltX: 0.1,
      tiltY: -0.1,
      buttons: 0,
      phase: .up
    )
    #expect(posted.count == 5)
    #expect(posted[4].type == .leftMouseUp)
    #expect(posted[4].getIntegerValueField(.tabletEventPointButtons) == 0)
    #expect(abs(posted[4].getDoubleValueField(.mouseEventPressure) - 0.0) < 0.001)
    #expect(abs(posted[4].getDoubleValueField(.tabletEventPointPressure) - 0.0) < 0.001)
    #expect(!injector.isPressing)

    // 5. Exit leaves tablet proximity.
    injector.stylus(
      at: CGPoint(x: 120, y: 220),
      pressure: 0,
      tiltX: 0,
      tiltY: 0,
      buttons: 0,
      phase: .exit
    )
    #expect(posted.count == 6)
    #expect(posted[5].type == .tabletProximity)
    #expect(posted[5].getIntegerValueField(.tabletProximityEventEnterProximity) == 0)
    let exitNS = try #require(NSEvent(cgEvent: posted[5]))
    #expect(exitNS.type == .tabletProximity)
    #expect(!exitNS.isEnteringProximity)
  }

  @Test("Switching back to regular pointer or cancelling exits tablet proximity and releases buttons")
  func switchingToMouseAndReleaseButtonsExitsProximity() {
    var posted: [CGEvent] = []
    var injector = PointerInjector { posted.append($0) }

    injector.stylus(at: CGPoint(x: 50, y: 60), pressure: 0.8, tiltX: 0, tiltY: 0, buttons: 1, phase: .down)
    #expect(posted.count == 2) // proximity enter + leftMouseDown
    #expect(injector.isPressing)

    // Cancelled releases button and leaves proximity.
    injector.stylus(at: CGPoint(x: 50, y: 60), pressure: 0, tiltX: 0, tiltY: 0, buttons: 0, phase: .cancelled)
    #expect(posted.count == 4)
    #expect(posted[2].type == .leftMouseUp)
    #expect(posted[3].type == .tabletProximity)
    #expect(posted[3].getIntegerValueField(.tabletProximityEventEnterProximity) == 0)
    #expect(!injector.isPressing)

    // Moving regular pointer after stylus hover exits proximity cleanly.
    injector.stylus(at: CGPoint(x: 70, y: 80), pressure: 0, tiltX: 0, tiltY: 0, buttons: 0, phase: .hover)
    injector.move(to: CGPoint(x: 90, y: 100), pressed: 0)
    #expect(posted.count == 8) // enter + moved, then exit + mouseMoved
    #expect(posted[6].type == .tabletProximity)
    #expect(posted[6].getIntegerValueField(.tabletProximityEventEnterProximity) == 0)
    #expect(posted[7].type == .mouseMoved)
  }
}
