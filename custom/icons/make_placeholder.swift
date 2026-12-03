import AppKit
import CoreGraphics
import Foundation

let directory = URL(fileURLWithPath: #filePath).standardizedFileURL.deletingLastPathComponent()

func makeIcon(_ filename: String, size: Int, tray: Bool) throws {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    guard let context = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8,
        bytesPerRow: 0, space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw CocoaError(.fileWriteUnknown)
    }

    let scale = CGFloat(size) / 1024
    context.translateBy(x: 0, y: CGFloat(size))
    context.scaleBy(x: scale, y: -scale)
    if !tray {
        context.setFillColor(red: 23 / 255, green: 72 / 255, blue: 191 / 255, alpha: 1)
        context.addPath(CGPath(
            roundedRect: CGRect(x: 32, y: 32, width: 960, height: 960),
            cornerWidth: 196, cornerHeight: 196, transform: nil
        ))
        context.fillPath()
    }
    let ink: CGFloat = tray ? 0 : 1
    context.setStrokeColor(red: ink, green: ink, blue: ink, alpha: 1)
    context.setLineWidth(tray ? 104 : 72)
    context.setLineJoin(.round)
    context.setLineCap(.round)
    context.move(to: CGPoint(x: 258, y: 692))
    context.addLine(to: CGPoint(x: 258, y: 332))
    context.addLine(to: CGPoint(x: 512, y: 580))
    context.addLine(to: CGPoint(x: 766, y: 332))
    context.addLine(to: CGPoint(x: 766, y: 692))
    context.strokePath()

    guard let image = context.makeImage(),
          let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    else {
        throw CocoaError(.fileWriteUnknown)
    }
    try png.write(to: directory.appendingPathComponent(filename))
}

try makeIcon("icon-1024.png", size: 1024, tray: false)
try makeIcon("mac-tray-dark-x2.png", size: 60, tray: true)
try makeIcon("mac-tray-light-x2.png", size: 48, tray: true)
