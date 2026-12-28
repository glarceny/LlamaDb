// LlamaDB Common — In-place little-endian binary codec for fixed page buffers.
// Zero allocations; operates directly on flat byte slices.
namespace codec;

fn get_u16le(buf: const u8[:], at: i64) -> u16 {
    return buf[at] | ((buf[at + 1] as u16) << 8);
}

fn put_u16le(buf: u8[:], at: i64, val: u16) {
    buf[at] = (val & 0xFF) as u8;
    buf[at + 1] = ((val >> 8) & 0xFF) as u8;
}

fn get_u32le(buf: const u8[:], at: i64) -> u32 {
    return get_u16le(buf, at) | ((get_u16le(buf, at + 2) as u32) << 16);
}

fn put_u32le(buf: u8[:], at: i64, val: u32) {
    put_u16le(buf, at, (val & 0xFFFF) as u16);
    put_u16le(buf, at + 2, ((val >> 16) & 0xFFFF) as u16);
}

fn get_u64le(buf: const u8[:], at: i64) -> u64 {
    return get_u32le(buf, at) | ((get_u32le(buf, at + 4) as u64) << 32);
}

fn put_u64le(buf: u8[:], at: i64, val: u64) {
    put_u32le(buf, at, (val & 0xFFFFFFFF) as u32);
    put_u32le(buf, at + 4, ((val >> 32) & 0xFFFFFFFF) as u32);
}

// Big-endian (network byte order) helpers for wire protocols.
fn get_u16be(buf: const u8[:], at: i64) -> u16 {
    return ((buf[at] as u16) << 8) | buf[at + 1];
}

fn put_u16be(buf: u8[:], at: i64, val: u16) {
    buf[at] = ((val >> 8) & 0xFF) as u8;
    buf[at + 1] = (val & 0xFF) as u8;
}

fn get_u32be(buf: const u8[:], at: i64) -> u32 {
    return ((get_u16be(buf, at) as u32) << 16) | get_u16be(buf, at + 2);
}

fn put_u32be(buf: u8[:], at: i64, val: u32) {
    put_u16be(buf, at, ((val >> 16) & 0xFFFF) as u16);
    put_u16be(buf, at + 2, (val & 0xFFFF) as u16);
}
