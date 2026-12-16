//
//  LibraryCategorySelectionHeader.swift
//  Aidoku
//
//  Created by Skitty on 2/25/26.
//

import UIKit

// based on MangaListSelectionHeaderDelegate

protocol LibraryCategorySelectionHeaderDelegate: AnyObject {
    func optionsSelected(_ indexPaths: [IndexPath])
}

class LibraryCategorySelectionHeader: UICollectionReusableView {
    weak var delegate: LibraryCategorySelectionHeaderDelegate?

    struct Option {
        let title: String
        var allowsMultipleSelection = false
    }

    struct Section {
        var title: String?
        var options: [Option] = []
    }

    var options: [Section] = [] {
        didSet { updateMenu() }
    }
    var lockedOptions: [IndexPath] = [] {
        didSet { updateMenu() }
    }

    private let titleLabel = UILabel()
    private let menuButton = UIButton(type: .roundedRect)

    private(set) var selectedOptions: [IndexPath] = [IndexPath(row: 0, section: 0)]

    override init(frame: CGRect) {
        super.init(frame: frame)
        configure()
        constrain()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure() {
        titleLabel.textColor = .secondaryLabel
        addSubview(titleLabel)

        menuButton.tintColor = .label
        var config = UIButton.Configuration.plain()
        config.image = UIImage(
            systemName: "chevron.down",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 13)
        )
        config.imagePadding = 3
        config.imagePlacement = .trailing
        config.contentInsets = .zero
        config.titleLineBreakMode = .byTruncatingTail
        menuButton.configuration = config

        updateMenu()
        menuButton.showsMenuAsPrimaryAction = true
        addSubview(menuButton)
    }

    func constrain() {
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        menuButton.translatesAutoresizingMaskIntoConstraints = false

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 16),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -4),

            menuButton.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 5),
            menuButton.trailingAnchor.constraint(lessThanOrEqualTo: safeAreaLayoutGuide.trailingAnchor, constant: -16),
            menuButton.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -4)
        ])
    }

    private func makeMenuChildren() -> [UIMenuElement] {
        var menus: [UIMenuElement] = []
        for (i, section) in options.enumerated() {
            var children: [UIAction] = []
            for (j, option) in section.options.enumerated() {
                let indexPath = IndexPath(row: j, section: i)
                let selected = selectedOptions.contains(indexPath)
                let attributes: UIMenuElement.Attributes = if option.allowsMultipleSelection, #available(iOS 16.0, *) {
                    .keepsMenuPresented
                } else {
                    []
                }
                children.append(
                    UIAction(
                        title: option.title,
                        image: lockedOptions.contains(indexPath) ? UIImage(systemName: "lock.fill") : nil,
                        attributes: attributes,
                        state: selected ? .on : .off
                    ) { [weak self] _ in
                        self?.toggleOption(indexPath)
                    }
                )
            }
            menus.append(UIMenu(title: section.title ?? "", options: .displayInline, children: children))
        }
        return menus
    }

    func updateMenu() {
        let children = makeMenuChildren()
        menuButton.menu = UIMenu(children: children)
        menuButton.contextMenuInteraction?.updateVisibleMenu { menu in
            menu.replacingChildren(children)
        }

        let title = selectedOptions
            .compactMap { options[safe: $0.section]?.options[safe: $0.row]?.title }
            .joined(separator: ", ")
        menuButton.configuration?.title = title
    }

    func toggleOption(_ indexPath: IndexPath) {
        guard let option = options[safe: indexPath.section]?.options[safe: indexPath.row] else {
            return
        }

        let newSelection: [IndexPath]
        if option.allowsMultipleSelection {
            var updated = selectedOptions.filter {
                options[safe: $0.section]?.options[safe: $0.row]?.allowsMultipleSelection == true
            }
            if let existingIndex = updated.firstIndex(of: indexPath) {
                updated.remove(at: existingIndex)
            } else {
                updated.append(indexPath)
            }
            if updated.isEmpty {
                newSelection = [IndexPath(row: 0, section: 0)]
            } else {
                newSelection = updated.sorted { ($0.section, $0.row) < ($1.section, $1.row) }
            }
        } else {
            newSelection = [indexPath]
        }

        guard newSelection != selectedOptions else {
            return
        }
        selectedOptions = newSelection
        updateMenu()
        delegate?.optionsSelected(selectedOptions)
    }

    func setSelectedOptions(_ indexPaths: [IndexPath]) {
        selectedOptions = indexPaths.isEmpty ? [IndexPath(row: 0, section: 0)] : indexPaths
        updateMenu()
    }
}
