// LlamaDB Index — Persistent Page-Backed B+Tree (i64 key -> RID(page_id, slot))
// Stored directly inside 8 KB pages with CRC32C checksum protection.
//
// Sub-header (after 32-byte page header):
//   32..34  key_count      (u16)
//   34..36  is_leaf        (u16: 1 = leaf, 0 = internal)
//   36..40  reserved       (u32)
//   40..48  link_page      (u64: next_leaf for leaf, first_child for internal)
//
// Leaf entries (starting at 48, 24 bytes each):
//   +0..8   key            (i64 as u64)
//   +8..16  rid_page       (u64)
//   +16..24 rid_slot       (u64)
//
// Internal entries (starting at 48, 16 bytes each):
//   +0..8   sep_key        (i64 as u64)
//   +8..16  right_child    (u64)
namespace btree;

let NODE_HDR: i64 = 32;
let OFF_KEY_COUNT: i64 = 32;
let OFF_IS_LEAF: i64 = 34;
let OFF_LINK: i64 = 40;
let OFF_ENTRIES: i64 = 48;

let LEAF_ENTRY_SIZE: i64 = 24;
let INT_ENTRY_SIZE: i64 = 16;

// High fanout sized for 8 KB pages: 48 + 301 * 24 = 7272 <= 8192 bytes.
// Keeps 500 keys in 2 leaf pages (~16 KB) instead of ~16 pages (~128 KB).
let MAX_KEYS: i64 = 300;

fn get_count(buf: const u8[:]) -> i64 { codec::get_u16le(buf, OFF_KEY_COUNT) }
fn set_count(buf: u8[:], n: i64) { codec::put_u16le(buf, OFF_KEY_COUNT, n as u16); }
fn is_leaf(buf: const u8[:]) -> bool { codec::get_u16le(buf, OFF_IS_LEAF) == 1 }
fn get_link(buf: const u8[:]) -> u64 { codec::get_u64le(buf, OFF_LINK) }
fn set_link(buf: u8[:], pid: u64) { codec::put_u64le(buf, OFF_LINK, pid); }

fn leaf_key(buf: const u8[:], i: i64) -> i64 { codec::get_u64le(buf, OFF_ENTRIES + i * LEAF_ENTRY_SIZE) as! i64 }
fn leaf_page(buf: const u8[:], i: i64) -> u64 { codec::get_u64le(buf, OFF_ENTRIES + i * LEAF_ENTRY_SIZE + 8) }
fn leaf_slot(buf: const u8[:], i: i64) -> u64 { codec::get_u64le(buf, OFF_ENTRIES + i * LEAF_ENTRY_SIZE + 16) }

fn set_leaf_entry(buf: u8[:], i: i64, key: i64, rpage: u64, rslot: u64) {
    let off = OFF_ENTRIES + i * LEAF_ENTRY_SIZE;
    codec::put_u64le(buf, off, key as! u64);
    codec::put_u64le(buf, off + 8, rpage);
    codec::put_u64le(buf, off + 16, rslot);
}

fn int_key(buf: const u8[:], i: i64) -> i64 { codec::get_u64le(buf, OFF_ENTRIES + i * INT_ENTRY_SIZE) as! i64 }
fn int_child(buf: const u8[:], i: i64) -> u64 { codec::get_u64le(buf, OFF_ENTRIES + i * INT_ENTRY_SIZE + 8) }

fn set_int_entry(buf: u8[:], i: i64, key: i64, child: u64) {
    let off = OFF_ENTRIES + i * INT_ENTRY_SIZE;
    codec::put_u64le(buf, off, key as! u64);
    codec::put_u64le(buf, off + 8, child);
}

fn init_node(buf: u8[:], pid: u64, leaf: bool) {
    let pt = if leaf { page::TYPE_BTREE_LEAF } else { page::TYPE_BTREE_INTERNAL };
    page::init(buf, pid, pt);
    set_count(buf, 0);
    codec::put_u16le(buf, OFF_IS_LEAF, if leaf { 1 } else { 0 });
    set_link(buf, 0);
    page::seal_checksum(buf);
}

fn create_tree(bp: buffer::BufferPool&, dm: disk::DiskManager&) -> u64, bool {
    let f, pid, ok = buffer::new_page(bp, dm, page::TYPE_BTREE_LEAF);
    if !ok { return 0, false; }
    init_node(buffer::frame_slice(bp, f), pid, true);
    buffer::unpin_page(bp, f, true);
    return pid, true;
}

// Finds child page to descend into for `key` inside an internal node using binary search.
fn pick_child(buf: const u8[:], key: i64) -> u64 {
    let n = get_count(buf);
    var lo: i64 = 0;
    var hi: i64 = n;
    while lo < hi {
        let mid = (lo + hi) / 2;
        if int_key(buf, mid) <= key { lo = mid + 1; }
        else { hi = mid; }
    }
    if lo == 0 { return get_link(buf); }
    return int_child(buf, lo - 1);
}

// Point lookup: returns (rid_page, rid_slot, found).
fn search(bp: buffer::BufferPool&, dm: disk::DiskManager&, root_pid: u64, key: i64) -> u64, u64, bool {
    if root_pid == 0 { return 0, 0, false; }
    var cur = root_pid;
    for _ in 64 { // max tree depth safety guard
        let f, ok = buffer::fetch_page(bp, dm, cur);
        if !ok { return 0, 0, false; }
        let leaf = is_leaf(buffer::frame_slice(bp, f));
        if leaf {
            let n = get_count(buffer::frame_slice(bp, f));
            var lo: i64 = 0;
            var hi: i64 = n;
            while lo < hi {
                let mid = (lo + hi) / 2;
                let mk = leaf_key(buffer::frame_slice(bp, f), mid);
                if mk < key { lo = mid + 1; }
                else { hi = mid; }
            }
            if lo < n && leaf_key(buffer::frame_slice(bp, f), lo) == key {
                let rp = leaf_page(buffer::frame_slice(bp, f), lo);
                let rs = leaf_slot(buffer::frame_slice(bp, f), lo);
                buffer::unpin_page(bp, f, false);
                return rp, rs, true;
            }
            buffer::unpin_page(bp, f, false);
            return 0, 0, false;
        }
        let next_pid = pick_child(buffer::frame_slice(bp, f), key);
        buffer::unpin_page(bp, f, false);
        cur = next_pid;
    }
    return 0, 0, false;
}

// Range scan [lo, hi] following leaf sibling pointers.
fn scan_range(
    bp: buffer::BufferPool&,
    dm: disk::DiskManager&,
    root_pid: u64,
    lo_key: i64,
    hi_key: i64,
    out_keys: i64[>..]&,
    out_pages: u64[>..]&,
    out_slots: u64[>..]&
) -> i64 {
    if root_pid == 0 { return 0; }
    var cur = root_pid;
    // Descend to first leaf that may contain lo_key.
    for _ in 64 {
        let f, ok = buffer::fetch_page(bp, dm, cur);
        if !ok { return 0; }
        if is_leaf(buffer::frame_slice(bp, f)) {
            buffer::unpin_page(bp, f, false);
            break;
        }
        let next_pid = pick_child(buffer::frame_slice(bp, f), lo_key);
        buffer::unpin_page(bp, f, false);
        cur = next_pid;
    }
    var count: i64 = 0;
    while cur != 0 {
        let f, ok = buffer::fetch_page(bp, dm, cur);
        if !ok { break; }
        let n = get_count(buffer::frame_slice(bp, f));
        var done = false;
        for i in n {
            let k = leaf_key(buffer::frame_slice(bp, f), i);
            if k < lo_key { continue; }
            if k > hi_key { done = true; break; }
            out_keys.push(k);
            out_pages.push(leaf_page(buffer::frame_slice(bp, f), i));
            out_slots.push(leaf_slot(buffer::frame_slice(bp, f), i));
            count = count + 1;
        }
        let nxt = get_link(buffer::frame_slice(bp, f));
        buffer::unpin_page(bp, f, false);
        if done { break; }
        cur = nxt;
    }
    return count;
}

struct SplitResult {
    did_split: bool,
    sep_key: i64,
    new_page_id: u64,
}

recursive fn insert_recursive(
    bp: buffer::BufferPool&,
    dm: disk::DiskManager&,
    pid: u64,
    key: i64,
    rpage: u64,
    rslot: u64
) -> SplitResult, bool {
    var sr = SplitResult { did_split: false, sep_key: 0, new_page_id: 0 };
    let f, ok = buffer::fetch_page(bp, dm, pid);
    if !ok { return sr, false; }

    if is_leaf(buffer::frame_slice(bp, f)) {
        let n = get_count(buffer::frame_slice(bp, f));
        // O(1) append fast path for sequential keys; otherwise binary search.
        var pos: i64 = 0;
        if n > 0 && leaf_key(buffer::frame_slice(bp, f), n - 1) < key {
            pos = n;
        } else {
            var lo: i64 = 0;
            var hi: i64 = n;
            while lo < hi {
                let mid = (lo + hi) / 2;
                if leaf_key(buffer::frame_slice(bp, f), mid) < key { lo = mid + 1; }
                else { hi = mid; }
            }
            pos = lo;
        }
        if pos < n && leaf_key(buffer::frame_slice(bp, f), pos) == key {
            set_leaf_entry(buffer::frame_slice(bp, f), pos, key, rpage, rslot);
            buffer::unpin_page(bp, f, true);
            return sr, true;
        }
        if n < MAX_KEYS {
            // Shift right from n-1 down to pos.
            var i = n;
            while i > pos {
                let pk = leaf_key(buffer::frame_slice(bp, f), i - 1);
                let pp = leaf_page(buffer::frame_slice(bp, f), i - 1);
                let ps = leaf_slot(buffer::frame_slice(bp, f), i - 1);
                set_leaf_entry(buffer::frame_slice(bp, f), i, pk, pp, ps);
                i = i - 1;
            }
            set_leaf_entry(buffer::frame_slice(bp, f), pos, key, rpage, rslot);
            set_count(buffer::frame_slice(bp, f), n + 1);
            buffer::unpin_page(bp, f, true);
            return sr, true;
        }
        // Leaf split: gather (n + 1) sorted entries in temporary stack arrays.
        var tkeys: i64[301] = [0; 301];
        var tpages: u64[301] = [0; 301];
        var tslots: u64[301] = [0; 301];
        var dst: i64 = 0;
        var inserted = false;
        for i in n {
            if !inserted && i == pos {
                tkeys[dst] = key; tpages[dst] = rpage; tslots[dst] = rslot;
                dst = dst + 1;
                inserted = true;
            }
            tkeys[dst] = leaf_key(buffer::frame_slice(bp, f), i);
            tpages[dst] = leaf_page(buffer::frame_slice(bp, f), i);
            tslots[dst] = leaf_slot(buffer::frame_slice(bp, f), i);
            dst = dst + 1;
        }
        if !inserted {
            tkeys[dst] = key; tpages[dst] = rpage; tslots[dst] = rslot;
            dst = dst + 1;
        }
        let mid = dst / 2;
        let old_next = get_link(buffer::frame_slice(bp, f));

        let nf, new_pid, nok = buffer::new_page(bp, dm, page::TYPE_BTREE_LEAF);
        if !nok {
            buffer::unpin_page(bp, f, false);
            return sr, false;
        }
        init_node(buffer::frame_slice(bp, nf), new_pid, true);
        // Left half stays in `f`
        for i in mid {
            set_leaf_entry(buffer::frame_slice(bp, f), i, tkeys[i], tpages[i], tslots[i]);
        }
        set_count(buffer::frame_slice(bp, f), mid);
        set_link(buffer::frame_slice(bp, f), new_pid);
        // Right half goes to `nf`
        let rcnt = dst - mid;
        for i in rcnt {
            set_leaf_entry(buffer::frame_slice(bp, nf), i, tkeys[mid + i], tpages[mid + i], tslots[mid + i]);
        }
        set_count(buffer::frame_slice(bp, nf), rcnt);
        set_link(buffer::frame_slice(bp, nf), old_next);

        sr.did_split = true;
        sr.sep_key = tkeys[mid];
        sr.new_page_id = new_pid;
        buffer::unpin_page(bp, nf, true);
        buffer::unpin_page(bp, f, true);
        return sr, true;
    }

    // Internal node: descend first, then unpin before recursing so we don't starve frames.
    let child = pick_child(buffer::frame_slice(bp, f), key);
    buffer::unpin_page(bp, f, false);

    let csr, cok = insert_recursive(bp, dm, child, key, rpage, rslot);
    if !cok { return sr, false; }
    if !csr.did_split { return sr, true; }

    // Re-fetch internal node to insert (csr.sep_key, csr.new_page_id).
    let f2, ok2 = buffer::fetch_page(bp, dm, pid);
    if !ok2 { return sr, false; }
    let n = get_count(buffer::frame_slice(bp, f2));
    var lo: i64 = 0;
    var hi: i64 = n;
    while lo < hi {
        let mid = (lo + hi) / 2;
        if int_key(buffer::frame_slice(bp, f2), mid) < csr.sep_key { lo = mid + 1; }
        else { hi = mid; }
    }
    let pos = lo;
    if n < MAX_KEYS {
        var i = n;
        while i > pos {
            let ik = int_key(buffer::frame_slice(bp, f2), i - 1);
            let ic = int_child(buffer::frame_slice(bp, f2), i - 1);
            set_int_entry(buffer::frame_slice(bp, f2), i, ik, ic);
            i = i - 1;
        }
        set_int_entry(buffer::frame_slice(bp, f2), pos, csr.sep_key, csr.new_page_id);
        set_count(buffer::frame_slice(bp, f2), n + 1);
        buffer::unpin_page(bp, f2, true);
        return sr, true;
    }

    // Internal node split.
    var tkeys: i64[301] = [0; 301];
    var tchildren: u64[301] = [0; 301];
    var dst: i64 = 0;
    var inserted = false;
    for i in n {
        if !inserted && i == pos {
            tkeys[dst] = csr.sep_key; tchildren[dst] = csr.new_page_id;
            dst = dst + 1;
            inserted = true;
        }
        tkeys[dst] = int_key(buffer::frame_slice(bp, f2), i);
        tchildren[dst] = int_child(buffer::frame_slice(bp, f2), i);
        dst = dst + 1;
    }
    if !inserted {
        tkeys[dst] = csr.sep_key; tchildren[dst] = csr.new_page_id;
        dst = dst + 1;
    }
    let mid = dst / 2;
    let promote_key = tkeys[mid];
    let right_first_child = tchildren[mid];

    let nf, new_pid, nok = buffer::new_page(bp, dm, page::TYPE_BTREE_INTERNAL);
    if !nok {
        buffer::unpin_page(bp, f2, false);
        return sr, false;
    }
    init_node(buffer::frame_slice(bp, nf), new_pid, false);
    for i in mid {
        set_int_entry(buffer::frame_slice(bp, f2), i, tkeys[i], tchildren[i]);
    }
    set_count(buffer::frame_slice(bp, f2), mid);

    set_link(buffer::frame_slice(bp, nf), right_first_child);
    let rcnt = dst - mid - 1;
    for i in rcnt {
        set_int_entry(buffer::frame_slice(bp, nf), i, tkeys[mid + 1 + i], tchildren[mid + 1 + i]);
    }
    set_count(buffer::frame_slice(bp, nf), rcnt);

    sr.did_split = true;
    sr.sep_key = promote_key;
    sr.new_page_id = new_pid;
    buffer::unpin_page(bp, nf, true);
    buffer::unpin_page(bp, f2, true);
    return sr, true;
}

// Public insert: may promote a new root page and update root_pid.
fn insert(bp: buffer::BufferPool&, dm: disk::DiskManager&, root_pid: u64&, key: i64, rpage: u64, rslot: u64) -> bool {
    if root_pid == 0 {
        let np, ok = create_tree(bp, dm);
        if !ok { return false; }
        root_pid = np;
    }
    let sr, ok = insert_recursive(bp, dm, root_pid, key, rpage, rslot);
    if !ok { return false; }
    if sr.did_split {
        let rf, new_root, rok = buffer::new_page(bp, dm, page::TYPE_BTREE_INTERNAL);
        if !rok { return false; }
        init_node(buffer::frame_slice(bp, rf), new_root, false);
        set_link(buffer::frame_slice(bp, rf), root_pid);
        set_int_entry(buffer::frame_slice(bp, rf), 0, sr.sep_key, sr.new_page_id);
        set_count(buffer::frame_slice(bp, rf), 1);
        buffer::unpin_page(bp, rf, true);
        root_pid = new_root;
    }
    return true;
}
