// LlamaDB M0 + M1 Verification Suite
// Tests:
//   1. CRC32C Castagnoli known test vector ("123456789" -> 0xE3069283)
//   2. Little-endian binary codec round-trip
//   3. 8 KB Slotted Page init, insert, zero-copy read, checksum, corruption detection
//   4. Disk Manager + pal/io C FFI: create .ldb, allocate pages, persist, close, reopen
//   5. Buffer Pool Manager: pinning, dirty flush, Clock eviction across >16 pages
import std;
import llamadb from "../..";
import llamadb.pal.io.io;
import llamadb.pal.crypto.crypto;
import llamadb.src.common.crc32c;
import llamadb.src.common.codec;
import llamadb.src.storage.page.page;
import llamadb.src.storage.disk.disk;
import llamadb.src.storage.buffer.buffer;

var passed: i32 = 0;
var failed: i32 = 0;

fn check(cond: bool, name: const u8[:]) {
    if cond {
        passed = passed + 1;
        print("[PASS] ", name);
    } else {
        failed = failed + 1;
        print("[FAIL] ", name);
    }
}

fn bytes_eq(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len { return false; }
    for i in a.len {
        if a[i] != b[i] { return false; }
    }
    return true;
}

fn test_crc32c() {
    let got = crc32c::compute("123456789");
    check(got == 0xE3069283, "crc32c vector '123456789' == 0xE3069283");
}

fn test_codec() {
    var b: u8[16] = [0; 16];
    codec::put_u16le(b[0..16], 0, 0xBEEF);
    codec::put_u32le(b[0..16], 2, 0x12345678);
    codec::put_u64le(b[0..16], 8, 0x0102030405060708);
    check(codec::get_u16le(b[0..16], 0) == 0xBEEF, "codec u16le round-trip");
    check(codec::get_u32le(b[0..16], 2) == 0x12345678, "codec u32le round-trip");
    check(codec::get_u64le(b[0..16], 8) == 0x0102030405060708, "codec u64le round-trip");
}

fn test_slotted_page() {
    var p: u8[8192] = [0; 8192];
    page::init(p[0..8192], 7, page::TYPE_HEAP);
    check(page::page_id(p[0..8192]) == 7, "page init id");
    check(page::page_type(p[0..8192]) == page::TYPE_HEAP, "page init type");
    check(page::verify_checksum(p[0..8192]), "page init valid checksum");

    let s0, ok0 = page::insert_tuple(p[0..8192], "hello llamadb");
    let s1, ok1 = page::insert_tuple(p[0..8192], "row two payload");
    check(ok0 && s0 == 0 && ok1 && s1 == 1, "page insert 2 tuples");
    check(page::slot_count(p[0..8192]) == 2, "page slot count == 2");
    check(page::verify_checksum(p[0..8192]), "page checksum valid after inserts");

    let t0, g0 = page::get_tuple(p[0..8192], 0);
    let t1, g1 = page::get_tuple(p[0..8192], 1);
    check(g0 && bytes_eq(t0, "hello llamadb"), "page read tuple 0");
    check(g1 && bytes_eq(t1, "row two payload"), "page read tuple 1");

    // Flip 1 byte in tuple region and confirm corruption is detected.
    p[8190] = p[8190] ^ 0xFF;
    check(!page::verify_checksum(p[0..8192]), "page detects single-byte corruption");
}

fn test_disk_and_buffer() {
    let db_path = "/tmp/llamadb_m1_test.ldb";
    pal_io::file_remove(db_path);

    // Phase 1: create database, allocate 20 pages (> MAX_FRAMES=16 to force Clock eviction)
    var dm, ok = disk::open(db_path);
    check(ok, "disk open/create new .ldb");
    var bp = buffer::create();

    var pids: u64[20] = [0; 20];
    var all_inserted = true;
    for i in 20 {
        let f, pid, nok = buffer::new_page(bp, dm, page::TYPE_HEAP);
        if !nok {
            all_inserted = false;
            break;
        }
        pids[i] = pid;
        var msg: u8[>..] = [];
        format(msg, "llamadb-page-", pid, "-row-0");
        let _, iok = page::insert_tuple(buffer::frame_slice(bp, f), msg);
        if !iok { all_inserted = false; }
        buffer::unpin_page(bp, f, true);
    }
    check(all_inserted, "buffer pool new_page + eviction across 20 pages");
    check(buffer::flush_all(bp, dm), "buffer pool flush_all + fdatasync");
    disk::close(dm);

    // Phase 2: reopen database from disk and verify every single persisted page
    var dm2, ok2 = disk::open(db_path);
    check(ok2, "disk reopen existing .ldb with valid header CRC");
    check(dm2.next_page_id == 21, "disk persisted next_page_id == 21");

    var bp2 = buffer::create();
    var all_verified = true;
    for i in 20 {
        let f, fok = buffer::fetch_page(bp2, dm2, pids[i]);
        if !fok {
            all_verified = false;
            break;
        }
        let tup, tok = page::get_tuple(buffer::frame_slice(bp2, f), 0);
        var expected: u8[>..] = [];
        format(expected, "llamadb-page-", pids[i], "-row-0");
        if !tok || !bytes_eq(tup, expected) {
            all_verified = false;
        }
        buffer::unpin_page(bp2, f, false);
    }
    check(all_verified, "all 20 pages survive restart with valid CRC & tuple data");

    disk::close(dm2);
    pal_io::file_remove(db_path);
}

fn main() {
    print("=== LlamaDB M0/M1 Storage Engine Tests ===");
    test_crc32c();
    test_codec();
    test_slotted_page();
    test_disk_and_buffer();
    print("=== Summary: ", passed, " passed, ", failed, " failed ===");
    if failed > 0 { abort("storage tests failed"); }
}
