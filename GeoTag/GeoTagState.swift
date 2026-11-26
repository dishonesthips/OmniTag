import AppKit
import Coords
import CoreLocation
import GpxTrackLog
import ImageData
import Metadata
import OSLog
import SwiftUI

// GeoTag application state

struct GeoTagState {
    var version = 1
    var imageData: [ImageData] = []

    // individual images are accessed by ID.
    subscript(id: ImageData.ID?) -> ImageData {
        get {
            if let index = imageData.firstIndex(where: { $0.id == id }) {
                return imageData[index]
            }

            // A view may hold on to an ID that is no longer in the table
            // If it tries to access the image associated with that id
            // return a fake image
            return ImageData()
        }
        set {
            if let index = imageData.firstIndex(where: { $0.id == id }) {
                imageData[index] = newValue
            } else {
                let badId = id ?? -1
                Logger(subsystem: Bundle.main.bundleIdentifier ?? "GeoTag",
                       category: "GeoTagState")
                    .error("no data for id \(badId, privacy: .public)")
            }
        }
    }

    var selection: Set<ImageData.ID> = []
    var mostSelected: ImageData.ID?
    var currentLocation: Coords? {
        if let id = mostSelected {
            return self[id].metadata.location
        }
        return nil
    }
    var sortOrder = [KeyPathComparator(\ImageData.name)]
    var omniTagMode: OmniTagMode = .location
    var imageSortOrder: ImageSortOrder = .default
    var loadedFilmMetadata: Set<ImageData.ID> = []
    var unsavedChanges = false

    // Search exists for items in the Image Table and locations
    // on a map.
    var searchActive = false
    var searchText = ""
    var mapSearchActive = false
    var places: [Place] = []

    // pasteboard actions vary with the selected field. Textfields
    // and search fields use normal actions, table selections use
    // GeoTag specific actions. Track that here.
    var textfieldActive = false

    // Image import variables
    var importFiles = false
    var gpsStatus = false
    var uniqueURLs: [URL]?
    var scopedURLs: [URL] = []

    // GPX File Loading information
    var gpxTracks: [GpxTrackLog] = []
    var gpxGoodFileNames: [String] = []
    var gpxBadFileNames: [String] = []

    // image save/update variables
    var saveInProgress = false
    var libraryImages: [ImageData.ID] = []
    var fileImages: [ImageData.ID] = []
    var xmpImages: [ImageData.ID] = []
    var backupURL: URL?

    var mainWindow: NSWindow?
    var showLogWindow = false
    var showTimeZoneWindow = false
    var timeZone = TimeZone.current

    // confirmation required properties
    // A confirmation may required optional data or an action
    var presentConfirmation = false
    var confirmationMessage: String?
    var confirmationEvent: GeoTagEvent?

    // various actions can cause a sheet to be presented.  A stack of sheets
    // is supported so important notifications are not lost
    var sheetType: SheetType?
    var sheetStack: [SheetInfo] = []
    var sheetError: String?
    var sheetMessage: String?

    // The folder containing backups is scanned at startup and when a
    // new backup folder is selected. The user is given the option to remove
    // backups older than 7 days.

    var oldFiles: [URL] = []
    var folderSize = 0
    var deletedSize = 0
}

// GeoTagState is only updated in the reducer.  Every pass through
// the reducer the version property is updated. It is sufficient to
// compare versions to determine if two instances are the same.

extension GeoTagState: Equatable {
    static func == (lhs: GeoTagState, rhs: GeoTagState) -> Bool {
        return lhs.version == rhs.version
    }
}

// while the state is only updated in the reducer the isDocumentEdited
// flag for the mainWindow needs to follow the unsavedChanges flag which
// might change as a result of an undo or redo action. The following
// functions address that situation

extension GeoTagState {
    static func didUndoRedo(_ state: GeoTagState) {
        Task { @MainActor in
            state.mainWindow?.isDocumentEdited = state.unsavedChanges
        }
    }
}

// The order the image table lists photos in. Album is the order
// the photos were loaded in.
enum ImageSortOrder: String, CaseIterable, Identifiable, Sendable {
    case `default` = "Album"
    case timestamp = "Timestamp"
    case location = "Location"

    var id: Self { self }
    var title: String { rawValue }
}

extension Array where Element == ImageData {
    // The images arranged in the given order. Timestamp orders by
    // creation time, oldest first, with timestamp-less images last.
    // Location chains the located images so each one is the nearest
    // remaining image to the previous one, starting from the image
    // nearest to latitude 0, longitude 0, with location-less images
    // last. Ties keep the current order.
    func ordered(by order: ImageSortOrder) -> [ImageData] {
        switch order {
        case .default:
            return self
        case .timestamp:
            return enumerated().sorted { lhs, rhs in
                switch (lhs.element.metadata.dateTimeCreated,
                        rhs.element.metadata.dateTimeCreated) {
                case let (left?, right?):
                    return left == right
                        ? lhs.offset < rhs.offset
                        : left < right
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                case (nil, nil):
                    return lhs.offset < rhs.offset
                }
            }
            .map(\.element)
        case .location:
            var remaining: [(offset: Int, image: ImageData)] = []
            var unlocated: [ImageData] = []
            for (offset, image) in enumerated() {
                if image.metadata.location != nil {
                    remaining.append((offset: offset, image: image))
                } else {
                    unlocated.append(image)
                }
            }
            guard !remaining.isEmpty else { return self }
            var chained: [ImageData] = []
            var current = remaining.remove(
                at: nearestEntry(in: remaining,
                                 to: Coords(latitude: 0, longitude: 0)))
            chained.append(current.image)
            while !remaining.isEmpty {
                // Every remaining entry has a location (checked when
                // the list was built), as does the current entry.
                let next = remaining.remove(
                    at: nearestEntry(
                        in: remaining,
                        to: current.image.metadata.location!))
                chained.append(next.image)
                current = next
            }
            return chained + unlocated
        }
    }
}

// The index of the entry whose location is nearest to `point`.
// Entries are scanned in order and only a strictly smaller distance
// replaces the best, so ties go to the earliest entry.
private func nearestEntry(in entries: [(offset: Int, image: ImageData)],
                          to point: Coords) -> Int {
    var best = 0
    var bestDistance = Double.greatestFiniteMagnitude
    for (index, entry) in entries.enumerated() {
        guard let location = entry.image.metadata.location else { continue }
        let distance = coordinateDistance(location, point)
        if distance < bestDistance {
            bestDistance = distance
            best = index
        }
    }
    return best
}

// Great-circle distance in metres between two coordinates.
private func coordinateDistance(_ a: Coords, _ b: Coords) -> Double {
    let radius = 6_371_000.0
    let dLat = (b.latitude - a.latitude) * .pi / 180
    let dLon = (b.longitude - a.longitude) * .pi / 180
    let lat1 = a.latitude * .pi / 180
    let lat2 = b.latitude * .pi / 180
    let h = sin(dLat / 2) * sin(dLat / 2)
        + cos(lat1) * cos(lat2) * sin(dLon / 2) * sin(dLon / 2)
    return 2 * radius * asin(sqrt(h))
}
