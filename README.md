# Pocus

Pocus adalah prototipe sistem deteksi distraksi. Kamera membaca **wajah** dan **gerak mata** (iris/pupil) untuk mengetahui apakah pengguna sedang fokus ke layar, lalu memberi pengingat halus saat fokus mulai lepas.

## Isi repo

| Path | Isi |
|---|---|
| `index.html` | Landing page: mata hologram 3D (Three.js) yang mengikuti kursor, zoom saat scroll, login nomor telepon + kata sandi (masih prototipe, belum terhubung server) |
| `database/pocus_postgresql.sql` | Skema PostgreSQL 15 tabel + fungsi login, registrasi, laporan harian, dan view ringkasan sesi |

## Menjalankan database (pgAdmin 4)

1. Buat database baru bernama `pocus`.
2. Klik kanan database itu → **Query Tool** → buka `database/pocus_postgresql.sql`.
3. Tekan **F5**. Semua tabel dibuat di skema `pocus`.

Contoh pemakaian:

```sql
SET search_path TO pocus;
SELECT register_user('0812-3456-7890', 'katasandi123', 'Nama');
SELECT check_login('081234567890', 'katasandi123');   -- mengembalikan user_id, atau NULL jika salah
```

## Privasi

Tidak ada gambar, video, atau data wajah yang disimpan. Database hanya menyimpan hasil deteksi berupa label dan angka. Kata sandi disimpan sebagai hash bcrypt.

## Catatan

- Isi tabel `gaze_labels` dan `model_versions` masih contoh; sesuaikan dengan kelas model deteksi mata yang dipakai.
- Harga paket dan angka di bagian "Teknologi" pada web adalah contoh untuk prototipe.
- Web statis tidak boleh terhubung langsung ke database. Diperlukan backend/API di antaranya.
