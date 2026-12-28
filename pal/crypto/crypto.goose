// LlamaDB Platform Abstraction Layer — Cryptography & UUIDv7 bindings
namespace pal_crypto;

extern fn sha256(msg: const u8[:], out: u8[:]) -> i32 = "pal_sha256";
extern fn hmac_sha256(key: const u8[:], msg: const u8[:], out: u8[:]) -> i32 = "pal_hmac_sha256";
extern fn pbkdf2_sha256(pass: const u8[:], salt: const u8[:], iterations: i32, out: u8[:]) -> i32 = "pal_pbkdf2_sha256";
extern fn base64_encode(src: const u8[:], out: u8[:]) -> i32 = "pal_base64_encode";
extern fn base64_decode(src: const u8[:], out: u8[:]) -> i32 = "pal_base64_decode";
extern fn uuidv7(out: u8[:]) -> i32 = "pal_uuidv7";
extern fn random_bytes(out: u8[:]) -> i32 = "pal_crypto_random_bytes";
