// LlamaDB Platform Abstraction Layer — TCP Networking bindings (Goose side)
namespace pal_net;

extern fn tcp_listen(port: i32, bind_all: i32) -> i32 = "pal_tcp_listen";
extern fn unix_listen(path: const u8[:]) -> i32 = "pal_unix_listen";
extern fn tcp_accept(listen_fd: i32) -> i32 = "pal_tcp_accept";
extern fn tcp_read(fd: i32, buf: u8[:]) -> i64 = "pal_tcp_read";
extern fn tcp_read_exact(fd: i32, buf: u8[:]) -> i64 = "pal_tcp_read_exact";
extern fn tcp_write_all(fd: i32, buf: const u8[:]) -> i64 = "pal_tcp_write_all";
extern fn tcp_close(fd: i32) -> i32 = "pal_tcp_close";
extern fn fd_poll_read(fd: i32, timeout_ms: i32) -> i32 = "pal_fd_poll_read";
extern fn poll_all(listen_fd: i32, fds_bytes: const u8[:], client_count: i32, ready_mask: u8[:], timeout_ms: i32) -> i32 = "pal_poll_all";
extern fn md5_hex(input: const u8[:], out: u8[:]) -> i32 = "pal_md5_hex";
extern fn random_bytes(out: u8[:]) -> i32 = "pal_random_bytes";
extern fn tls_init(cert_path: const u8[:], key_path: const u8[:]) -> i32 = "pal_tls_init";
extern fn tls_enabled() -> i32 = "pal_tls_enabled";
extern fn tls_accept(fd: i32) -> i32 = "pal_tls_accept";
extern fn sleep_ms(ms: i32) = "pal_sleep_ms";
