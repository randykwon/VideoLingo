import Foundation
import Testing
@testable import VideoLingoCore

private func file(_ name: String, size: Int64 = 0, downloaded: TimeInterval? = nil, modified: TimeInterval? = nil, folder: String = "/v") -> LibrarySort.Fields {
    .init(path: folder + "/" + name, name: name, size: size,
          downloadedAt: downloaded.map { Date(timeIntervalSince1970: $0) },
          modifiedAt: modified.map { Date(timeIntervalSince1970: $0) })
}

private func order(_ sort: LibrarySort, _ files: [LibrarySort.Fields]) -> [String] {
    sort.sorted(files) { $0 }.map(\.name)
}

@Test func librarySortNamesUseNaturalNumbers() {
    let files = ["영상 10", "영상 2", "Clip 1", "영상 1"].map { file($0) }
    let ascending = order(LibrarySort(.name), files)
    #expect(ascending.filter { $0.hasPrefix("영상") } == ["영상 1", "영상 2", "영상 10"])
    #expect(order(LibrarySort(.name, ascending: false), files) == ascending.reversed())
}

@Test func librarySortPutsUnknownValuesLastInBothDirections() {
    let files = [file("모름"), file("옛것", size: 5, downloaded: 1_000, modified: 9), file("새것", size: 9, downloaded: 2_000, modified: 5)]
    #expect(order(LibrarySort(.downloaded), files) == ["새것", "옛것", "모름"])
    #expect(order(LibrarySort(.downloaded, ascending: true), files) == ["옛것", "새것", "모름"])
    #expect(order(LibrarySort(.size), files) == ["새것", "옛것", "모름"])
    #expect(order(LibrarySort(.size, ascending: true), files) == ["옛것", "새것", "모름"])
    #expect(order(LibrarySort(.modified), files) == ["옛것", "새것", "모름"])
}

@Test func librarySortBreaksTiesByNameThenPath() {
    let files = [file("b 10", size: 7), file("b 2", size: 7), file("a", size: 7)]
    for ascending in [true, false] {
        #expect(order(LibrarySort(.size, ascending: ascending), files) == ["a", "b 2", "b 10"])
    }
    let same = [file("x", size: 1, folder: "/2"), file("x", size: 1, folder: "/1")]
    #expect(LibrarySort(.size).sorted(same) { $0 }.map(\.path) == ["/1/x", "/2/x"])
}

@Test func librarySortSurvivesRelaunch() {
    for key in LibrarySort.Key.allCases {
        for ascending in [true, false] {
            let sort = LibrarySort(key, ascending: ascending)
            #expect(LibrarySort(rawValue: sort.rawValue) == sort)
        }
    }
    #expect(LibrarySort(rawValue: "깨진 값") == nil)
    #expect(LibrarySort(rawValue: "name:sideways") == nil)
    #expect(LibrarySort(.name).ascending)
    #expect(!LibrarySort(.downloaded).ascending)
}

@Test func libraryDownloadDatePrefersRecordThenAddedThenCreated() {
    let a = Date(timeIntervalSince1970: 1_700_000_000), b = a + 60, c = a + 120
    #expect(LibraryDownloadDate.resolve(recorded: a, added: b, created: c) == a)
    #expect(LibraryDownloadDate.resolve(recorded: nil, added: b, created: c) == b)
    #expect(LibraryDownloadDate.resolve(recorded: nil, added: nil, created: c) == c)
    #expect(LibraryDownloadDate.resolve(recorded: nil, added: nil, created: nil) == nil)
    // exFAT의 빈 날짜(1980년)는 모르는 것으로 처리합니다.
    #expect(LibraryDownloadDate.resolve(recorded: nil, added: nil, created: Date(timeIntervalSince1970: 315_532_800)) == nil)
}

@Test func libraryDownloadRecordsIgnoreScannedAndUnfinishedItems() {
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    func item(_ path: String?, _ status: YouTubeDownloadStatus, _ completed: Date?) -> YouTubeDownloadItem {
        .init(sourceURL: "https://example.com", outputDirectory: "/d", outputFilePath: path, status: status,
              createdAt: start, completedAt: completed)
    }
    let dates = LibraryDownloadDate.recorded(in: [
        item("/d/한 글.mp4", .completed, start + 9), item("/d/한 글.mp4", .completed, start + 5),
        item("/d/scan.mp4", .completed, start), item("/d/stop.mp4", .cancelled, start + 3),
        item(nil, .completed, start + 3)
    ])
    #expect(dates == ["/d/한 글.mp4": start + 9])
}

@Test func libraryFolderMovesUpToItsRegisteredRootThenToAll() {
    let roots = ["/Volumes/A/dn/", "/Volumes/A/dn2/"]
    #expect(LibraryFolderPath.parent(of: "/Volumes/A/dn/x/y/", in: roots) == "/Volumes/A/dn/x")
    #expect(LibraryFolderPath.parent(of: "/Volumes/A/dn/x", in: roots) == "/Volumes/A/dn/")
    #expect(LibraryFolderPath.parent(of: "/Volumes/A/dn", in: roots) == "")
    #expect(LibraryFolderPath.parent(of: "/else/where", in: roots) == "")
    #expect(LibraryFolderPath.root(of: "/Volumes/A/dn2/x", in: roots) == "/Volumes/A/dn2/")
}
