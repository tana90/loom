import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A picture file, or a part of it, made ready for the model to look at.
struct Picture {
    /// Areas and positions go up to this in both directions, as Qwen has learned them.
    private static let scale = 1000
    /// More than this adds nothing to see.
    private static let mostEnlarged = 4.0

    let data: Data
    /// What the model has to know to find in the file what it sees here.
    let description: String

    /// `area` has the left, top, right and bottom of the part to look at.
    init(file: URL, area: [Int]?) throws {
        let source = CGImageSourceCreateWithData(try Data(contentsOf: file) as CFData, nil)
        // Made this way, a photo is upright. Its size is the one in the file.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int.max,
        ]
        guard let source,
            let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { throw CommandError("it isn't a picture") }

        var part = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        if let area {
            guard area.count == 4, area[0] < area[2], area[1] < area[3], area[2] <= Self.scale,
                area[3] <= Self.scale
            else {
                throw CommandError("area has to be left,top,right,bottom, each from 0 to \(Self.scale)")
            }
            let (x, y) = (part.width / CGFloat(Self.scale), part.height / CGFloat(Self.scale))
            part = CGRect(
                x: CGFloat(area[0]) * x, y: CGFloat(area[1]) * y, width: CGFloat(area[2] - area[0]) * x,
                height: CGFloat(area[3] - area[1]) * y
            ).integral.intersection(part)
        }

        let limit = CGFloat(Eyes.tokenLimit * Eyes.tokenSide * Eyes.tokenSide)
        let zoom = min(
            (limit / (part.width * part.height)).squareRoot(), area == nil ? 1 : Self.mostEnlarged)
        func side(_ length: CGFloat) -> Int {
            max(Int(length * zoom) / Eyes.tokenSide, 1) * Eyes.tokenSide
        }
        let (width, height) = (side(part.width), side(part.height))
        guard max(width, height) <= 100 * min(width, height) else {
            throw CommandError("it is too thin to see anything in it")
        }
        guard let cropped = image.cropping(to: part), let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw CommandError("it can't be drawn") }
        let all = CGRect(x: 0, y: 0, width: width, height: height)
        // What is transparent would turn black.
        context.setFillColor(.white)
        context.fill(all)
        context.interpolationQuality = .high
        context.draw(cropped, in: all)
        let data = NSMutableData()
        guard let drawn = context.makeImage(),
            let file = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw CommandError("it can't be drawn") }
        CGImageDestinationAddImage(
            file, drawn, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(file) else {
            throw CommandError("it can't be drawn")
        }
        self.data = data as Data

        let size = "\(image.width) × \(image.height) pixels"
        let seen = area == nil
            ? "This is the whole picture, \(size)."
            : "This is the part of the picture from x = \(Int(part.minX)) to \(Int(part.maxX)) and from "
                + "y = \(Int(part.minY)) to \(Int(part.maxY)). All of it is \(size)."
        let percent = Int((zoom * 100).rounded())
        description = "\(seen) You see it at \(percent)% of its size. Positions in what you see go from 0 to "
            + "\(Self.scale), left to right and top to bottom."
    }
}
