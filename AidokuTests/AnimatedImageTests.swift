//
//  AnimatedImageTests.swift
//  AidokuTests
//

@testable import Aidoku
import AidokuRunner
import ImageIO
import Nuke
import Testing
import UIKit
import UniformTypeIdentifiers

struct AnimatedImageTests {
    @Test("Detects multi-frame GIF and APNG as animated, and static PNG as not animated")
    func testAnimatedDetectionAndExtensions() throws {
        let gifData = try makeAnimatedGIFData(frameCount: 2, frameDelay: 0.08)
        let apngData = try makeAnimatedPNGData(frameCount: 2, frameDelay: 0.05)
        let staticPngData = try makeStaticPNGData()

        #expect(AnimatedImageHelper.isAnimatedImageData(gifData))
        #expect(AnimatedImageHelper.isAnimatedImageData(apngData))
        #expect(!AnimatedImageHelper.isAnimatedImageData(staticPngData))
        #expect(!AnimatedImageHelper.isAnimatedImageData(Data()))

        #expect(AnimatedImageHelper.fileExtension(for: gifData) == "gif")
        #expect(AnimatedImageHelper.fileExtension(for: apngData) == "png")
        #expect(AnimatedImageHelper.fileExtension(for: staticPngData) == "png")
    }

    @Test("Clamps sub-11ms frame durations to 0.1s while keeping valid durations")
    func testFrameDurationClamping() throws {
        let fastGifData = try makeAnimatedGIFData(frameCount: 2, frameDelay: 0.005)
        let normalGifData = try makeAnimatedGIFData(frameCount: 2, frameDelay: 0.12)

        let fastSource = try #require(CGImageSourceCreateWithData(fastGifData as CFData, nil))
        let normalSource = try #require(CGImageSourceCreateWithData(normalGifData as CFData, nil))

        #expect(AnimatedImageHelper.frameDuration(for: fastSource, at: 0) == 0.1)
        #expect(abs(AnimatedImageHelper.frameDuration(for: normalSource, at: 0) - 0.12) < 0.02)
    }

    @Test("AnimatedImageDecoder retains encoded data for multi-frame images and skips static images")
    func testAnimatedImageDecoder() throws {
        let gifData = try makeAnimatedGIFData(frameCount: 2, frameDelay: 0.1)
        let apngData = try makeAnimatedPNGData(frameCount: 2, frameDelay: 0.1)
        let staticPngData = try makeStaticPNGData()

        let gifDecoder = try #require(makeDecoder(for: gifData))
        let gifContainer = try gifDecoder.decode(gifData)
        #expect(gifContainer.data == gifData)
        #expect(gifContainer.type == .gif)

        let apngDecoder = try #require(makeDecoder(for: apngData))
        let apngContainer = try apngDecoder.decode(apngData)
        #expect(apngContainer.data == apngData)
        #expect(apngContainer.type == .png)

        let staticDecoder = try #require(makeDecoder(for: staticPngData))
        let staticContainer = try staticDecoder.decode(staticPngData)
        #expect(staticContainer.data == nil)
    }

    @Test("Reader image processors preserve animated container data")
    @MainActor
    func testProcessorsPreserveAnimatedContainer() throws {
        let gifData = try makeAnimatedGIFData(frameCount: 2, frameDelay: 0.1)
        let image = try #require(UIImage(data: gifData))
        let container = ImageContainer(image: image, type: .gif, data: gifData)
        let request = ImageRequest(url: URL(string: "https://example.com/test.gif"))
        let context = ImageProcessingContext(
            request: request,
            response: ImageResponse(container: container, request: request),
            isCompleted: true
        )

        let cropped = try CropBordersProcessor().process(container, context: context)
        #expect(cropped.data == gifData)
        #expect(cropped.type == .gif)

        let downsampled = try DownsampleProcessor(width: 2).process(container, context: context)
        #expect(downsampled.data == gifData)
        #expect(downsampled.type == .gif)

        let upscaled = try UpscaleProcessor().process(container, context: context)
        #expect(upscaled.data == gifData)
        #expect(upscaled.type == .gif)
    }

    @Test("PageInterceptorProcessor preserves animated data when interceptor leaves image unmodified")
    func testPageInterceptorPreservesAnimatedData() throws {
        let gifData = try makeAnimatedGIFData(frameCount: 2, frameDelay: 0.1)
        let runner = TestableSourceRunner()
        let source = AidokuRunner.Source.test(runner: runner)
        let processor = PageInterceptorProcessor(source: source, pageContext: nil)

        let url = try #require(URL(string: "https://example.com/animated.gif"))
        let request = ImageRequest(
            urlRequest: URLRequest(url: url),
            processors: [processor],
            userInfo: [.processesKey: true]
        )
        let container = ImageContainer(image: UIImage(), data: gifData)
        let context = ImageProcessingContext(
            request: request,
            response: ImageResponse(container: container, request: request),
            isCompleted: true
        )

        let processed = try processor.process(container, context: context)
        #expect(processed.data == gifData)
        #expect(processed.type == .gif)
    }

    @Test("AnimatedImageView animates multi-frame data and stops cleanly on reuse or static assignment")
    @MainActor
    func testAnimatedImageViewLifecycle() throws {
        let gifData = try makeAnimatedGIFData(frameCount: 2, frameDelay: 0.1)
        let view = AnimatedImageView()

        view.animate(withImageData: gifData)
        #expect(view.isAnimatingImage)
        #expect(view.image != nil)

        view.prepareForReuse()
        #expect(!view.isAnimatingImage)
        #expect(view.image == nil)

        view.animate(withImageData: gifData)
        #expect(view.isAnimatingImage)

        let staticImage = try #require(UIImage(data: try makeStaticPNGData()))
        view.image = staticImage
        #expect(!view.isAnimatingImage)
        #expect(view.image === staticImage)
    }
}

private extension AnimatedImageTests {
    func makeDecoder(for data: Data) -> AnimatedImageDecoder? {
        let request = ImageRequest(url: URL(string: "https://example.com/image"))
        let context = ImageDecodingContext(request: request, data: data, isCompleted: true)
        guard let defaultDecoder = ImageDecoders.Default(context: context) else {
            return nil
        }
        return AnimatedImageDecoder(wrapping: defaultDecoder)
    }

    func makeAnimatedGIFData(frameCount: Int, frameDelay: TimeInterval) throws -> Data {
        let data = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, frameCount, nil)
        )
        let fileProperties = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFLoopCount: 0
            ]
        ] as CFDictionary
        CGImageDestinationSetProperties(destination, fileProperties)

        let frameProperties = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFUnclampedDelayTime: frameDelay
            ]
        ] as CFDictionary

        for index in 0..<frameCount {
            let color: UIColor = index.isMultiple(of: 2) ? .red : .blue
            let cgImage = try makeSolidCGImage(color: color)
            CGImageDestinationAddImage(destination, cgImage, frameProperties)
        }
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    func makeAnimatedPNGData(frameCount: Int, frameDelay: TimeInterval) throws -> Data {
        let data = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, frameCount, nil)
        )
        let fileProperties = [
            kCGImagePropertyPNGDictionary: [
                kCGImagePropertyAPNGLoopCount: 0
            ]
        ] as CFDictionary
        CGImageDestinationSetProperties(destination, fileProperties)

        let frameProperties = [
            kCGImagePropertyPNGDictionary: [
                kCGImagePropertyAPNGUnclampedDelayTime: frameDelay
            ]
        ] as CFDictionary

        for index in 0..<frameCount {
            let color: UIColor = index.isMultiple(of: 2) ? .green : .yellow
            let cgImage = try makeSolidCGImage(color: color)
            CGImageDestinationAddImage(destination, cgImage, frameProperties)
        }
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    func makeStaticPNGData() throws -> Data {
        let data = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        )
        let cgImage = try makeSolidCGImage(color: .white)
        CGImageDestinationAddImage(destination, cgImage, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    func makeSolidCGImage(color: UIColor) throws -> CGImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4))
        let image = renderer.image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        return try #require(image.cgImage)
    }
}
