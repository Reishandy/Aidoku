//
//  ChapterObject.swift
//  Aidoku
//
//  Created by Skitty on 1/27/22.
//

import Foundation
import CoreData
import AidokuRunner

@objc(ChapterObject)
public class ChapterObject: NSManagedObject {
    var identifier: ChapterIdentifier {
        .init(sourceKey: sourceId, mangaKey: mangaId, chapterKey: id)
    }

    func load(
        from chapter: AidokuRunner.Chapter,
        mangaId: MangaIdentifier,
        sourceOrder: Int? = nil
    ) {
        if sourceId != mangaId.sourceKey {
            sourceId = mangaId.sourceKey
        }
        if self.mangaId != mangaId.mangaKey {
            self.mangaId = mangaId.mangaKey
        }
        if id != chapter.key {
            id = chapter.key
        }
        if title != chapter.title {
            title = chapter.title
        }
        let newScanlator = chapter.scanlators.flatMap { $0.isEmpty ? nil : $0.joined(separator: ", ") }
        if scanlator != newScanlator {
            scanlator = newScanlator
        }
        let newUrl = chapter.url?.absoluteString
        if url != newUrl {
            url = newUrl
        }
        let newLang = chapter.language ?? ""
        if lang != newLang {
            lang = newLang
        }
        let newChapter = chapter.chapterNumber.map { NSNumber(value: $0) }
        if self.chapter?.floatValue != newChapter?.floatValue {
            self.chapter = newChapter
        }
        let newVolume = chapter.volumeNumber.map { NSNumber(value: $0) }
        if volume?.floatValue != newVolume?.floatValue {
            volume = newVolume
        }
        if let newDate = chapter.dateUploaded {
            if dateUploaded == nil || abs(dateUploaded!.timeIntervalSince(newDate)) >= 86_400 {
                dateUploaded = newDate
            }
        }
        if thumbnail != chapter.thumbnail {
            thumbnail = chapter.thumbnail
        }
        if locked != chapter.locked {
            locked = chapter.locked
        }
        if let sourceOrder {
            let newOrder = Int16(sourceOrder)
            if self.sourceOrder != newOrder {
                self.sourceOrder = newOrder
            }
        }
    }

    func toChapter() -> Chapter {
        Chapter(
            sourceId: sourceId,
            id: id,
            mangaId: mangaId,
            title: title,
            scanlator: scanlator,
            url: url,
            lang: lang,
            chapterNum: chapter == -1 ? nil : chapter?.floatValue,
            volumeNum: volume == -1 ? nil : volume?.floatValue,
            dateUploaded: dateUploaded,
            thumbnail: thumbnail,
            locked: locked,
            sourceOrder: Int(sourceOrder)
        )
    }

    func toNewChapter() -> AidokuRunner.Chapter {
        .init(
            key: id,
            title: title,
            chapterNumber: chapter == -1 ? nil : chapter?.floatValue,
            volumeNumber: volume == -1 ? nil : volume?.floatValue,
            dateUploaded: dateUploaded,
            scanlators: scanlator?.components(separatedBy: ", "),
            url: url.flatMap({ URL(string: $0) }),
            language: lang,
            thumbnail: thumbnail,
            locked: locked
        )
    }
}

extension ChapterObject {

    @nonobjc public class func fetchRequest() -> NSFetchRequest<ChapterObject> {
        NSFetchRequest<ChapterObject>(entityName: "Chapter")
    }

    @NSManaged public var sourceId: String
    @NSManaged public var mangaId: String
    @NSManaged public var id: String
    @NSManaged public var title: String?
    @NSManaged public var scanlator: String?
    @NSManaged public var url: String?
    @NSManaged public var lang: String
    @NSManaged public var chapter: NSNumber?
    @NSManaged public var volume: NSNumber?
    @NSManaged public var dateUploaded: Date?
    @NSManaged public var thumbnail: String?
    @NSManaged public var locked: Bool
    @NSManaged public var sourceOrder: Int16

    @NSManaged public var manga: MangaObject?
    @NSManaged public var history: HistoryObject?
    @NSManaged public var mangaUpdate: MangaUpdateObject?
    @NSManaged public var fileInfo: LocalFileInfoObject?
}

extension ChapterObject: Identifiable {

}
