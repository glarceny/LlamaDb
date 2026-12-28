// LlamaDB Storage — 8 KB Slotted Page Layout
//
// Layout:
//   [0..32)   Page Header:
//               0..8   page_id    (u64)
//               8..16  lsn        (u64)
//               16..18 page_type  (u16)
//               18..20 flags      (u16)
//               20..22 lower      (u16) - end of slot array
//               22..24 upper      (u16) - start of tuple data
//               24..26 slot_count (u16)
//               26..28 reserved   (u16)
//               28..32 crc32c     (u32)
//   [32..lower)       Slot array: each slot is 4 bytes (offset: u16, len: u16)
//   [lower..upper)    Free space
//   [upper..8192)     Tuple bytes (grows downward from PAGE_SIZE)
namespace page;

let PAGE_SIZE: i64 = 8192;
let HEADER_SIZE: i64 = 32;
let SLOT_SIZE: i64 = 4;

let OFF_PAGE_ID: i64 = 0;
let OFF_LSN: i64 = 8;
let OFF_PAGE_TYPE: i64 = 16;
let OFF_FLAGS: i64 = 18;
let OFF_LOWER: i64 = 20;
let OFF_UPPER: i64 = 22;
let OFF_SLOT_COUNT: i64 = 24;
let OFF_RESERVED: i64 = 26;
let OFF_CRC32C: i64 = 28;

// Page types
let TYPE_FREE: u16 = 0;
let TYPE_META: u16 = 1;
let TYPE_HEAP: u16 = 2;
let TYPE_BTREE_INTERNAL: u16 = 3;
let TYPE_BTREE_LEAF: u16 = 4;

// Zeroes a buffer and writes a valid empty slotted-page header.
fn init(buf: u8[:], page_id: u64, page_type: u16) {
    for i in PAGE_SIZE { buf[i] = 0; }
    codec::put_u64le(buf, OFF_PAGE_ID, page_id);
    codec::put_u64le(buf, OFF_LSN, 0);
    codec::put_u16le(buf, OFF_PAGE_TYPE, page_type);
    codec::put_u16le(buf, OFF_FLAGS, 0);
    codec::put_u16le(buf, OFF_LOWER, HEADER_SIZE as u16);
    codec::put_u16le(buf, OFF_UPPER, PAGE_SIZE as u16);
    codec::put_u16le(buf, OFF_SLOT_COUNT, 0);
    codec::put_u16le(buf, OFF_RESERVED, 0);
    seal_checksum(buf);
}

fn page_id(buf: const u8[:]) -> u64 { codec::get_u64le(buf, OFF_PAGE_ID) }
fn lsn(buf: const u8[:]) -> u64 { codec::get_u64le(buf, OFF_LSN) }
fn set_lsn(buf: u8[:], val: u64) { codec::put_u64le(buf, OFF_LSN, val); }
fn page_type(buf: const u8[:]) -> u16 { codec::get_u16le(buf, OFF_PAGE_TYPE) }
fn lower(buf: const u8[:]) -> i64 { codec::get_u16le(buf, OFF_LOWER) }
fn upper(buf: const u8[:]) -> i64 { codec::get_u16le(buf, OFF_UPPER) }
fn slot_count(buf: const u8[:]) -> i64 { codec::get_u16le(buf, OFF_SLOT_COUNT) }

fn free_space(buf: const u8[:]) -> i64 {
    let lo = lower(buf);
    let hi = upper(buf);
    if hi <= lo { return 0; }
    return hi - lo;
}

fn seal_checksum(buf: u8[:]) {
    let crc = crc32c::compute_skip4(buf[0..PAGE_SIZE], OFF_CRC32C);
    codec::put_u32le(buf, OFF_CRC32C, crc);
}

fn verify_checksum(buf: const u8[:]) -> bool {
    let stored = codec::get_u32le(buf, OFF_CRC32C);
    let expected = crc32c::compute_skip4(buf[0..PAGE_SIZE], OFF_CRC32C);
    return stored == expected;
}

// Inserts a tuple without recomputing the 8 KB CRC32C checksum.
// Callers rely on buffer::flush_frame() to seal the checksum before disk write.
fn insert_tuple_raw(buf: u8[:], tuple: const u8[:]) -> i64, bool {
    let needed = SLOT_SIZE + tuple.len;
    if tuple.len < 0 || free_space(buf) < needed {
        return -1, false;
    }
    let idx = slot_count(buf);
    let new_upper = upper(buf) - tuple.len;
    for i in tuple.len {
        buf[new_upper + i] = tuple[i];
    }
    let slot_off = HEADER_SIZE + idx * SLOT_SIZE;
    codec::put_u16le(buf, slot_off, new_upper as u16);
    codec::put_u16le(buf, slot_off + 2, tuple.len as u16);
    codec::put_u16le(buf, OFF_LOWER, (slot_off + SLOT_SIZE) as u16);
    codec::put_u16le(buf, OFF_UPPER, new_upper as u16);
    codec::put_u16le(buf, OFF_SLOT_COUNT, (idx + 1) as u16);
    return idx, true;
}

// Inserts a tuple into the slotted page and seals the page checksum.
// Returns (slot_index, true) on success, or (-1, false) if insufficient space.
fn insert_tuple(buf: u8[:], tuple: const u8[:]) -> i64, bool {
    let idx, ok = insert_tuple_raw(buf, tuple);
    if !ok { return -1, false; }
    seal_checksum(buf);
    return idx, true;
}

// Reads a tuple slice by slot index (zero-copy borrow into page buffer).
fn get_tuple(buf: const u8[:], idx: i64) -> const u8[:], bool {
    if idx < 0 || idx >= slot_count(buf) {
        return buf[0..0], false;
    }
    let slot_off = HEADER_SIZE + idx * SLOT_SIZE;
    let off = codec::get_u16le(buf, slot_off) as i64;
    let len = codec::get_u16le(buf, slot_off + 2) as i64;
    if len == 0 || off + len > PAGE_SIZE || off < HEADER_SIZE {
        return buf[0..0], false;
    }
    return buf[off..off + len], true;
}
