//
//  UIScrollView+EdgeEffect.swift
//  Aidoku
//

import UIKit

extension UIScrollView {
    func applySoftEdgeEffectsOniOS27() {
        if #available(iOS 27.0, *) {
            topEdgeEffect.style = .soft
            bottomEdgeEffect.style = .soft
        }
    }
}
