//
//  AnimatedImageView.swift
//  Aidoku
//

@preconcurrency import ImageIO
import UIKit

@MainActor
final class AnimatedImageView: UIImageView {
    private final class DisplayLinkProxy: NSObject {
        weak var target: AnimatedImageView?

        init(target: AnimatedImageView) {
            self.target = target
        }

        @objc func handleTick(_ displayLink: CADisplayLink) {
            MainActor.assumeIsolated {
                target?.handleDisplayLinkTick(displayLink)
            }
        }
    }

    private static let decodeQueue = DispatchQueue(
        label: "app.aidoku.animated-image-decode",
        qos: .userInteractive
    )

    private var imageSource: CGImageSource?
    private var frameCount = 0
    private var frameDurations: [TimeInterval] = []
    private var loopCount = 0
    private var currentFrameIndex = 0
    private var completedLoops = 0
    private var accumulator: TimeInterval = 0
    private var lastTimestamp: CFTimeInterval?

    nonisolated(unsafe) private var displayLink: CADisplayLink?
    private var animationGeneration: UInt64 = 0
    private var pendingNextFrame: (index: Int, image: UIImage)?
    private var isDecodingNextFrame = false
    private var isUpdatingAnimationFrame = false

    private(set) var isAnimatingImage = false

    override var image: UIImage? {
        get { super.image }
        set {
            if !isUpdatingAnimationFrame {
                stopAnimatingImage(clearImage: false)
            }
            super.image = newValue
        }
    }

    deinit {
        displayLink?.invalidate()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil && isAnimatingImage {
            startDisplayLink()
            prefetchNextFrame()
        } else {
            stopDisplayLink()
        }
    }

    func animate(withImageData data: Data) {
        stopAnimatingImage(clearImage: false)

        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else {
            return
        }

        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return }

        if count == 1 {
            if super.image == nil, let frame = Self.decodeFrame(from: source, at: 0) {
                setAnimationFrame(frame)
            }
            return
        }

        var durations: [TimeInterval] = []
        durations.reserveCapacity(count)
        for index in 0..<count {
            durations.append(AnimatedImageHelper.frameDuration(for: source, at: index))
        }

        imageSource = source
        frameCount = count
        frameDurations = durations
        loopCount = AnimatedImageHelper.loopCount(for: source)
        currentFrameIndex = 0
        completedLoops = 0
        accumulator = 0
        lastTimestamp = nil
        pendingNextFrame = nil
        isDecodingNextFrame = false
        isAnimatingImage = true

        if super.image == nil, let firstFrame = Self.decodeFrame(from: source, at: 0) {
            setAnimationFrame(firstFrame)
        }

        prefetchNextFrame()
        if window != nil {
            startDisplayLink()
        }
    }

    func stopAnimatingImage(clearImage: Bool = false) {
        animationGeneration &+= 1
        stopDisplayLink()
        imageSource = nil
        frameCount = 0
        frameDurations = []
        loopCount = 0
        currentFrameIndex = 0
        completedLoops = 0
        accumulator = 0
        lastTimestamp = nil
        pendingNextFrame = nil
        isDecodingNextFrame = false
        isAnimatingImage = false

        if clearImage {
            isUpdatingAnimationFrame = true
            super.image = nil
            isUpdatingAnimationFrame = false
        }
    }

    func prepareForReuse() {
        stopAnimatingImage(clearImage: true)
    }

    private func setAnimationFrame(_ image: UIImage) {
        isUpdatingAnimationFrame = true
        super.image = image
        isUpdatingAnimationFrame = false
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        lastTimestamp = nil
        let proxy = DisplayLinkProxy(target: self)
        let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.handleTick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        lastTimestamp = nil
    }

    private func handleDisplayLinkTick(_ displayLink: CADisplayLink) {
        guard isAnimatingImage, frameCount > 1 else {
            stopDisplayLink()
            return
        }

        guard let previous = lastTimestamp else {
            lastTimestamp = displayLink.timestamp
            prefetchNextFrame()
            return
        }

        let dt = min(max(0, displayLink.timestamp - previous), 0.25)
        lastTimestamp = displayLink.timestamp
        accumulator += dt

        let currentDuration = frameDurations[currentFrameIndex]
        guard accumulator >= currentDuration else {
            if pendingNextFrame == nil && !isDecodingNextFrame {
                prefetchNextFrame()
            }
            return
        }

        let nextIndex = (currentFrameIndex + 1) % frameCount
        guard let nextFrame = pendingNextFrame, nextFrame.index == nextIndex else {
            accumulator = currentDuration
            if !isDecodingNextFrame {
                prefetchNextFrame()
            }
            return
        }

        if nextIndex == 0 {
            completedLoops += 1
            if loopCount > 0 && completedLoops >= loopCount {
                stopAnimatingImage(clearImage: false)
                return
            }
        }

        accumulator = min(accumulator - currentDuration, frameDurations[nextIndex])
        currentFrameIndex = nextIndex
        pendingNextFrame = nil
        setAnimationFrame(nextFrame.image)
        prefetchNextFrame()
    }

    private func prefetchNextFrame() {
        guard
            isAnimatingImage,
            frameCount > 1,
            !isDecodingNextFrame,
            let source = imageSource
        else {
            return
        }

        let nextIndex = (currentFrameIndex + 1) % frameCount
        if pendingNextFrame?.index == nextIndex {
            return
        }

        isDecodingNextFrame = true
        let generation = animationGeneration

        Self.decodeQueue.async { [weak self] in
            let decodedImage = Self.decodeFrame(from: source, at: nextIndex)
            DispatchQueue.main.async {
                guard let self, self.animationGeneration == generation, self.isAnimatingImage else {
                    return
                }
                self.isDecodingNextFrame = false
                if let decodedImage {
                    self.pendingNextFrame = (nextIndex, decodedImage)
                }
            }
        }
    }

    private nonisolated static func decodeFrame(from source: CGImageSource, at index: Int) -> UIImage? {
        let options = [
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldCache: false
        ] as CFDictionary
        guard let cgImage = CGImageSourceCreateImageAtIndex(source, index, options) else {
            return nil
        }
        let orientation = AnimatedImageHelper.imageOrientation(for: source, at: index)
        return UIImage(cgImage: cgImage, scale: 1, orientation: orientation)
    }
}
