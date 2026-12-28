// LlamaDB Common — Fast Table-Driven CRC32C (Castagnoli) checksum
// 256-entry lookup table (~8x faster than bit-by-bit loop on 8 KB pages).
namespace crc32c;

let POLY: u32 = 0x82F63B78;

var table: u32[256] = [0; 256];
var table_ready: bool = false;

fn ensure_table() {
    if table_ready { return; }
    for i in 256 {
        var c = i as u32;
        for _ in 8 {
            if (c & 1) != 0 {
                c = (c >> 1) ^ POLY;
            } else {
                c = c >> 1;
            }
        }
        table[i] = c;
    }
    table_ready = true;
}

fn update(crc_in: u32, data: const u8[:]) -> u32 {
    ensure_table();
    var crc = crc_in;
    for i in data.len {
        let idx = ((crc ^ data[i]) & 0xFF) as i64;
        crc = table[idx] ^ (crc >> 8);
    }
    return crc;
}

fn compute(data: const u8[:]) -> u32 {
    return update(0xFFFFFFFF, data) ^ 0xFFFFFFFF;
}

// Computes CRC32C skipping a 4-byte checksum field at [skip_at .. skip_at + 4).
fn compute_skip4(data: const u8[:], skip_at: i64) -> u32 {
    var crc: u32 = 0xFFFFFFFF;
    crc = update(crc, data[0..skip_at]);
    let zero4: u8[4] = [0, 0, 0, 0];
    crc = update(crc, zero4[0..4]);
    crc = update(crc, data[skip_at + 4..data.len]);
    return crc ^ 0xFFFFFFFF;
}
