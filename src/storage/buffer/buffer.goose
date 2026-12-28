// LlamaDB Storage — Buffer Pool Manager with Clock Eviction Policy
// Fixed flat frame storage: zero heap allocations, cache-friendly layout.
namespace buffer;

let MAX_FRAMES: i64 = 64;

struct FrameMeta {
    page_id: u64,
    pin_count: i32,
    dirty: bool,
    ref_bit: bool,
    valid: bool,
}

struct BufferPool {
    meta: FrameMeta[64],
    // Direct-mapped O(1) page_id -> frame_idx hint cache (verified against meta).
    page_map: i32[128],
    // Flat contiguous byte slab: MAX_FRAMES * PAGE_SIZE (512 KB)
    data: u8[524288],
    clock_hand: i64,
}

fn create() -> BufferPool {
    var bp = BufferPool {
        meta: [FrameMeta { page_id: 0, pin_count: 0, dirty: false, ref_bit: false, valid: false }; 64],
        page_map: [-1; 128],
        data: [0; 524288],
        clock_hand: 0,
    };
    return bp;
}

fn map_slot(page_id: u64) -> i64 {
    return ((page_id ^ (page_id >> 4)) & 127) as i64;
}

fn frame_slice(bp: BufferPool&, frame_idx: i64) -> u8[:] {
    let start = frame_idx * page::PAGE_SIZE;
    return bp.data[start..start + page::PAGE_SIZE];
}

fn find_frame(bp: BufferPool&, page_id: u64) -> i64 {
    let h = map_slot(page_id);
    let hint = bp.page_map[h] as i64;
    if hint >= 0 && hint < MAX_FRAMES && bp.meta[hint].valid && bp.meta[hint].page_id == page_id {
        return hint;
    }
    for i in MAX_FRAMES {
        if bp.meta[i].valid && bp.meta[i].page_id == page_id {
            bp.page_map[h] = i as i32;
            return i;
        }
    }
    return -1;
}

fn flush_frame(bp: BufferPool&, dm: disk::DiskManager&, frame_idx: i64) -> bool {
    if !bp.meta[frame_idx].valid || !bp.meta[frame_idx].dirty {
        return true;
    }
    let start = frame_idx * page::PAGE_SIZE;
    page::seal_checksum(bp.data[start..start + page::PAGE_SIZE]);
    if !disk::write_page(dm, bp.meta[frame_idx].page_id, bp.data[start..start + page::PAGE_SIZE]) {
        return false;
    }
    bp.meta[frame_idx].dirty = false;
    return true;
}

// Finds a free frame or evicts an unpinned frame using Clock algorithm.
fn pick_victim(bp: BufferPool&, dm: disk::DiskManager&) -> i64, bool {
    for i in MAX_FRAMES {
        if !bp.meta[i].valid {
            return i, true;
        }
    }
    for _ in MAX_FRAMES * 2 {
        let idx = bp.clock_hand;
        bp.clock_hand = (bp.clock_hand + 1) % MAX_FRAMES;
        if bp.meta[idx].pin_count == 0 {
            if bp.meta[idx].ref_bit {
                bp.meta[idx].ref_bit = false;
            } else {
                if !flush_frame(bp, dm, idx) {
                    return -1, false;
                }
                bp.meta[idx].valid = false;
                return idx, true;
            }
        }
    }
    return -1, false; // all frames pinned
}

// Fetches a page into the buffer pool and pins it. Returns frame index.
fn fetch_page(bp: BufferPool&, dm: disk::DiskManager&, page_id: u64) -> i64, bool {
    let hit = find_frame(bp, page_id);
    if hit >= 0 {
        bp.meta[hit].pin_count = bp.meta[hit].pin_count + 1;
        bp.meta[hit].ref_bit = true;
        return hit, true;
    }
    let victim, ok = pick_victim(bp, dm);
    if !ok { return -1, false; }
    let start = victim * page::PAGE_SIZE;
    if !disk::read_page(dm, page_id, bp.data[start..start + page::PAGE_SIZE]) {
        return -1, false;
    }
    if !page::verify_checksum(bp.data[start..start + page::PAGE_SIZE]) {
        return -1, false;
    }
    bp.meta[victim] = FrameMeta {
        page_id: page_id,
        pin_count: 1,
        dirty: false,
        ref_bit: true,
        valid: true,
    };
    bp.page_map[map_slot(page_id)] = victim as i32;
    return victim, true;
}

// Allocates a new disk page, initializes it as a slotted page, pins it in memory.
fn new_page(bp: BufferPool&, dm: disk::DiskManager&, page_type: u16) -> i64, u64, bool {
    let victim, ok = pick_victim(bp, dm);
    if !ok { return -1, 0, false; }
    let pid, alloc_ok = disk::allocate_page(dm);
    if !alloc_ok { return -1, 0, false; }
    let start = victim * page::PAGE_SIZE;
    page::init(bp.data[start..start + page::PAGE_SIZE], pid, page_type);
    // Defer writing until flush/eviction so newly allocated pages are written once.
    bp.meta[victim] = FrameMeta {
        page_id: pid,
        pin_count: 1,
        dirty: true,
        ref_bit: true,
        valid: true,
    };
    bp.page_map[map_slot(pid)] = victim as i32;
    return victim, pid, true;
}

fn unpin_page(bp: BufferPool&, frame_idx: i64, is_dirty: bool) {
    if frame_idx < 0 || frame_idx >= MAX_FRAMES { return; }
    if !bp.meta[frame_idx].valid { return; }
    if is_dirty { bp.meta[frame_idx].dirty = true; }
    if bp.meta[frame_idx].pin_count > 0 {
        bp.meta[frame_idx].pin_count = bp.meta[frame_idx].pin_count - 1;
    }
}

fn flush_all(bp: BufferPool&, dm: disk::DiskManager&) -> bool {
    for i in MAX_FRAMES {
        if !flush_frame(bp, dm, i) {
            return false;
        }
    }
    return disk::sync(dm);
}
