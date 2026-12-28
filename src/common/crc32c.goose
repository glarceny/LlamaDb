// LlamaDB Common — CRC32C (Castagnoli) checksum
// Standard polynomial used by PostgreSQL, RocksDB, LevelDB, ext4, Btrfs.
namespace crc32c;

let POLY: u32 = 0x82F63B78;

fn update(crc_in: u32, data: const u8[:]) -> u32 {
    var crc = crc_in;
    for i in data.len {
        crc = crc ^ data[i];
        for _ in 8 {
            if (crc & 1) != 0 {
                crc = (crc >> 1) ^ POLY;
            } else {
                crc = crc >> 1;
            }
        }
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
