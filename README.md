# FileSync (iOS)

App iOS SwiftUI untuk sync fail dua hala antara iPhone dan PC Linux (`wildan-X58A-UD3R`, user `wildan`) melalui SSH/SFTP.

## Status

- Kod sumber ditulis lengkap dalam folder ini.
- **Belum boleh di-compile atau diuji di PC Linux ini** kerana Xcode/iOS SDK dan toolchain SwiftUI iOS tiada di Linux.
- Projek perlu dibuka dan dibina di Mac (Xcode), atau dibina di GitHub Actions `macos`.

## Struktur

- `FileSync.xcodeproj` — projek Xcode.
- `FileSync/` — kod sumber SwiftUI.
- `FileSync/Resources/Info.plist` — termasuk `UIFileSharingEnabled` dan `LSSupportsOpeningDocumentsInPlace`.

## Ciri yang dibina

- Satu skrin utama (status, pilih folder, butang Sync, log).
- Tetapan host/IP, port SSH (default 22), username (default `wildan`).
- Jana pasangan kunci SSH Ed25519 dalam app. Kunci awam boleh disalin. Kunci peribadi disimpan dalam Keychain.
- Password SSH optional (fallback sahaja).
- Baca senarai folder kongsi dari PC: `/home/wildan/.filesync/share.txt` melalui SFTP.
- Pilih folder tempatan iPhone dengan folder picker (Files). Pilihan disimpan sebagai security-scoped bookmark.
- Sync manual sahaja (tekan butang Sync).
- Banding fail rekursif ikut saiz + masa ubah.
- Fail lebih baru di PC ditarik ke iPhone. Fail lebih baru di iPhone dihantar ke PC. Sama: dilangkau.
- Folder yang belum ada dicipta.
- Konflik (dua-dua ubah): tidak timpa. Salinan PC disimpan sebagai fail `.conflict-...` dan pengguna pilih versi.
- Abaikan fail sistem seperti `.DS_Store` dan `._*`.

## Setup di PC Linux (sekali sahaja)

1. Pastikan SSH server hidup:

   ```bash
   sudo systemctl enable --now ssh
   ```

2. Buat folder config FileSync:

   ```bash
   mkdir -p ~/.filesync
   nano ~/.filesync/share.txt
   ```

3. Isi `share.txt` dengan satu path folder setiap baris. Contoh:

   ```text
   # Folder yang boleh di-sync
   /home/wildan/Documents
   /home/wildan/Notes
   ```

4. Tambah kunci awam iPhone ke `authorized_keys`:

   ```bash
   mkdir -p ~/.ssh
   chmod 700 ~/.ssh
   nano ~/.ssh/authorized_keys
   chmod 600 ~/.ssh/authorized_keys
   ```

   Tampal satu baris kunci awam yang dipapar dalam app (Settings > Show public key > Copy public key).

5. Pastikan PC dan iPhone dalam rangkaian yang sama, atau host/IP boleh dicapai.

## Cara guna app

1. Buka app, pergi ke **Settings**.
2. Masukkan host/IP PC, port (22), username (`wildan`).
3. Jana kunci SSH jika belum ada. Salin kunci awam ke `~/.ssh/authorized_keys` di PC.
4. Tekan **Load** untuk baca senarai folder dari `/home/wildan/.filesync/share.txt`.
5. Pilih satu folder remote.
6. Tekan **Choose Folder** untuk pilih folder tempatan di iPhone (boleh dalam Files / On My iPhone).
7. Tekan **Sync Now**.

## Bina di Mac

1. Buka `FileSync.xcodeproj` dengan Xcode 16+.
2. Tunggu Xcode selesai resolve Swift Package dependency: `Citadel` (`https://github.com/orlandos-nl/Citadel.git`).
3. Pilih pasukan signing (Apple Developer account / Personal Team) dalam target **FileSync > Signing & Capabilities**.
4. Sambung iPhone, pilih device, tekan Run.

Nota: projek ini set `GENERATE_INFOPLIST_FILE = NO` dan guna `FileSync/Resources/Info.plist`.

## Bina dengan GitHub Actions (macOS)

Repo ini ada workflow: `.github/workflows/ios-ipa.yml` (nama: **FileSync iOS IPA**).

- Trigger: manual sahaja (`workflow_dispatch`).
- Runner: `macos-26`.
- Output: artifact `FileSync-unsigned-ipa` (fail `FileSync-unsigned.ipa`).

### Cara muat turun IPA

1. Buka repo GitHub: https://github.com/wildane/FileSync
2. Pergi ke tab **Actions**.
3. Pilih workflow **FileSync iOS IPA**.
4. Tekan **Run workflow** (branch `main`).
5. Tunggu job siap. Buka run itu, bahagian **Artifacts**.
6. Muat turun `FileSync-unsigned-ipa`.

### Cara sign sendiri untuk iPhone

IPA dari workflow ini **unsigned** (tanpa tandatangan). Ia tidak boleh dipasang terus begitu sahaja.

Pilihan biasa:
- **AltStore / SideStore**: import IPA dan sign dengan Apple ID (untuk kegunaan sendiri).
- **Sideloadly**: sign + install dari Mac/PC.
- **Xcode**: buka projek, set Signing Team, dan Run terus ke iPhone (cara paling mudah untuk build pertama).

Nota: signing dengan Apple ID percuma biasanya perlu diperbaharui setiap 7 hari.

## Nota teknikal

- Dependency SFTP: [Citadel](https://github.com/orlandos-nl/Citadel).
- Kod SFTP guna API Citadel 0.12.1 (berasaskan SwiftNIO SSH). Versi dipin tepat dalam projek Xcode. Jika API berubah, semak `FileSync/Services/SFTPService.swift` (bahagian `connect`, `listDirectory`, `openSFTP`).
- Sasaran minimum deployment ialah iOS 17.0 kerana Citadel 0.12.1 memerlukan iOS 17.0.
- Pengesanan konflik guna manifest sync tempatan (Application Support). Ini untuk kes "dua-dua ubah sejak sync lepas".
- Sync tidak memadam fail secara automatik bila satu sisi hilang; ia memilih tindakan selamat (elak kehilangan data).

## Had semasa

- Belum diuji bina di Xcode pada mesin ini.
- Host key SSH diterima terus (`acceptAnything`) untuk kes LAN peribadi; boleh diperketat kemudian.
- Tiada sync latar belakang.
- Tiada auto-resolve konflik selain pilihan pengguna.