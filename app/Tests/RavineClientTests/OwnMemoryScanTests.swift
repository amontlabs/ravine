import Darwin
import Foundation
import RavineTestSupport
import Testing

/// A fresh anonymous writable region of `pages` pages, given back when the test ends.
private final class Region {
    let base: UInt
    let size: Int

    init(pages: Int) {
        size = pages * Int(getpagesize())
        var a: vm_address_t = 0
        let kr = vm_allocate(mach_task_self_, &a, vm_size_t(size), VM_FLAGS_ANYWHERE)
        precondition(kr == KERN_SUCCESS, "vm_allocate failed")
        base = UInt(a)
    }

    deinit { vm_deallocate(mach_task_self_, vm_address_t(base), vm_size_t(size)) }

    /// Where the kernel's region holding this one starts; neighbouring regions with the same
    /// attributes can be merged into one, so it can be below `base`.
    var regionStart: UInt {
        var address = mach_vm_address_t(base)
        var length: mach_vm_size_t = 0
        var info = vm_region_basic_info_data_64_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_region_basic_info_data_64_t>.size / MemoryLayout<Int32>.size)
        var object: mach_port_t = 0
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: Int32.self, capacity: Int(count)) {
                mach_vm_region(mach_task_self_, &address, &length, VM_REGION_BASIC_INFO_64, $0, &count, &object)
            }
        }
        precondition(kr == KERN_SUCCESS, "mach_vm_region failed")
        return UInt(address)
    }

    /// Writes the secret's value at `offset`, straight from its masked form.
    func plant(_ secret: MaskedSecret, at offset: Int) {
        let p = UnsafeMutableRawPointer(bitPattern: base + UInt(offset))!
        for i in 0..<secret.masked.count { p.storeBytes(of: secret.masked[i] ^ secret.mask[i], toByteOffset: i, as: UInt8.self) }
    }

    func wipe(at offset: Int, count: Int) {
        memset_s(UnsafeMutableRawPointer(bitPattern: base + UInt(offset))!, count, 0, count)
    }
}

/// The search of the process's own memory, which `noCopyOfASecretIsLeftInTheProcess` and the end
/// to end secret scan rely on to find a value where it is and to leave none behind.
@Suite(.disabled(if: underASanitizer, "a sanitizer's shadow memory makes the search too slow"))
struct OwnMemoryScanTests {
    @Test func aPlantedCopyIsFoundOnce() {
        let region = Region(pages: 4)
        let secret = MaskedSecret(count: 48)
        region.plant(secret, at: 100)
        defer { region.wipe(at: 100, count: 48) }
        #expect(secret.copies() == 1)
    }

    /// A copy that starts at the end of one piece and the start of the next, or across two, is
    /// counted once, wherever it lies around the boundary.
    @Test func aCopyAroundAPieceBoundaryIsCountedOnce() {
        let page = Int(getpagesize())
        let boundary = 64 * page
        let region = Region(pages: 68)
        let secret = MaskedSecret(count: 48)
        // The pieces of the region's own kernel region are `chunk` bytes from where it starts.
        let chunk = Int(region.base - region.regionStart) + boundary
        let regionLo = region.base
        let regionHi = region.base + UInt(region.size)
        let scratch = UnsafeMutableRawBufferPointer.allocate(byteCount: chunk + secret.masked.count, alignment: 16)
        defer { scratch.deallocate() }
        memset(scratch.baseAddress!, 0, scratch.count)
        for delta in [-49, -48, -30, -1, 0, 1] {
            let offset = boundary + delta
            region.plant(secret, at: offset)
            defer { region.wipe(at: offset, count: 48) }
            let n = secret.needle()
            defer {
                memset_s(n.baseAddress!, n.count, 0, n.count)
                n.deallocate()
            }
            // Read `region`'s pieces through `readOwnMemory` and treat unrelated regions as zeroed
            // so the boundary loop exercises the real piece/overlap logic without re-reading the
            // entire process heap six times.
            var dirty = false
            let reading: OwnMemoryReader = { address, count, destination in
                if address < regionHi && address + UInt(count) > regionLo {
                    dirty = true
                    return readOwnMemory(address, count, destination)
                }
                if dirty {
                    memset(scratch.baseAddress!, 0, scratch.count)
                    dirty = false
                }
                return true
            }
            let found = copiesInOwnMemory(
                of: UnsafeRawBufferPointer(n), excluding: [UnsafeRawBufferPointer(n)],
                chunk: chunk, scratch: scratch, read: reading)
            #expect(found == 1, "a copy \(delta) bytes from a piece boundary was counted \(found) times")
        }
    }

    /// The buffer the pieces are read into holds a copy of every page read, the secret's included:
    /// the search wipes it before it returns.
    @Test func theScratchBufferIsWipedWhenTheSearchReturns() {
        let secret = MaskedSecret(count: 48)
        let n = secret.needle()
        defer {
            memset_s(n.baseAddress!, n.count, 0, n.count)
            n.deallocate()
        }
        let chunk = 1 << 20
        let scratch = UnsafeMutableRawBufferPointer.allocate(byteCount: chunk + n.count, alignment: 16)
        defer { scratch.deallocate() }
        memset(scratch.baseAddress!, 0, scratch.count)
        // Every read hands back a page that holds the secret, as the last read of a search can.
        let reading: OwnMemoryReader = { _, count, destination in
            if count >= n.count { memcpy(destination, n.baseAddress!, n.count) }
            return true
        }
        _ = copiesInOwnMemory(
            of: UnsafeRawBufferPointer(n), excluding: [UnsafeRawBufferPointer(n)], chunk: chunk, scratch: scratch, read: reading)
        let left = memmem(scratch.baseAddress!, scratch.count, n.baseAddress!, n.count)
        #expect(left == nil, "the scratch buffer still holds the value")
    }

    /// A page another thread unmapped between the walk and the read must not hide the readable
    /// pages of the same region: a piece that cannot be read whole is read page by page.
    @Test func anUnreadablePageDoesNotHideTheReadablePagesAroundIt() {
        let page = Int(getpagesize())
        let region = Region(pages: 8)
        let secret = MaskedSecret(count: 48)
        let bad = region.base + UInt(2 * page)
        // One copy inside a page, one across two pages.
        let offsets = [5 * page + 100, 4 * page - 20]
        for o in offsets { region.plant(secret, at: o) }
        defer { for o in offsets { region.wipe(at: o, count: 48) } }
        let n = secret.needle()
        defer {
            memset_s(n.baseAddress!, n.count, 0, n.count)
            n.deallocate()
        }
        let chunk = 1 << 20
        let scratch = UnsafeMutableRawBufferPointer.allocate(byteCount: chunk + n.count, alignment: 16)
        defer { scratch.deallocate() }
        memset(scratch.baseAddress!, 0, scratch.count)
        let regionLo = region.base
        let regionHi = region.base + UInt(region.size)
        var dirty = false
        let reading: OwnMemoryReader = { address, count, destination in
            if address < bad + UInt(page), address + UInt(count) > bad { return false }
            if address < regionHi && address + UInt(count) > regionLo {
                dirty = true
                return readOwnMemory(address, count, destination)
            }
            if dirty {
                memset(scratch.baseAddress!, 0, scratch.count)
                dirty = false
            }
            return true
        }
        let found = copiesInOwnMemory(
            of: UnsafeRawBufferPointer(n), excluding: [UnsafeRawBufferPointer(n)],
            chunk: chunk, scratch: scratch, read: reading)
        #expect(found == 2, "found \(found) of the 2 copies in the readable pages")
    }

    /// Parallel searches in the same process each read every writable page into a scratch buffer.
    /// Running them side by side must never let one search count copies sitting in another's scratch.
    @Test func concurrentSearchesNeverCountEachOthersScratchBuffers() async {
        // Each task plants its own distinct random secret so no two tasks share a needle;
        // any count above 1 can only come from another search's scratch buffer copying it.
        let counts = await withTaskGroup(of: [Int].self) { group in
            for _ in 0..<4 {
                group.addTask {
                    let region = Region(pages: 4)
                    let secret = MaskedSecret(count: 48)
                    region.plant(secret, at: 100)
                    defer { region.wipe(at: 100, count: 48) }
                    return [secret.copies()]
                }
            }
            var all: [Int] = []
            for await batch in group { all.append(contentsOf: batch) }
            return all
        }
        #expect(counts.allSatisfy { $0 == 1 }, "concurrent searches saw extra copies in sibling scratch buffers: \(counts)")
    }
}
