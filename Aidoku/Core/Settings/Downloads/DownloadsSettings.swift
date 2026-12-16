//
//  DownloadsSettings.swift
//  Aidoku
//
//  Created by skitty on 8/29/26.
//

struct DownloadsSettings: Sendable {
    var keys: [any SettingsDefault] {
        [
            compress,
            parallel,
            background,
            downloadOnlyOnWifi,
            deleteDownloadAfterReading,
            excludedDeleteCategories,
            autoDownload,
            autoDownloadConditions
        ]
    }

    let compress = SettingsKey<Bool>("Downloads.compress", default: true)
    let parallel = SettingsKey<Bool>("Downloads.parallel", default: true)
    let background = SettingsKey<Bool>("Downloads.background", default: true)

    let downloadOnlyOnWifi = SettingsKey<Bool>("Library.downloadOnlyOnWifi", default: false)
    let deleteDownloadAfterReading = SettingsKey<Bool>("Library.deleteDownloadAfterReading", default: false)
    let excludedDeleteCategories = SettingsKey<[String]>("Downloads.excludedDeleteCategories", default: [])

    let autoDownload = SettingsKey<Bool>("Downloads.autoDownload", default: false)
    let autoDownloadConditions = SettingsKey<[String]>("Downloads.autoDownloadConditions", default: [])

    func shouldDeleteDownloadAfterReading(
        deleteEnabled: Bool? = nil,
        excludedCategories: [String]? = nil,
        mangaCategories: [String]
    ) -> Bool {
        let isDeleteEnabled = deleteEnabled ?? deleteDownloadAfterReading.get()
        guard isDeleteEnabled else { return false }
        let excluded = excludedCategories ?? excludedDeleteCategories.get()
        guard !excluded.isEmpty else { return true }
        return !excluded.contains(where: mangaCategories.contains)
    }
}
