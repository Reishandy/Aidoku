//
//  AnimatedImageDecoder.swift
//  Aidoku
//

import ImageIO
import Nuke
import UIKit

enum AnimatedImageHelper {
    private static let defaultFrameDuration: TimeInterval = 0.1
    private static let minimumFrameDuration: TimeInterval = 0.011

    static func isAnimatedImageData(_ data: Data) -> Bool {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options) else {
            return false
        }
        return CGImageSourceGetCount(source) > 1
    }

    static func isAnimatedContainer(_ container: ImageContainer) -> Bool {
        container.data.map(isAnimatedImageData) ?? false
    }

    static func animatedData(from container: ImageContainer?) -> Data? {
        guard let data = container?.data, isAnimatedImageData(data) else {
            return nil
        }
        return data
    }

    static func fileExtension(for data: Data) -> String? {
        switch AssetType(data) {
            case .gif: "gif"
            case .webp: "webp"
            case .png: "png"
            case .jpeg: "jpg"
            case .heic: "heic"
            default: nil
        }
    }

    static func frameDuration(for source: CGImageSource, at index: Int) -> TimeInterval {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] else {
            return defaultFrameDuration
        }

        let dictionaryKeys: [(CFString, CFString, CFString)] = [
            (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime, kCGImagePropertyGIFDelayTime),
            (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPUnclampedDelayTime, kCGImagePropertyWebPDelayTime),
            (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGUnclampedDelayTime, kCGImagePropertyAPNGDelayTime),
            (kCGImagePropertyHEICSDictionary, kCGImagePropertyHEICSUnclampedDelayTime, kCGImagePropertyHEICSDelayTime)
        ]

        var duration: TimeInterval?
        for (dictKey, unclampedKey, clampedKey) in dictionaryKeys {
            guard let dict = properties[dictKey] as? [CFString: Any] else { continue }
            if let unclamped = dict[unclampedKey] as? TimeInterval, unclamped > 0 {
                duration = unclamped
                break
            }
            if let clamped = dict[clampedKey] as? TimeInterval, clamped > 0 {
                duration = clamped
                break
            }
        }

        guard let duration else {
            return defaultFrameDuration
        }
        return duration < minimumFrameDuration ? defaultFrameDuration : duration
    }

    static func loopCount(for source: CGImageSource) -> Int {
        guard let properties = CGImageSourceCopyProperties(source, nil) as? [CFString: Any] else {
            return 0
        }

        let dictionaryKeys: [(CFString, CFString)] = [
            (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFLoopCount),
            (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPLoopCount),
            (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGLoopCount),
            (kCGImagePropertyHEICSDictionary, kCGImagePropertyHEICSLoopCount)
        ]

        for (dictKey, loopKey) in dictionaryKeys {
            if let dict = properties[dictKey] as? [CFString: Any],
               let count = dict[loopKey] as? Int {
                return count
            }
        }
        return 0
    }

    static func imageOrientation(for source: CGImageSource, at index: Int) -> UIImage.Orientation {
        guard
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
            let rawOrientation = properties[kCGImagePropertyOrientation] as? UInt32,
            let cgOrientation = CGImagePropertyOrientation(rawValue: rawOrientation)
        else {
            return .up
        }

        return switch cgOrientation {
            case .up: .up
            case .upMirrored: .upMirrored
            case .down: .down
            case .downMirrored: .downMirrored
            case .left: .left
            case .leftMirrored: .leftMirrored
            case .right: .right
            case .rightMirrored: .rightMirrored
        }
    }
}

final class AnimatedImageDecoder: ImageDecoding, @unchecked Sendable {
    private let underlying: any ImageDecoding

    init(wrapping underlying: any ImageDecoding) {
        self.underlying = underlying
    }

    static func shouldWrap(data: Data) -> Bool {
        switch AssetType(data) {
            case nil, .gif, .webp, .png, .heic:
                true
            default:
                false
        }
    }

    func decode(_ data: Data) throws -> ImageContainer {
        var container = try underlying.decode(data)
        if AnimatedImageHelper.isAnimatedImageData(data) {
            container.data = data
            container.type = container.type ?? AssetType(data)
        }
        return container
    }

    func decodePartiallyDownloadedData(_ data: Data) -> ImageContainer? {
        underlying.decodePartiallyDownloadedData(data)
    }
}
