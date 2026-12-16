//
//  DeleteDownloadCategoryTests.swift
//  Aidoku
//
//  Created by Aidoku on 12/16/26.
//

@testable import Aidoku
import Testing

struct DeleteDownloadCategoryTests {
    @Test func returnsFalseWhenDeleteSettingDisabled() {
        #expect(!AppSettings.downloads.shouldDeleteDownloadAfterReading(
            deleteEnabled: false,
            excludedCategories: [],
            mangaCategories: ["Action"]
        ))
    }

    @Test func returnsTrueWhenExcludedCategoriesEmpty() {
        #expect(AppSettings.downloads.shouldDeleteDownloadAfterReading(
            deleteEnabled: true,
            excludedCategories: [],
            mangaCategories: ["Action"]
        ))
    }

    @Test func returnsFalseWhenMangaMatchesExcludedCategory() {
        #expect(!AppSettings.downloads.shouldDeleteDownloadAfterReading(
            deleteEnabled: true,
            excludedCategories: ["Keep"],
            mangaCategories: ["Keep"]
        ))
        #expect(!AppSettings.downloads.shouldDeleteDownloadAfterReading(
            deleteEnabled: true,
            excludedCategories: ["Keep", "Favorites"],
            mangaCategories: ["Action", "Favorites"]
        ))
    }

    @Test func returnsTrueWhenMangaOnlyInNonExcludedCategories() {
        #expect(AppSettings.downloads.shouldDeleteDownloadAfterReading(
            deleteEnabled: true,
            excludedCategories: ["Keep", "Favorites"],
            mangaCategories: ["Action", "Comedy"]
        ))
    }

    @Test func returnsTrueWhenMangaHasNoCategories() {
        #expect(AppSettings.downloads.shouldDeleteDownloadAfterReading(
            deleteEnabled: true,
            excludedCategories: ["Keep"],
            mangaCategories: []
        ))
    }
}
