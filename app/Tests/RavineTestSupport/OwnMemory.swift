import Darwin
import Foundation

/// Serialises `copiesInOwnMemory` across every test suite in the process so one search never
/// reads a copy sitting inside another concurrent search's scratch buffer before it is wiped.
private let ownMemoryScanLock = NSLock()

// ---------------------------------------------------------------------------------------------
// The process's own memory, searched for a secret's bytes
// ---------------------------------------------------------------------------------------------

/// Reads `count` bytes of this process's memory at `address` into `destination`; false when any
/// page of them cannot be read.
public typealias OwnMemoryReader = (_ address: UInt, _ count: Int, _ destination: UnsafeMutableRawPointer) -> Bool

/// The read the search uses: the kernel's, which fails instead of faulting on an unmapped page.
public func readOwnMemory(_ address: UInt, _ count: Int, _ destination: UnsafeMutableRawPointer) -> Bool {
    var got: mach_vm_size_t = 0
    let rr = mach_vm_read_overwrite(
        mach_task_self_, mach_vm_address_t(address), mach_vm_size_t(count),
        mach_vm_address_t(UInt(bitPattern: destination)), &got)
    return rr == KERN_SUCCESS && got == mach_vm_size_t(count)
}

/// Counts the places in this process's writable memory that hold `needle`, apart from
/// `excluding`. A secret can be left only in writable memory: the heap, a stack, a buffer.
///
/// Each region is read in pieces of `chunk` bytes, plus the `needle.count - 1` bytes after a piece
/// so that a copy across two pieces is seen; a copy is counted by the piece it starts in.
/// Another thread can unmap or protect a page of a region after the walk saw it: when a piece
/// cannot be read as a whole, it is read page by page, so that one lost page does not hide the
/// readable pages around it.
///
/// `scratch` is the buffer the pieces are read into, at least `chunk + needle.count - 1` bytes;
/// the search leaves it out and wipes it before it returns, because it holds a copy of every
/// writable page it read, the secret's included. Without one, the search allocates, wipes and
/// frees its own.
public func copiesInOwnMemory(
    of needle: UnsafeRawBufferPointer,
    excluding: [UnsafeRawBufferPointer],
    chunk: Int = 1 << 20,
    scratch given: UnsafeMutableRawBufferPointer? = nil,
    read: OwnMemoryReader = { readOwnMemory($0, $1, $2) }
) -> Int {
    guard let needleBase = needle.baseAddress, needle.count > 0, chunk > 0 else { return 0 }
    return ownMemoryScanLock.withLock {
        let task = mach_task_self_
        let overlap = needle.count - 1
        let scratch = given ?? UnsafeMutableRawBufferPointer.allocate(byteCount: chunk + overlap, alignment: 16)
        precondition(scratch.count >= chunk + overlap, "the scratch buffer is smaller than a piece and its overlap")
        defer {
            memset_s(scratch.baseAddress!, scratch.count, 0, scratch.count)
            if given == nil { scratch.deallocate() }
        }
        let scratchBase = scratch.baseAddress!
        let skip = excluding + [UnsafeRawBufferPointer(scratch)]
        let pageSize = Int(getpagesize())
        func skipped(_ p: UInt) -> Bool {
            skip.contains { r in
                guard let b = r.baseAddress else { return false }
                let lo = UInt(bitPattern: b)
                return p >= lo && p < lo + UInt(r.count)
            }
        }
        /// The copies in the first `got` bytes of the scratch, read from `at`, that start before `limit`.
        func count(got: Int, at: UInt, limit: Int) -> Int {
            guard got >= needle.count else { return 0 }
            var found = 0
            var i = 0
            while i + needle.count <= got, i < limit {
                guard let hit = memmem(scratchBase + i, got - i, needleBase, needle.count) else { break }
                let start = scratchBase.distance(to: hit)
                if start >= limit { break }
                if !skipped(at + UInt(start)) { found += 1 }
                i = start + 1
            }
            return found
        }
        var address: mach_vm_address_t = 0
        var found = 0
        while true {
            var size: mach_vm_size_t = 0
            var depth: natural_t = 1024
            var info = vm_region_submap_info_data_64_t()
            var infoCount = mach_msg_type_number_t(MemoryLayout<vm_region_submap_info_data_64_t>.size / MemoryLayout<natural_t>.size)
            let kr = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: Int32.self, capacity: Int(infoCount)) {
                    mach_vm_region_recurse(task, &address, &size, &depth, $0, &infoCount)
                }
            }
            guard kr == KERN_SUCCESS else { break }
            defer { address += size }
            let prot = info.protection
            guard prot & VM_PROT_READ != 0, prot & VM_PROT_WRITE != 0, info.is_submap == 0 else { continue }
            let end = UInt(address) + UInt(size)
            var piece = UInt(address)
            while piece < end {
                let pieceLen = min(UInt(chunk), end - piece)
                let want = Int(min(pieceLen + UInt(overlap), end - piece))
                if read(piece, want, scratchBase) {
                    found += count(got: want, at: piece, limit: Int(pieceLen))
                } else {
                    // Read the piece page by page, each with the overlap into the next page when
                    // that one is readable too.
                    var page = piece
                    let pieceEnd = piece + pieceLen
                    while page < pieceEnd {
                        let pageLen = min(UInt(pageSize) - page % UInt(pageSize), pieceEnd - page)
                        let withOverlap = Int(min(pageLen + UInt(overlap), end - page))
                        if read(page, withOverlap, scratchBase) {
                            found += count(got: withOverlap, at: page, limit: Int(pageLen))
                        } else if read(page, Int(pageLen), scratchBase) {
                            found += count(got: Int(pageLen), at: page, limit: Int(pageLen))
                        }
                        page += pageLen
                    }
                }
                piece += pieceLen
            }
        }
        return found
    }
}

/// Whether this process runs under ThreadSanitizer or AddressSanitizer. Their shadow memory makes
/// a search of every writable region take far longer than a test may, so the search is skipped.
public let underASanitizer: Bool = {
    let me = UnsafeMutableRawPointer(bitPattern: -2)  // RTLD_DEFAULT
    return dlsym(me, "__tsan_init") != nil || dlsym(me, "__asan_init") != nil
}()
