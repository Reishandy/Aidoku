//
//  LibraryMultiCategoryTests.swift
//  Aidoku
//
//  Created by Aidoku on 12/16/26.
//

@testable import Aidoku
import Foundation
import Testing
import UIKit

@MainActor
struct LibraryMultiCategoryTests {
    private final class MockDelegate: LibraryCategorySelectionHeaderDelegate {
        var selections: [[IndexPath]] = []

        func optionsSelected(_ indexPaths: [IndexPath]) {
            selections.append(indexPaths)
        }
    }

    private func makeHeader() -> (LibraryCategorySelectionHeader, MockDelegate) {
        let header = LibraryCategorySelectionHeader(frame: .zero)
        let delegate = MockDelegate()
        header.delegate = delegate
        header.options = [
            LibraryCategorySelectionHeader.Section(options: [
                LibraryCategorySelectionHeader.Option(title: "All", allowsMultipleSelection: false),
                LibraryCategorySelectionHeader.Option(title: "Uncategorized", allowsMultipleSelection: true)
            ]),
            LibraryCategorySelectionHeader.Section(title: "Categories", options: [
                LibraryCategorySelectionHeader.Option(title: "Action", allowsMultipleSelection: true),
                LibraryCategorySelectionHeader.Option(title: "Comedy", allowsMultipleSelection: true)
            ]),
            LibraryCategorySelectionHeader.Section(title: "Filter Groups", options: [
                LibraryCategorySelectionHeader.Option(title: "Favorites", allowsMultipleSelection: false)
            ])
        ]
        return (header, delegate)
    }

    @Test func toggleMultipleCategoriesAndFallbackToAll() {
        let (header, delegate) = makeHeader()
        let all = IndexPath(row: 0, section: 0)
        let action = IndexPath(row: 0, section: 1)
        let comedy = IndexPath(row: 1, section: 1)

        #expect(header.selectedOptions == [all])

        header.toggleOption(action)
        #expect(header.selectedOptions == [action])

        header.toggleOption(comedy)
        #expect(header.selectedOptions == [action, comedy])

        header.toggleOption(action)
        #expect(header.selectedOptions == [comedy])

        header.toggleOption(comedy)
        #expect(header.selectedOptions == [all])

        #expect(delegate.selections == [
            [action],
            [action, comedy],
            [comedy],
            [all]
        ])
    }

    @Test func filterGroupAndUncategorizedSelectionTransitions() {
        let (header, delegate) = makeHeader()
        let uncategorized = IndexPath(row: 1, section: 0)
        let action = IndexPath(row: 0, section: 1)
        let comedy = IndexPath(row: 1, section: 1)
        let filterGroup = IndexPath(row: 0, section: 2)

        header.toggleOption(comedy)
        header.toggleOption(uncategorized)
        #expect(header.selectedOptions == [uncategorized, comedy])

        // Single-select filter group replaces multi-selection
        header.toggleOption(filterGroup)
        #expect(header.selectedOptions == [filterGroup])

        // Multi-select category replaces filter group
        header.toggleOption(action)
        #expect(header.selectedOptions == [action])

        #expect(delegate.selections.last == [action])
    }

    @Test func setSelectedOptionsDoesNotFireDelegateAndNormalizesEmpty() {
        let (header, delegate) = makeHeader()
        let all = IndexPath(row: 0, section: 0)
        let action = IndexPath(row: 0, section: 1)

        header.setSelectedOptions([action])
        #expect(header.selectedOptions == [action])
        #expect(delegate.selections.isEmpty)

        header.setSelectedOptions([])
        #expect(header.selectedOptions == [all])
        #expect(delegate.selections.isEmpty)
    }

    @Test func viewModelMigrationAndSelectionHelpers() {
        let prevLegacy = AppSettings.library.currentCategory.get()
        let prevMulti = AppSettings.library.currentCategories.get()
        let prevLock = AppSettings.library.lockLibrary.get()
        let prevLockedCategories = AppSettings.library.lockedCategories.get()
        defer {
            AppSettings.library.currentCategory.set(prevLegacy)
            AppSettings.library.currentCategories.set(prevMulti)
            AppSettings.library.lockLibrary.set(prevLock)
            AppSettings.library.lockedCategories.set(prevLockedCategories)
        }

        AppSettings.library.currentCategories.set([])
        AppSettings.library.currentCategory.set("Action")
        AppSettings.library.lockLibrary.set(true)
        AppSettings.library.lockedCategories.set(["Drama"])

        let vm = LibraryViewModel()
        vm.categories = ["Action", "Drama"]
        vm.filterGroups = [FilterGroup(title: "Favorites", filters: [])]

        // Migrates legacy currentCategory and clears it
        #expect(vm.currentCategories == ["Action"])
        #expect(AppSettings.library.currentCategory.get() == nil)
        #expect(vm.singleRealCategory == "Action")
        #expect(!vm.isCategoryLocked())

        // Combining unlocked and locked category locks the view
        vm.currentCategories = ["Action", "Drama"]
        #expect(vm.selectedRealCategories == ["Action", "Drama"])
        #expect(vm.singleRealCategory == nil)
        #expect(vm.isCategoryLocked())

        // Uncategorized + real category
        vm.currentCategories = ["", "Action"]
        #expect(vm.isInUncategorizedCategory)
        #expect(vm.selectedRealCategories == ["Action"])
        #expect(vm.isCategoryLocked())

        // All selected
        vm.currentCategories = []
        #expect(vm.isAllSelected)
        #expect(vm.isCategoryLocked())
    }
}
