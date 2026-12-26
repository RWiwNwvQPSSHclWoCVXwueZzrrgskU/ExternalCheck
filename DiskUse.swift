import Foundation

/// Ejecting one drive ejects everything on the same disk, so anything else
/// there that is being used has to finish first.
enum DiskUse {
    /// The drive itself, and any others on the same disk.
    static func sharing(_ volume: String, in connected: [ConnectedDrive]) -> [ConnectedDrive] {
        guard let drive = connected.first(where: { $0.volumeID == volume }) else { return [] }
        return connected.filter { $0.volumeID == volume || ($0.disk != nil && $0.disk == drive.disk) }
    }

    /// The names of the drives that have to finish before this one can be ejected.
    static func blockers(of volume: String, in connected: [ConnectedDrive], busy: Set<String>) -> [String] {
        sharing(volume, in: connected).filter { busy.contains($0.volumeID) }.map { $0.name }
    }
}

/// Decides when a drive may be ejected. Each disk is only asked to go once,
/// however many of its drives are waiting to.
struct EjectQueue {
    enum Answer: Equatable {
        case start
        case wait                  // until something on the disk has finished
        case blocked([String])     // by these drives
        case alreadyEjecting
    }

    private(set) var ejecting: Set<String> = []     // volumes that ejecting has been asked for
    private(set) var waiting: Set<String> = []

    func isEjecting(_ volume: String, in connected: [ConnectedDrive]) -> Bool {
        ejecting.contains(volume) || DiskUse.sharing(volume, in: connected).contains { ejecting.contains($0.volumeID) }
    }

    mutating func request(_ volume: String, in connected: [ConnectedDrive], busy: Set<String>, automatically: Bool) -> Answer {
        if isEjecting(volume, in: connected) {
            waiting.remove(volume)
            return .alreadyEjecting
        }
        let blockers = DiskUse.blockers(of: volume, in: connected, busy: busy)
        guard blockers.isEmpty else {
            if automatically { waiting.insert(volume) }
            return automatically ? .wait : .blocked(blockers)
        }
        // The others on this disk go with it.
        for drive in DiskUse.sharing(volume, in: connected) { waiting.remove(drive.volumeID) }
        waiting.remove(volume)
        ejecting.insert(volume)
        return .start
    }

    /// Whether or not it worked. After a failure it can be asked for again.
    mutating func finished(_ volume: String) { ejecting.remove(volume) }

    mutating func forget(allBut connected: [ConnectedDrive]) { waiting.formIntersection(connected.map { $0.volumeID }) }
}

/// Counts what is using each drive, because there can be more than one thing.
struct UseCount {
    private var counts: [String: Int] = [:]
    var volumes: Set<String> { Set(counts.keys) }
    mutating func begin(_ volume: String) { counts[volume, default: 0] += 1 }
    mutating func end(_ volume: String) {
        let left = (counts[volume] ?? 0) - 1
        counts[volume] = left > 0 ? left : nil
    }
}
