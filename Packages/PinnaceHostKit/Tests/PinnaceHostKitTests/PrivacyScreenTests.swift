import CoreGraphics
import Foundation
@testable import PinnaceHostKit
import SwiftUI
import Testing

private struct PixelStats {
  let width: Int
  let height: Int
  let totalPixels: Int
  let pureOpaqueBlackPixels: Int
  let nonBlackPixels: Int
  let firstNonOpaqueBlack: (x: Int, y: Int, r: UInt8, g: UInt8, b: UInt8, a: UInt8)?
}

@MainActor
private func renderAndInspect<V: View>(_ view: V, width: Int, height: Int, scale: CGFloat = 1) throws -> PixelStats {
  let renderer = ImageRenderer(content: view.frame(width: CGFloat(width), height: CGFloat(height)))
  renderer.scale = scale
  renderer.isOpaque = false
  let cgImage = try #require(renderer.cgImage)

  let pxWidth = cgImage.width
  let pxHeight = cgImage.height
  #expect(pxWidth == Int(CGFloat(width) * scale))
  #expect(pxHeight == Int(CGFloat(height) * scale))

  let bytesPerPixel = 4
  let bytesPerRow = pxWidth * bytesPerPixel
  // Pre-fill with non-black, non-opaque sentinel bytes so `.copy` blend mode exposes any transparency or unrendered area.
  var buffer = [UInt8](repeating: 0, count: pxHeight * bytesPerRow)
  for idx in stride(from: 0, to: buffer.count, by: 4) {
    buffer[idx] = 0xAA
    buffer[idx + 1] = 0x55
    buffer[idx + 2] = 0xCC
    buffer[idx + 3] = 0x11
  }

  let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
  let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
  try buffer.withUnsafeMutableBytes { rawBuffer in
    let baseAddress = try #require(rawBuffer.baseAddress)
    let context = try #require(
      CGContext(
        data: baseAddress,
        width: pxWidth,
        height: pxHeight,
        bitsPerComponent: 8,
        bytesPerRow: bytesPerRow,
        space: colorSpace,
        bitmapInfo: bitmapInfo
      )
    )
    context.setBlendMode(.copy)
    context.draw(cgImage, in: CGRect(x: 0, y: 0, width: pxWidth, height: pxHeight))
  }

  var pureOpaqueBlack = 0
  var nonBlack = 0
  var firstMismatch: (x: Int, y: Int, r: UInt8, g: UInt8, b: UInt8, a: UInt8)?

  for y in 0..<pxHeight {
    let rowOffset = y * bytesPerRow
    for x in 0..<pxWidth {
      let offset = rowOffset + x * bytesPerPixel
      let r = buffer[offset]
      let g = buffer[offset + 1]
      let b = buffer[offset + 2]
      let a = buffer[offset + 3]
      if r == 0 && g == 0 && b == 0 && a == 255 {
        pureOpaqueBlack += 1
      } else {
        if r > 0 || g > 0 || b > 0 { nonBlack += 1 }
        if firstMismatch == nil {
          firstMismatch = (x, y, r, g, b, a)
        }
      }
    }
  }

  return PixelStats(
    width: pxWidth,
    height: pxHeight,
    totalPixels: pxWidth * pxHeight,
    pureOpaqueBlackPixels: pureOpaqueBlack,
    nonBlackPixels: nonBlack,
    firstNonOpaqueBlack: firstMismatch
  )
}

@MainActor
@Test func plainCoverRendersEveryPixelPureOpaqueBlack() throws {
  let stats1x = try renderAndInspect(Cover(style: .plain), width: 640, height: 400, scale: 1)
  #expect(stats1x.totalPixels == 256_000)
  #expect(stats1x.pureOpaqueBlackPixels == stats1x.totalPixels, "First mismatch: \(String(describing: stats1x.firstNonOpaqueBlack))")
  #expect(stats1x.nonBlackPixels == 0)

  let stats2x = try renderAndInspect(Cover(style: .plain), width: 640, height: 400, scale: 2)
  #expect(stats2x.totalPixels == 1_024_000)
  #expect(stats2x.pureOpaqueBlackPixels == stats2x.totalPixels, "First mismatch: \(String(describing: stats2x.firstNonOpaqueBlack))")
  #expect(stats2x.nonBlackPixels == 0)
}

@MainActor
@Test func appStorageDefaultsToPlainBlackAndSupportsMessageSwitch() throws {
  let suiteName = "PrivacyScreenTests.\(UUID().uuidString)"
  let store = try #require(UserDefaults(suiteName: suiteName))
  defer { store.removePersistentDomain(forName: suiteName) }

  #expect(PrivacyCoverStyle.storageKey == "host.privacyCover.style")

  // Unset defaults to `.plain`: every pixel must be RGB(0,0,0), alpha=255.
  let defaultStats = try renderAndInspect(Cover(store: store), width: 480, height: 300, scale: 1)
  #expect(defaultStats.pureOpaqueBlackPixels == defaultStats.totalPixels, "First mismatch: \(String(describing: defaultStats.firstNonOpaqueBlack))")

  // Switching to `message` renders the icon and text notice over the black background.
  store.set(PrivacyCoverStyle.message.rawValue, forKey: PrivacyCoverStyle.storageKey)
  let messageStats = try renderAndInspect(Cover(store: store), width: 640, height: 400, scale: 1)
  #expect(messageStats.nonBlackPixels > 500)
}
