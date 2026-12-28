// LlamaDB Platform Abstraction Layer — File I/O bindings (Goose side)
namespace pal_io;

// C FFI declarations backed by pal/io/pal_io.h
extern fn file_open(path: const u8[:], create: i32) -> i32 = "pal_file_open";
extern fn file_close(fd: i32) -> i32 = "pal_file_close";
extern fn file_pread(fd: i32, buf: u8[:], offset: i64) -> i64 = "pal_file_pread";
extern fn file_pwrite(fd: i32, buf: const u8[:], offset: i64) -> i64 = "pal_file_pwrite";
extern fn file_sync(fd: i32) -> i32 = "pal_file_sync";
extern fn file_size(fd: i32) -> i64 = "pal_file_size";
extern fn file_truncate(fd: i32, new_size: i64) -> i32 = "pal_file_truncate";
extern fn file_remove(path: const u8[:]) -> i32 = "pal_file_remove";
extern fn f64_to_u64(x: f64) -> u64 = "pal_f64_to_u64";
extern fn u64_to_f64(u: u64) -> f64 = "pal_u64_to_f64";
