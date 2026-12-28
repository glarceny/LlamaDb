// LlamaDB Storage — Disk Manager (page-addressed .ldb file on top of pal_io)
//
// Page 0 (Database File Header, 8 KB):
//   0..8    magic                ("LLAMADB\0")
//   8..12   format_version       (u32 = 1)
//   12..16  page_size            (u32 = 8192)
//   16..24  next_page_id         (u64, starts at 1)
//   24..32  catalog_root_page    (u64, 0 = none yet)
//   32..40  last_checkpoint_lsn  (u64)
//   40..44  header_crc32c        (u32)
namespace disk;

let FORMAT_VERSION: u32 = 1;
let HEADER_CRC_OFF: i64 = 40;

let OFF_MAGIC: i64 = 0;
let OFF_VERSION: i64 = 8;
let OFF_PAGE_SIZE: i64 = 12;
let OFF_NEXT_PAGE: i64 = 16;
let OFF_CATALOG_ROOT: i64 = 24;
let OFF_CHECKPOINT_LSN: i64 = 32;

struct DiskManager {
    fd: i32,
    next_page_id: u64,
    catalog_root_page: u64,
    last_checkpoint_lsn: u64,
    header_dirty: bool,
    is_open: bool,
}

fn write_magic(buf: u8[:]) {
    buf[0] = 'L';
    buf[1] = 'L';
    buf[2] = 'A';
    buf[3] = 'M';
    buf[4] = 'A';
    buf[5] = 'D';
    buf[6] = 'B';
    buf[7] = 0;
}

fn check_magic(buf: const u8[:]) -> bool {
    return buf[0] == 'L' && buf[1] == 'L' && buf[2] == 'A' && buf[3] == 'M'
        && buf[4] == 'A' && buf[5] == 'D' && buf[6] == 'B' && buf[7] == 0;
}

fn flush_header(dm: DiskManager&) -> bool {
    var hdr: u8[8192] = [0; 8192];
    write_magic(hdr[0..page::PAGE_SIZE]);
    codec::put_u32le(hdr[0..page::PAGE_SIZE], OFF_VERSION, FORMAT_VERSION);
    codec::put_u32le(hdr[0..page::PAGE_SIZE], OFF_PAGE_SIZE, page::PAGE_SIZE as u32);
    codec::put_u64le(hdr[0..page::PAGE_SIZE], OFF_NEXT_PAGE, dm.next_page_id);
    codec::put_u64le(hdr[0..page::PAGE_SIZE], OFF_CATALOG_ROOT, dm.catalog_root_page);
    codec::put_u64le(hdr[0..page::PAGE_SIZE], OFF_CHECKPOINT_LSN, dm.last_checkpoint_lsn);
    let crc = crc32c::compute_skip4(hdr[0..page::PAGE_SIZE], HEADER_CRC_OFF);
    codec::put_u32le(hdr[0..page::PAGE_SIZE], HEADER_CRC_OFF, crc);
    let written = pal_io::file_pwrite(dm.fd, hdr[0..page::PAGE_SIZE], 0);
    if written == page::PAGE_SIZE {
        dm.header_dirty = false;
        return true;
    }
    return false;
}

// Opens an existing LlamaDB file, or initializes a fresh one if empty/missing.
fn open(path: const u8[:]) -> DiskManager, bool {
    var dm = DiskManager {
        fd: -1,
        next_page_id: 1,
        catalog_root_page: 0,
        last_checkpoint_lsn: 0,
        header_dirty: false,
        is_open: false,
    };
    let fd = pal_io::file_open(path, 1);
    if fd < 0 { return dm, false; }
    dm.fd = fd;
    let sz = pal_io::file_size(fd);
    if sz == 0 {
        if !flush_header(dm) {
            pal_io::file_close(fd);
            return dm, false;
        }
        if pal_io::file_sync(fd) != 0 {
            pal_io::file_close(fd);
            return dm, false;
        }
        dm.is_open = true;
        return dm, true;
    }
    if sz < page::PAGE_SIZE {
        pal_io::file_close(fd);
        return dm, false;
    }
    var hdr: u8[8192] = [0; 8192];
    let n = pal_io::file_pread(fd, hdr[0..page::PAGE_SIZE], 0);
    if n != page::PAGE_SIZE {
        pal_io::file_close(fd);
        return dm, false;
    }
    if !check_magic(hdr[0..page::PAGE_SIZE]) {
        pal_io::file_close(fd);
        return dm, false;
    }
    let stored_crc = codec::get_u32le(hdr[0..page::PAGE_SIZE], HEADER_CRC_OFF);
    let calc_crc = crc32c::compute_skip4(hdr[0..page::PAGE_SIZE], HEADER_CRC_OFF);
    if stored_crc != calc_crc {
        pal_io::file_close(fd);
        return dm, false;
    }
    let ver = codec::get_u32le(hdr[0..page::PAGE_SIZE], OFF_VERSION);
    let psz = codec::get_u32le(hdr[0..page::PAGE_SIZE], OFF_PAGE_SIZE);
    if ver != FORMAT_VERSION || psz != (page::PAGE_SIZE as u32) {
        pal_io::file_close(fd);
        return dm, false;
    }
    dm.next_page_id = codec::get_u64le(hdr[0..page::PAGE_SIZE], OFF_NEXT_PAGE);
    if dm.next_page_id == 0 {
        pal_io::file_close(fd);
        return dm, false;
    }
    dm.catalog_root_page = codec::get_u64le(hdr[0..page::PAGE_SIZE], OFF_CATALOG_ROOT);
    dm.last_checkpoint_lsn = codec::get_u64le(hdr[0..page::PAGE_SIZE], OFF_CHECKPOINT_LSN);
    dm.is_open = true;
    return dm, true;
}

fn close(dm: DiskManager&) {
    if dm.is_open {
        flush_header(dm);
        pal_io::file_sync(dm.fd);
        pal_io::file_close(dm.fd);
        dm.fd = -1;
        dm.is_open = false;
    }
}

fn allocate_page(dm: DiskManager&) -> u64, bool {
    if !dm.is_open { return 0, false; }
    let pid = dm.next_page_id;
    dm.next_page_id = pid + 1;
    dm.header_dirty = true;
    return pid, true;
}

fn write_page(dm: DiskManager&, page_id: u64, buf: const u8[:]) -> bool {
    if !dm.is_open || page_id == 0 || buf.len != page::PAGE_SIZE {
        return false;
    }
    let off = (page_id as i64) * page::PAGE_SIZE;
    let written = pal_io::file_pwrite(dm.fd, buf, off);
    return written == page::PAGE_SIZE;
}

fn read_page(dm: DiskManager&, page_id: u64, buf: u8[:]) -> bool {
    if !dm.is_open || page_id == 0 || buf.len != page::PAGE_SIZE {
        return false;
    }
    let off = (page_id as i64) * page::PAGE_SIZE;
    let n = pal_io::file_pread(dm.fd, buf, off);
    return n == page::PAGE_SIZE;
}

fn sync(dm: DiskManager&) -> bool {
    if !dm.is_open { return false; }
    if dm.header_dirty {
        if !flush_header(dm) { return false; }
    }
    return pal_io::file_sync(dm.fd) == 0;
}
