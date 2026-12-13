// Builds the Pocket platform image (521x165) in the style of dyreschlock's
// pocket-platform-images: grayscale close-up of the console, white logo at the
// bottom left. Writes a preview PNG and the Pocket .bin.
//
//   swift make_image.swift PHOTO LOGO OUT_PNG OUT_BIN [cropX cropY cropW]
//
// The shipped image (pkg/Platforms/_images/colortvgame.bin) uses the defaults:
// crop 60,120 width 1180 of the 1600x898 original, GAMMA 0.9, GAIN 0.85.
//
// PHOTO: https://commons.wikimedia.org/wiki/File:Nintendo_Color_TV_game_6.jpg
//        (Chapuisat, CC BY 2.0; original 1600x898 file)
// LOGO:  https://commons.wikimedia.org/wiki/File:Color_TV_Game_logo.svg
//        (public domain, rendered to PNG by Commons at 1800 px wide)
//
// Pocket .bin format: 16-bit little-endian words, low byte = 255 - gray,
// stored column by column from the rightmost column, each top to bottom.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let width = 521, height = 165
let args = CommandLine.arguments
guard args.count >= 5 else {
    FileHandle.standardError.write("usage: make_image.swift PHOTO LOGO OUT_PNG OUT_BIN [cropX cropY cropW]\n".data(using: .utf8)!)
    exit(2)
}

func load(_ path: String) -> CGImage {
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { fatalError("cannot read \(path)") }
    return image
}

let photo = load(args[1])
let logo = load(args[2])

// Crop: a band of the photo with the platform image's aspect ratio.
let cropX = args.count > 5 ? Double(args[5])! : 60
let cropY = args.count > 6 ? Double(args[6])! : 120
let cropW = args.count > 7 ? Double(args[7])! : 1180
let cropH = cropW * Double(height) / Double(width)
guard let cropped = photo.cropping(to: CGRect(x: cropX, y: cropY, width: cropW, height: cropH)) else { fatalError("bad crop") }

// Grayscale render of the crop.
var gray = [UInt8](repeating: 0, count: width * height)
gray.withUnsafeMutableBytes { buffer in
    let ctx = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                        bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
    ctx.interpolationQuality = .high
    ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: width, height: height))
}

// Tone: lift shadows (the nameplate lettering is mid-gray on black) and pull
// highlights down (the yellow plastic renders very light), then darken toward
// the bottom left so the white logo reads clearly. GAMMA/GAIN env vars override.
let environment = ProcessInfo.processInfo.environment
let gamma = Double(environment["GAMMA"] ?? "") ?? 0.9
let gain = Double(environment["GAIN"] ?? "") ?? 0.85
for y in 0..<height {
    for x in 0..<width {
        var v = Double(gray[y * width + x]) / 255
        v = pow(v, gamma) * gain
        let dx = Double(x) / Double(width), dy = Double(y) / Double(height) // y = 0 is the top row
        let shade = max(0, min(1, (dy - 0.45) / 0.55)) * max(0, min(1, (0.85 - dx) / 0.85))
        v *= 1 - 0.65 * shade
        gray[y * width + x] = UInt8(max(0, min(255, (v * 255).rounded())))
    }
}

// Logo: render its alpha at the target size, then composite white with a soft shadow.
let logoWidth = 300
let logoHeight = Int((Double(logo.height) * Double(logoWidth) / Double(logo.width)).rounded())
var grayAlpha = [UInt8](repeating: 0, count: logoWidth * logoHeight * 2)
grayAlpha.withUnsafeMutableBytes { buffer in
    let ctx = CGContext(data: buffer.baseAddress, width: logoWidth, height: logoHeight, bitsPerComponent: 8,
                        bytesPerRow: logoWidth * 2, space: CGColorSpaceCreateDeviceGray(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    ctx.draw(logo, in: CGRect(x: 0, y: 0, width: logoWidth, height: logoHeight))
}
let alpha = (0..<logoWidth * logoHeight).map { grayAlpha[2 * $0 + 1] }
let left = 12, top = height - logoHeight - 12
func blend(_ dx: Int, _ dy: Int, _ value: Double, _ strength: Double) {
    for y in 0..<logoHeight {
        for x in 0..<logoWidth {
            let a = Double(alpha[y * logoWidth + x]) / 255 * strength
            let px = left + x + dx, py = top + y + dy
            guard a > 0, px >= 0, px < width, py >= 0, py < height else { continue }
            let i = py * width + px
            gray[i] = UInt8((Double(gray[i]) * (1 - a) + value * a).rounded())
        }
    }
}
blend(2, 2, 0, 0.6)    // shadow
blend(0, 0, 255, 1.0)  // white logo

// Preview PNG.
let provider = CGDataProvider(data: Data(gray) as CFData)!
let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: args[3]) as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(destination, image, nil)
guard CGImageDestinationFinalize(destination) else { fatalError("cannot write \(args[3])") }

// Pocket .bin.
var bin = Data(capacity: width * height * 2)
for x in stride(from: width - 1, through: 0, by: -1) {
    for y in 0..<height {
        bin.append(255 - gray[y * width + x])
        bin.append(0)
    }
}
try! bin.write(to: URL(fileURLWithPath: args[4]))
print("wrote \(args[3]) and \(args[4]) (\(bin.count) bytes)")
