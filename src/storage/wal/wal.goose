// LlamaDB Storage — Write-Ahead Log (WAL)
//
// Append-only binary log file (<db_path>.wal) protected by per-record CRC32C.
// Record layout:
//   0..8    lsn          (u64, monotonically increasing)
//   8..16   prev_lsn     (u64)
//   16..24  tx_id        (u64)
//   24..25  record_type  (u8)
//   25..28  reserved     (3 bytes)
//   28..32  payload_len  (u32)
//   32..32+N payload     (bytes)
//   32+N..+4 crc32c      (u32 over bytes 0..32+N)
namespace wal;

let HEADER_SIZE: i64 = 32;
let TRAILER_SIZE: i64 = 4;
let WAL_BUF_CAP: i64 = 16384; // 16 KB flat write buffer for batched group writes
let MAX_WAL_PAYLOAD: i64 = 16777216; // 16 MB hard cap to guard against corrupt/crafted WAL OOM

let REC_BEGIN: u8 = 1;
let REC_INSERT: u8 = 2;
let REC_UPDATE: u8 = 3;
let REC_DELETE: u8 = 4;
let REC_COMMIT: u8 = 5;
let REC_ABORT: u8 = 6;
let REC_CHECKPOINT: u8 = 7;

struct WalManager {
    fd: i32,
    next_lsn: u64,
    write_offset: i64,
    records_written: u64,
    truncated_bytes: i64,
    uncommitted_txs: u64,
    max_tx_id: u64,
    uncommitted_tx_ids: u64[64],
    uncommitted_count: i64,
    buf: u8[16384],
    buf_len: i64,
    is_open: bool,
}

fn empty_wal() -> WalManager {
    return WalManager {
        fd: -1,
        next_lsn: 1,
        write_offset: 0,
        records_written: 0,
        truncated_bytes: 0,
        uncommitted_txs: 0,
        max_tx_id: 0,
        uncommitted_tx_ids: [0; 64],
        uncommitted_count: 0,
        buf: [0; 16384],
        buf_len: 0,
        is_open: false,
    };
}

fn open(path: const u8[:]) -> WalManager, bool {
    var wm = empty_wal();
    let fd = pal_io::file_open(path, 1);
    if fd < 0 { return wm, false; }
    let sz = pal_io::file_size(fd);
    if sz < 0 {
        pal_io::file_close(fd);
        return wm, false;
    }
    wm.fd = fd;
    wm.write_offset = sz;
    // Scan existing WAL records to recover next_lsn, detect uncommitted TXs,
    // and truncate any torn/corrupted trailing bytes from an abrupt crash.
    if sz > 0 {
        var pos: i64 = 0;
        var hdr: u8[32] = [0; 32];
        var begun: u64[>..] = [];
        var finished: u64[>..] = [];
        while pos + HEADER_SIZE + TRAILER_SIZE <= sz {
            let n = pal_io::file_pread(fd, hdr[0..HEADER_SIZE], pos);
            if n != HEADER_SIZE { break; }
            let rec_lsn = codec::get_u64le(hdr[0..HEADER_SIZE], 0);
            let rec_tx = codec::get_u64le(hdr[0..HEADER_SIZE], 16);
            let rec_type = hdr[24];
            let plen = codec::get_u32le(hdr[0..HEADER_SIZE], 28) as i64;
            if plen < 0 || plen > MAX_WAL_PAYLOAD { break; }
            let rec_end = pos + HEADER_SIZE + plen + TRAILER_SIZE;
            if rec_end < pos || rec_end > sz { break; }
            var rec_buf: u8[>..] = [];
            for i in HEADER_SIZE { rec_buf.push(hdr[i]); }
            if plen > 0 {
                var ptmp: u8[>..] = [];
                for _ in plen { ptmp.push(0); }
                let pn = pal_io::file_pread(fd, ptmp[0..plen], pos + HEADER_SIZE);
                if pn != plen { break; }
                for i in plen { rec_buf.push(ptmp[i]); }
            }
            var tr: u8[4] = [0; 4];
            let tn = pal_io::file_pread(fd, tr[0..4], pos + HEADER_SIZE + plen);
            if tn != 4 { break; }
            let stored_crc = codec::get_u32le(tr[0..4], 0);
            let calc_crc = crc32c::compute(rec_buf[0..rec_buf.len]);
            if stored_crc != calc_crc { break; }
            if rec_tx != 0 {
                if rec_tx > wm.max_tx_id { wm.max_tx_id = rec_tx; }
                if rec_type == REC_BEGIN { begun.push(rec_tx); }
                else if rec_type == REC_COMMIT || rec_type == REC_ABORT { finished.push(rec_tx); }
            }
            if rec_lsn >= wm.next_lsn {
                wm.next_lsn = rec_lsn + 1;
            }
            wm.records_written = wm.records_written + 1;
            pos = rec_end;
        }
        // Automatically trim torn/corrupted tail so subsequent appends stay valid.
        if pos < sz {
            wm.truncated_bytes = sz - pos;
            pal_io::file_truncate(fd, pos);
            pal_io::file_sync(fd);
        }
        // Record transactions that started without COMMIT/ABORT for crash-recovery undo.
        for b in begun.len {
            var done = false;
            for f in finished.len {
                if finished[f] == begun[b] { done = true; break; }
            }
            if !done {
                wm.uncommitted_txs = wm.uncommitted_txs + 1;
                if wm.uncommitted_count < 64 {
                    wm.uncommitted_tx_ids[wm.uncommitted_count] = begun[b];
                    wm.uncommitted_count = wm.uncommitted_count + 1;
                }
            }
        }
        wm.write_offset = pos;
    }
    wm.is_open = true;
    return wm, true;
}

fn flush_buf(wm: WalManager&) -> bool {
    if !wm.is_open || wm.buf_len == 0 { return true; }
    let written = pal_io::file_pwrite(wm.fd, wm.buf[0..wm.buf_len], wm.write_offset);
    if written != wm.buf_len { return false; }
    wm.write_offset = wm.write_offset + wm.buf_len;
    wm.buf_len = 0;
    return true;
}

fn close(wm: WalManager&) {
    if wm.is_open {
        flush_buf(wm);
        pal_io::file_sync(wm.fd);
        pal_io::file_close(wm.fd);
        wm.fd = -1;
        wm.is_open = false;
    }
}

fn append(wm: WalManager&, tx_id: u64, prev_lsn: u64, rec_type: u8, payload: const u8[:]) -> u64, bool {
    if !wm.is_open { return 0, false; }
    let lsn = wm.next_lsn;
    let total = HEADER_SIZE + payload.len + TRAILER_SIZE;
    // Fast path: stage record directly into flat 16 KB WAL buffer (zero heap alloc, zero syscall).
    if total <= WAL_BUF_CAP {
        if wm.buf_len + total > WAL_BUF_CAP {
            if !flush_buf(wm) { return 0, false; }
        }
        let base = wm.buf_len;
        for i in HEADER_SIZE { wm.buf[base + i] = 0; }
        codec::put_u64le(wm.buf[base..base + total], 0, lsn);
        codec::put_u64le(wm.buf[base..base + total], 8, prev_lsn);
        codec::put_u64le(wm.buf[base..base + total], 16, tx_id);
        wm.buf[base + 24] = rec_type;
        codec::put_u32le(wm.buf[base..base + total], 28, payload.len as u32);
        for i in payload.len {
            wm.buf[base + HEADER_SIZE + i] = payload[i];
        }
        let crc = crc32c::compute(wm.buf[base..base + HEADER_SIZE + payload.len]);
        codec::put_u32le(wm.buf[base..base + total], HEADER_SIZE + payload.len, crc);
        wm.buf_len = base + total;
        wm.next_lsn = lsn + 1;
        wm.records_written = wm.records_written + 1;
        return lsn, true;
    }
    // Large record fallback: flush buffer first, then write directly.
    if !flush_buf(wm) { return 0, false; }
    var buf: u8[>..] = [];
    for _ in total { buf.push(0); }
    codec::put_u64le(buf[0..total], 0, lsn);
    codec::put_u64le(buf[0..total], 8, prev_lsn);
    codec::put_u64le(buf[0..total], 16, tx_id);
    buf[24] = rec_type;
    codec::put_u32le(buf[0..total], 28, payload.len as u32);
    for i in payload.len {
        buf[HEADER_SIZE + i] = payload[i];
    }
    let crc = crc32c::compute(buf[0..HEADER_SIZE + payload.len]);
    codec::put_u32le(buf[0..total], HEADER_SIZE + payload.len, crc);
    let written = pal_io::file_pwrite(wm.fd, buf[0..total], wm.write_offset);
    if written != total { return 0, false; }
    wm.next_lsn = lsn + 1;
    wm.write_offset = wm.write_offset + total;
    wm.records_written = wm.records_written + 1;
    return lsn, true;
}

fn sync(wm: WalManager&) -> bool {
    if !wm.is_open { return false; }
    if !flush_buf(wm) { return false; }
    return pal_io::file_sync(wm.fd) == 0;
}
