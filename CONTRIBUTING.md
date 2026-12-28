# Contributing to LlamaDB

Terima kasih sudah tertarik berkontribusi ke **LlamaDB**!

Proyek ini masih berada di tahap awal (arsitektur & fondasi). Sebelum menulis kode besar, silakan baca [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) agar setiap modul tetap bersih, modular, dan sesuai batas dependensi layer.

## Alur Kontribusi
1. Fork repository ini dan buat branch baru dari `main`.
2. Ikuti struktur direktori yang ada di `src/`, `pal/`, `tests/`, dan `bench/`.
3. Pastikan tidak ada dependency lintas layer yang melanggar arah arsitektur (storage tidak mengimpor SQL, hanya `pal/` yang memuat C FFI).
4. Kirim Pull Request dengan deskripsi singkat mengenai perubahan dan cara mengujinya.
