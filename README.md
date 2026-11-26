# Ferry

Files and notes between any of your devices (phone ↔ PC, phone ↔ phone, PC ↔ PC) over the same Wi-Fi or a phone hotspot. No internet, no accounts, no cloud. Built with Flutter for Android, iOS, Windows, macOS and Linux.

## Using it

1. Open Ferry on both devices. Put them on the same Wi-Fi, or turn on one phone's hotspot and join it from the other device.
2. They appear in each other's **Nearby** list within a few seconds. Tap **Pair**.
3. Both screens show the same 6-digit code. Tap **The codes match** on both.
4. That's the only setup. From then on the two devices connect, reconnect and resume transfers by themselves. Files and notes sent while the other device is away go out when it comes back.

Send with **Send files** (photos, files, or a folder on desktop), by dragging onto the window, or by writing a note.

## Developing

You need Flutter 3.50 or newer.

```sh
flutter pub get
dart run build_runner build   # after changing lib/data/database/database.dart
flutter test                  # engine, protocol, security and UI tests
flutter run -d linux          # or windows, macos, android, ios
```

Per-platform prerequisites and permissions are in [docs/PLATFORM_PERMISSIONS.md](docs/PLATFORM_PERMISSIONS.md).

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): layers, connection management, what changed from Ferry 1.
- [docs/PROTOCOL.md](docs/PROTOCOL.md): discovery, framing, handshake, pairing, transfers, resume.

To try two devices on one machine, run two instances. The second one picks a free TCP port automatically.
