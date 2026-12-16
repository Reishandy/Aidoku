//
//  GIFImageNode.swift
//  Aidoku
//
//  Created by Skitty on 6/23/25.
//

import AsyncDisplayKit
import VisionKit

class GIFImageNode: ASControlNode {
    var imageView: AnimatedImageView?
    var image: UIImage? { storedImage }
    private var storedImage: UIImage?
    private var storedAnimatedData: Data?
    private var renderToken: UInt64 = 0
    var storedInteractions: [UIInteraction] = []

    override var contentMode: UIView.ContentMode {
        didSet {
            imageView?.contentMode = contentMode
        }
    }

    override var isUserInteractionEnabled: Bool {
        didSet {
            imageView?.isUserInteractionEnabled = isUserInteractionEnabled
        }
    }

    @available(iOS 16.0, *)
    var imageAnalaysisInteraction: ImageAnalysisInteraction? {
        imageView?.interactions.first(where: { $0 is ImageAnalysisInteraction }) as? ImageAnalysisInteraction
    }

    override init() {
        super.init()

        setViewBlock { [weak self] in
            MainActor.assumeIsolated {
                let animatedView = AnimatedImageView()
                animatedView.image = self?.storedImage
                animatedView.isUserInteractionEnabled = true
                if let contentMode = self?.contentMode {
                    animatedView.contentMode = contentMode
                }
                if let data = self?.storedAnimatedData {
                    animatedView.animate(withImageData: data)
                }
                if let storedInteractions = self?.storedInteractions {
                    storedInteractions.forEach {
                        animatedView.addInteraction($0)
                    }
                    self?.storedInteractions = []
                }
                self?.imageView = animatedView
                return animatedView
            }
        }
    }

    func setImage(_ image: UIImage?, animatedData: Data? = nil) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                applyImage(image, animatedData: animatedData)
            }
        } else {
            Task { @MainActor [weak self] in
                self?.applyImage(image, animatedData: animatedData)
            }
        }
    }

    func reset() {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                applyReset()
            }
        } else {
            Task { @MainActor [weak self] in
                self?.applyReset()
            }
        }
    }

    @MainActor
    private func applyImage(_ image: UIImage?, animatedData: Data?) {
        if
            storedImage === image,
            storedAnimatedData == animatedData,
            let imageView,
            animatedData == nil || imageView.isAnimatingImage
        {
            return
        }

        storedImage = image
        storedAnimatedData = animatedData
        renderToken &+= 1

        guard let imageView else { return }
        imageView.image = image
        if let animatedData {
            imageView.animate(withImageData: animatedData)
        }
    }

    @MainActor
    private func applyReset() {
        storedImage = nil
        storedAnimatedData = nil
        renderToken &+= 1
        imageView?.prepareForReuse()
    }

    @MainActor
    func addInteraction(_ interaction: UIInteraction) {
        if let imageView {
            imageView.addInteraction(interaction)
        } else {
            storedInteractions.append(interaction)
        }
    }

    @MainActor
    @available(iOS 16.0, *)
    func removeImageAnalysisInteraction() {
        guard
            let imageView,
            let interaction = imageView.interactions.first(where: { $0 is ImageAnalysisInteraction })
        else {
            return
        }
        imageView.removeInteraction(interaction)
    }
}
