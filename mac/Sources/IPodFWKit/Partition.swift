import CryptoKit
import Foundation

// Swift port of src/ipodfw/partition.py: the iPod firmware partition
// ("]ih[" directory, 40-byte entries, plain byte-sum checksums).

/// An error that iPodFirm can explain. The alert shows `message`. The log and a fault report also
/// show the source location, the steps in `context` and the `cause` (AppLog.describe).
public struct FirmwareError: LocalizedError, Equatable, LocatedError {
    public let message: String
    public var code: String?
    /// The source location of the throw. The default values record it with no change at the call site.
    public let file: String
    public let line: Int
    public let function: String
    /// What the callers did, the innermost step first. Add a step with `adding(_:)`.
    public var context: [String] = []
    /// The full description of the error that caused this error, if there is one.
    public var cause: String?

    public init(_ message: String, code: String? = nil, cause: Error? = nil,
                file: String = #fileID, line: Int = #line, function: String = #function) {
        self.message = message
        self.code = code
        self.cause = cause.map(AppLog.describe)
        self.file = file
        self.line = line
        self.function = function
    }

    public var errorDescription: String? { message }

    /// The same error with one more step, for example "apply patch shuffle-fixes 1.2".
    public func adding(_ step: String) -> FirmwareError {
        var e = self
        e.context.append(step)
        return e
    }

    /// Two errors are equal if they have the same message and code. The location is not important.
    public static func == (a: FirmwareError, b: FirmwareError) -> Bool { a.message == b.message && a.code == b.code }
}

extension Error {
    /// This error as a FirmwareError with one more step. Another error becomes the cause of a new
    /// FirmwareError with the same message.
    public func adding(_ step: String, file: String = #fileID, line: Int = #line, function: String = #function) -> FirmwareError {
        if let fe = self as? FirmwareError { return fe.adding(step) }
        return FirmwareError(localizedDescription, cause: self, file: file, line: line, function: function).adding(step)
    }
}

@inline(__always) func le32(_ d: [UInt8], _ o: Int) -> UInt32 {
    UInt32(d[o]) | UInt32(d[o + 1]) << 8 | UInt32(d[o + 2]) << 16 | UInt32(d[o + 3]) << 24
}

@inline(__always) func le16(_ d: [UInt8], _ o: Int) -> UInt16 {
    UInt16(d[o]) | UInt16(d[o + 1]) << 8
}

@inline(__always) func be32(_ d: [UInt8], _ o: Int) -> UInt32 {
    UInt32(d[o]) << 24 | UInt32(d[o + 1]) << 16 | UInt32(d[o + 2]) << 8 | UInt32(d[o + 3])
}

@inline(__always) func put32(_ d: inout [UInt8], _ o: Int, _ v: UInt32) {
    d[o] = UInt8(v & 0xFF); d[o + 1] = UInt8(v >> 8 & 0xFF)
    d[o + 2] = UInt8(v >> 16 & 0xFF); d[o + 3] = UInt8(v >> 24 & 0xFF)
}

public func byteSum<C: Collection>(_ bytes: C) -> UInt32 where C.Element == UInt8 {
    var s: UInt32 = 0
    for b in bytes { s &+= UInt32(b) }
    return s
}

let stopSignPrefix: [UInt8] = Array("{{~~  /-----\\   ".utf8)
let imageNames: [String: String] = ["soso": "osos", "crsr": "rsrc", "dpua": "aupd", "kbso": "osbk", "ebih": "hibe"]
let models: [UInt32: String] = [
    0x01: "1st/2nd Generation", 0x02: "3rd Generation", 0x40: "Mini 1G", 0x50: "4th Generation",
    0x60: "Photo/Color", 0x70: "Mini 2G", 0xC0: "Nano 1G", 0xB0: "Video (5G/5.5G)",
]

public struct ImageEntry: Identifiable, Equatable {
    public var index: Int
    public var dev: [UInt8]
    public var type: [UInt8]
    public var id: UInt32
    public var devOffset: UInt32
    public var length: UInt32
    public var addr: UInt32
    public var entryOffset: UInt32
    public var chksum: UInt32
    public var vers: UInt32
    public var loadAddr: UInt32

    public var name: String {
        let raw = String(decoding: type, as: UTF8.self)
        return imageNames[raw] ?? String(raw.reversed())
    }

    var packed: [UInt8] {
        var out = dev + type + [UInt8](repeating: 0, count: 32)
        for (n, v) in [id, devOffset, length, addr, entryOffset, chksum, vers, loadAddr].enumerated() {
            put32(&out, 8 + 4 * n, v)
        }
        return out
    }
}

public final class FirmwarePartition {
    public private(set) var data: [UInt8]
    public let formatVersion: UInt16
    public let dirOffset: Int
    public private(set) var entries: [ImageEntry]
    public let imageBase: Int

    public convenience init(contentsOf url: URL) throws {
        try self.init(data: [UInt8](Data(contentsOf: url)))
    }

    public init(data: [UInt8]) throws {
        let (dirOffset, entries) = try Self.readDirectory(data)
        self.data = data
        formatVersion = le16(data, 0x10A)
        self.dirOffset = dirOffset
        self.entries = entries
        guard let osos = entries.first(where: { $0.name == "osos" }) else {
            if let header = Self.samsungImageHeader(in: data) { throw Self.samsungError(header, code: nil) }
            throw FirmwareError("No osos image in the firmware directory.")
        }
        var base: Int?
        for candidate in [2048, 512, 1024, 4096, 0] {
            let start = candidate + Int(osos.devOffset)
            if start + Int(osos.length) <= data.count,
               byteSum(data[start..<start + Int(osos.length)]) == osos.chksum {
                base = candidate
                break
            }
        }
        guard let base else {
            throw FirmwareError("The osos checksum does not verify; the file is corrupt or truncated.")
        }
        imageBase = base
    }

    /// The STOP banner and the image directory. The images are not examined.
    static func readDirectory(_ data: [UInt8]) throws -> (dirOffset: Int, entries: [ImageEntry]) {
        guard data.count > 0x200, Array(data[0..<stopSignPrefix.count]) == stopSignPrefix else {
            throw FirmwareError("Missing Apple STOP banner: this is not an iPod firmware partition.")
        }
        guard Array(data[0x100..<0x104]) == Array("]ih[".utf8) else {
            throw FirmwareError("Bad firmware directory magic (expected ']ih[').")
        }
        let dirOffset = Int(le32(data, 0x104)) + 0x200
        var entries: [ImageEntry] = []
        var p = dirOffset
        let tags = [Array("!ATA".utf8), Array("DNAN".utf8)]
        while p + 40 <= data.count, tags.contains(Array(data[p..<p + 4])), entries.count < 10 {
            entries.append(ImageEntry(
                index: entries.count, dev: Array(data[p..<p + 4]), type: Array(data[p + 4..<p + 8]),
                id: le32(data, p + 8), devOffset: le32(data, p + 12), length: le32(data, p + 16),
                addr: le32(data, p + 20), entryOffset: le32(data, p + 24), chksum: le32(data, p + 28),
                vers: le32(data, p + 32), loadAddr: le32(data, p + 36)))
            p += 40
        }
        return (dirOffset, entries)
    }

    /// The model code of the iPod Video (5G and 5.5G). iPodFirm supports only the 5.5G. Refer to `IPodDisk.generation`.
    public static let videoModelCode: UInt32 = 0xB0

    /// The model code in the osos directory entry, also if an image checksum is incorrect.
    /// The value is nil if the directory cannot be read.
    public static func modelCode(in data: [UInt8]) -> UInt32? {
        guard let osos = try? readDirectory(data).entries.first(where: { $0.name == "osos" }) else { return nil }
        return osos.vers >> 8
    }

    /// The firmware of an iPod with a Samsung CPU: the iPod classic and the iPod nano 3G and later.
    /// These iPods use 4096-byte sectors, thus the directory is at the value at 0x104 + 0x1000, not
    /// + 0x200. Their osos starts with an "87xx" image header (for example "8702"). The body is
    /// encrypted and signed, so iPodFirm cannot change it. Refer to re/ipod-classic-6g.md.
    /// The result is the header tag, "unknown" if the header is not readable, or nil for other firmware.
    public static func samsungImageHeader(in data: [UInt8]) -> String? {
        guard data.count > 0x200, Array(data[0..<stopSignPrefix.count]) == stopSignPrefix,
              Array(data[0x100..<0x104]) == Array("]ih[".utf8) else { return nil }
        // A directory at the iPod Video position means a PortalPlayer firmware.
        if let video = try? readDirectory(data), !video.entries.isEmpty { return nil }
        let tags = [Array("!ATA".utf8), Array("DNAN".utf8)]
        var p = Int(le32(data, 0x104)) + 0x1000
        for _ in 0..<10 {
            guard p + 40 <= data.count, tags.contains(Array(data[p..<p + 4])) else { return nil }
            if Array(data[p + 4..<p + 8]) == Array("soso".utf8) {
                let at = Int(le32(data, p + 12))       // the image header is at devOffset
                guard at + 4 <= data.count else { return "unknown" }
                let tag = Array(data[at..<at + 4])
                let isTag = tag[0] == UInt8(ascii: "8") && tag[1] == UInt8(ascii: "7") && tag[2...].allSatisfy { (0x30...0x39).contains($0) }
                return isTag ? String(decoding: tag, as: UTF8.self) : "unknown"
            }
            p += 40
        }
        return nil
    }

    static func samsungError(_ header: String, code: String?) -> FirmwareError {
        FirmwareError("This firmware is for an iPod classic or an iPod nano 3G or later (Samsung CPU, image header \"\(header)\"). "
                      + "Its firmware is encrypted and signed. iPodFirm cannot change it. iPodFirm supports only the iPod Video 5.5G.",
                      code: code)
    }

    public var modelCode: UInt32 { ((try? entry("osos").vers) ?? 0) >> 8 }

    public var isVideo: Bool { modelCode == Self.videoModelCode }

    public var model: String {
        let v = (try? entry("osos").vers) ?? 0
        return models[v >> 8] ?? String(format: "unknown (0x%x)", v)
    }

    public func entry(_ name: String) throws -> ImageEntry {
        guard let e = entries.first(where: { $0.name == name }) else { throw FirmwareError("No \(name) image.") }
        return e
    }

    public func has(_ name: String) -> Bool { entries.contains { $0.name == name } }

    public func imageRange(_ name: String) throws -> Range<Int> {
        let e = try entry(name)
        let start = imageBase + Int(e.devOffset)
        return start..<start + Int(e.length)
    }

    public func image(_ name: String) throws -> [UInt8] { Array(data[try imageRange(name)]) }

    public func checksumOK(_ name: String) -> Bool {
        guard let e = try? entry(name), let r = try? imageRange(name), r.upperBound <= data.count else { return false }
        return byteSum(data[r]) == e.chksum
    }

    /// Length of Apple's own code in osos (an appended Rockbox bootloader is excluded).
    public var appleOSLength: Int {
        guard let e = try? entry("osos") else { return 0 }
        return Int(e.entryOffset != 0 ? e.entryOffset : e.length)
    }

    /// True if osos has a boot loader that is not from Apple. Rockbox `ipodpatcher` puts its boot
    /// loader after the Apple code and sets the entryOffset of osos to it. Rockbox uses the same
    /// test to find its boot loader. Apple osos has entryOffset 0, and iPodFirm never changes it.
    public var hasAddedBootLoader: Bool {
        guard let e = try? entry("osos") else { return false }
        return e.entryOffset != 0
    }

    /// True if the added boot loader contains the text "rockbox" (for example the path of its
    /// program, `/.rockbox/rockbox.ipod`).
    public var addedBootLoaderIsRockbox: Bool {
        guard hasAddedBootLoader, let e = try? entry("osos"), let r = try? imageRange("osos"),
              r.upperBound <= data.count, Int(e.entryOffset) < r.count else { return false }
        let loader = Data(data[(r.lowerBound + Int(e.entryOffset))..<r.upperBound])
        return ["rockbox", "Rockbox", "ROCKBOX"].contains { loader.range(of: Data($0.utf8)) != nil }
    }

    /// The directory of the partition, for a report: positions, versions and hashes, and no image data.
    /// `hibe` has no hash, because it holds the RAM of the iPod.
    public var layoutDescription: String {
        func hex(_ v: Int) -> String { "0x" + String(v, radix: 16) }
        let lines = entries.map { e -> String in
            var line = "\(e.name) dev \(hex(Int(e.devOffset))) length \(hex(Int(e.length))) vers \(hex(Int(e.vers)))"
            guard let r = try? imageRange(e.name), r.upperBound <= data.count else { return line + " outside the partition" }
            guard e.name != "hibe" else { return line }
            line += " checksum \(checksumOK(e.name) ? "ok" : "wrong") sha256 "
            return line + SHA256.hash(data: data[r]).map { String(format: "%02x", $0) }.joined()
        }
        return (["Partition \(hex(data.count)) bytes, image base \(hex(imageBase)), directory \(hex(dirOffset))"] + lines).joined(separator: "\n")
    }

    /// The areas after `start` as devOffset ranges, in steps of 0x800. `data` is true if an area holds a byte
    /// that is not zero. The result has positions only, and no content.
    func areas(start: Int = 0) -> [(range: Range<Int>, data: Bool)] {
        let align = Self.imageAlign
        var result: [(range: Range<Int>, data: Bool)] = []
        var at = (start + align - 1) / align * align
        while imageBase + at + align <= data.count {
            let full = data[imageBase + at..<imageBase + at + align].contains { $0 != 0 }
            if let last = result.last, last.data == full {
                result[result.count - 1].range = last.range.lowerBound..<at + align
            } else {
                result.append((at..<at + align, full))
            }
            at += align
        }
        return result
    }

    /// The length of the largest all-zero area at or after `start`.
    func largestEmptyArea(start: Int) -> Int {
        areas(start: start).filter { !$0.data }.map(\.range.count).max() ?? 0
    }

    /// The map of the partition for a report: where data is and where zeros are, as devOffset values.
    public var dataMap: String {
        let maxRanges = 64
        let all = areas()
        var lines = all.prefix(maxRanges).map { "\($0.data ? "data" : "zero") 0x\(String($0.range.lowerBound, radix: 16))-0x\(String($0.range.upperBound, radix: 16))" }
        if all.count > maxRanges { lines.append("and \(all.count - maxRanges) more") }
        return lines.joined(separator: "\n")
    }

    /// Images start at a multiple of 2048 bytes, as in Apple's files.
    static let imageAlign = 0x800

    /// The length of the 64 MB hibernation area after the last image, as on a real iPod:
    /// 0x1000 bytes of boot page, then the 0x800-byte dump header, then the RAM.
    static let hibernationArea64MB = 0x1000 + 0x4000800
    /// The same area on an iPod with 32 MB of RAM.
    static let hibernationArea32MB = 0x1000 + 0x2000800

    /// Move rsrc if an osos of `ososLength` bytes does not fit before it.
    ///
    /// An iPod partition has free space after its last image: rsrc goes into the first empty
    /// area there, and aupd and hibe stay where they are. If there is no empty area, rsrc goes
    /// to the end of the partition (`endOfPartition`). A firmware file has no free space:
    /// rsrc and the images after it move forward together and the file becomes longer. The
    /// content of the images does not change. The OS finds each image through the directory.
    ///
    /// `rsrcLength` is the length of the rsrc that replaces the current rsrc, if there is one.
    /// The area must hold the current rsrc and the new rsrc.
    public func makeRoom(ososLength: Int, rsrcLength: Int = 0) throws {
        let align = Self.imageAlign
        let osos = try entry("osos")
        let need = Int(osos.devOffset) + ososLength
        let later = entries.filter { $0.devOffset > osos.devOffset }.sorted { $0.devOffset < $1.devOffset }
        guard let first = later.first, Int(first.devOffset) < need else { return }
        guard first.name == "rsrc" else { throw FirmwareError("The image after osos is \(first.name); only rsrc can move.") }
        var rsrc = first
        let rsrcData = try image("rsrc")
        let lastEnd = (entries.map { Int($0.devOffset) + Int($0.length) }.max()! + align - 1) / align * align
        let length = max(Int(rsrc.length), rsrcLength)
        if imageBase + lastEnd + length <= data.count {
            // an iPod partition: put rsrc into the first empty area after the last image.
            // A restore can leave old data (a stale hibernation dump) in that area, so the
            // area right after the last image is not always empty.
            let empty = findEmptyArea(start: lastEnd, length: length)
            if empty == nil {
                AppLog.step("Make room: rsrc needs 0x\(String(length, radix: 16)) bytes, the last image ends at 0x\(String(lastEnd, radix: 16)), "
                            + "the largest empty area is 0x\(String(largestEmptyArea(start: lastEnd), radix: 16)) bytes\n\(dataMap)")
            }
            guard let at = empty ?? endOfPartition(lastEnd: lastEnd, length: length) else {
                throw FirmwareError("The firmware partition has no empty area for rsrc.")
            }
            AppLog.step("Make room: move rsrc to 0x\(String(at, radix: 16))")
            let start = imageBase + at
            data.replaceSubrange(start..<start + Int(rsrc.length), with: rsrcData)
            rsrc.devOffset = UInt32(at)
            writeEntry(rsrc)
            return
        }
        guard !has("hibe") else { throw FirmwareError("There is no space for rsrc after the last image, and hibe cannot move.") }
        guard data[(imageBase + lastEnd)...].allSatisfy({ $0 == 0 }) else {
            throw FirmwareError("The file has data after its last image; the images cannot move.")
        }
        // a firmware file: move rsrc and the images after it forward
        let delta = (need - Int(rsrc.devOffset) + align - 1) / align * align
        let moving = try later.map { ($0, try image($0.name)) }
        let size = imageBase + lastEnd + delta
        if data.count < size { data += [UInt8](repeating: 0, count: size - data.count) }
        for (e, _) in moving {
            let start = imageBase + Int(e.devOffset)
            data.replaceSubrange(start..<start + Int(e.length), with: [UInt8](repeating: 0, count: Int(e.length)))
        }
        for (e, img) in moving {
            var e = e
            e.devOffset += UInt32(delta)
            let start = imageBase + Int(e.devOffset)
            data.replaceSubrange(start..<start + img.count, with: img)
            writeEntry(e)
        }
    }

    /// The last 0x800-aligned position of `length` bytes in the partition, for a partition with no
    /// empty area. Old data fills the free space of some iPods, for example an iPod with a used
    /// memory card, because a restore does not erase that space. No directory entry points to
    /// that data, and a flash first makes a backup of the full partition.
    ///
    /// The result stays out of the hibernation area of an iPod with no `hibe` entry: that area can
    /// hold a stale dump, and the app does not write it. The area is the largest one that fits in
    /// the partition, because the app cannot get the RAM size of the iPod. The result is nil if the
    /// position is in that area.
    func endOfPartition(lastEnd: Int, length: Int) -> Int? {
        let align = Self.imageAlign
        let at = (data.count - imageBase - length) / align * align
        var reserved = 0
        if !has("hibe") {
            let area = [Self.hibernationArea64MB, Self.hibernationArea32MB].first { imageBase + lastEnd + $0 <= data.count }
            reserved = area ?? data.count
        }
        return at >= lastEnd + reserved ? at : nil
    }

    /// The offset of the first 0x800-aligned all-zero area of `length` bytes at or after `start`.
    ///
    /// A restore can leave old data in the partition (a stale hibernation dump after the last
    /// image). The area right after the last image is therefore not always empty. The scan
    /// never writes into data: it returns only an all-zero area.
    func findEmptyArea(start: Int, length: Int) -> Int? {
        let align = Self.imageAlign
        let limit = data.count - imageBase - length
        var at = (start + align - 1) / align * align
        while at <= limit {
            if let nz = firstNonzero(imageBase + at, imageBase + at + length) {
                // move past the first byte that is not zero, then align again
                at = (at + nz + 1 + align - 1) / align * align
            } else {
                return at
            }
        }
        return nil
    }

    /// Where the first byte that is not zero sits in [lo, hi); nil when all bytes are zero.
    /// The value is an offset from `lo`. The probe starts at the left edge: in a partition
    /// with old data, most candidate areas start on that data.
    private func firstNonzero(_ lo: Int, _ hi: Int) -> Int? {
        let first = min(lo + 0x800, hi)
        let leftSlice = data[lo..<first]
        if let i = leftSlice.firstIndex(where: { $0 != 0 }) {
            return i - lo
        }
        var p = first
        while p < hi {
            let step = min(hi - p, 0x100000)
            if !data[p..<p + step].contains(where: { $0 != 0 }) {
                p += step
                continue
            }
            while p < hi {                          // a byte that is not zero is in this step
                let q = min(p + 0x800, hi)
                if let i = data[p..<q].firstIndex(where: { $0 != 0 }) {
                    return i - lo
                }
                p = q
            }
        }
        return nil
    }

    func writeEntry(_ e: ImageEntry) {
        entries[e.index] = e
        let at = dirOffset + e.index * 40
        data.replaceSubrange(at..<at + 40, with: e.packed)
    }

    /// Replace an image in place, updating len and checksum. aupd is always refused.
    public func replaceImage(_ name: String, with new: [UInt8]) throws {
        guard name != "aupd" else { throw FirmwareError("Refusing to modify aupd: it reflashes the NOR boot flash.") }
        var e = try entry(name)
        let start = imageBase + Int(e.devOffset)
        let following = entries.map { Int($0.devOffset) }.filter { $0 > Int(e.devOffset) }
        let end = following.min() ?? (data.count - imageBase)
        let room = end - Int(e.devOffset)
        guard new.count <= room else {
            throw FirmwareError("New \(name) (\(new.count) bytes) does not fit in the \(room) bytes available.")
        }
        let oldEnd = start + Int(e.length)
        data.replaceSubrange(start..<start + new.count, with: new)
        if start + new.count < oldEnd {
            data.replaceSubrange(start + new.count..<oldEnd, with: [UInt8](repeating: 0, count: oldEnd - start - new.count))
        }
        e.length = UInt32(new.count)
        e.chksum = byteSum(new)
        writeEntry(e)
    }
}
