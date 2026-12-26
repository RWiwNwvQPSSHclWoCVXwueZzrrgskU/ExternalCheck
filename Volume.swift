import DiskArbitration
import Foundation
import IOKit

struct ConnectedDrive: Equatable {
    let volumeID: String
    let name: String
    let capacity: Int64?
    var url: URL? = nil        // where it is now
    var free: Int64? = nil     // nil if not known
    var disk: String? = nil    // the same for every drive on one disk, while it is plugged in
}

/// Tells drives apart, and finds a drive again when it is plugged back in.
enum Volume {
    /// Different for every drive, even two with the same name. Nil if the drive doesn't say.
    static func id(of url: URL) -> String? {
        // A new URL, because URLs remember old answers.
        let values = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.volumeUUIDStringKey])
        return values?.volumeUUIDString
    }

    /// The external drives plugged in now. Disk images, network drives and the Mac's own drive are left out.
    static func connectedDrives() -> [ConnectedDrive] {
        let keys: Set<URLResourceKey> = [.volumeUUIDStringKey, .volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
                                         .volumeIsInternalKey, .volumeIsLocalKey, .volumeIsBrowsableKey]
        let mounted = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys),
                                                            options: .skipHiddenVolumes) ?? []
        return mounted.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: keys), let id = values.volumeUUIDString,
                  values.volumeIsLocal == true, values.volumeIsBrowsable == true, values.volumeIsInternal != true,
                  url.path != "/", !isDiskImage(url) else { return nil }
            return ConnectedDrive(volumeID: id, name: values.volumeName ?? url.lastPathComponent,
                                  capacity: values.volumeTotalCapacity.map { Int64($0) }, url: url,
                                  free: values.volumeAvailableCapacity.map { Int64($0) }, disk: disk(of: url))
        }
    }

    /// The physical disk a drive is on, such as "disk4". An APFS drive says it is on
    /// a disk of its own, so follow it down to the real one.
    static func disk(of url: URL) -> String? {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL) else { return nil }
        var entry: io_registry_entry_t = DADiskCopyIOMedia(disk)
        var name: String?
        func property(_ key: String) -> Any? {
            IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }
        while entry != 0 {
            if IOObjectConformsTo(entry, "IOMedia") != 0, property("Whole") as? Bool == true,
               let found = property("BSD Name") as? String { name = found }
            var parent: io_registry_entry_t = 0
            let result = IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent)
            IOObjectRelease(entry)
            entry = result == KERN_SUCCESS ? parent : 0
        }
        return name
    }

    private static func isDiskImage(_ url: URL) -> Bool {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL),
              let details = DADiskCopyDescription(disk) as? [String: Any] else { return false }
        return details[kDADiskDescriptionDeviceModelKey as String] as? String == "Disk Image"
    }

    /// The path from the top of the drive, so it still works if the drive appears under another name.
    static func pathOnVolume(_ url: URL) -> String {
        let values = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.volumeURLKey])
        guard let top = values?.volume?.path, top != "/" else { return url.path }
        if url.path == top { return "" }
        return url.path.hasPrefix(top + "/") ? String(url.path.dropFirst(top.count + 1)) : url.path
    }

    /// Where a location is now, or nil if its drive isn't connected.
    static func find(_ location: Location) -> URL? {
        let usual = URL(fileURLWithPath: location.path)
        if FileManager.default.fileExists(atPath: usual.path), id(of: usual) == location.volumeID { return usual }
        guard let wanted = location.volumeID, !location.pathOnVolume.hasPrefix("/") else { return nil }
        let mounted = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? []
        for top in mounted where id(of: top) == wanted {
            let url = location.pathOnVolume.isEmpty ? top : top.appendingPathComponent(location.pathOnVolume)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }
}
