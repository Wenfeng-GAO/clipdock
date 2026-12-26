<p align="center">
  <img src="docs/assets/clipdock-icon-1024.png" width="128" alt="ClipDock app icon" />
</p>

# ClipDock

App Store display name: **ClipDock: Free Up Space** (1.0).

ClipDock is an iOS app that helps you copy selected videos from iPhone Photos to an external folder (Files), then optionally delete originals to free up device space.

**Wi-Fi Backup** sends original videos to a paired Mac and keeps the originals in Photos. The Mac can save them directly to a connected drive. Pairing and automatic backup are opt-in.

[![CI](https://github.com/Wenfeng-GAO/clipdock/actions/workflows/ci.yml/badge.svg)](https://github.com/Wenfeng-GAO/clipdock/actions/workflows/ci.yml)

## Docs (1.0)

- Product doc: [docs/releases/1.0/product.md](docs/releases/1.0/product.md)
- Development doc: [docs/releases/1.0/development.md](docs/releases/1.0/development.md)
- App Store prep: [docs/app-store/app-store-connect.md](docs/app-store/app-store-connect.md)
- Growth playbook: [docs/app-store/growth-playbook.md](docs/app-store/growth-playbook.md)
- Growth execution checklist: [docs/app-store/growth-execution.md](docs/app-store/growth-execution.md)
- Growth metrics template: [docs/app-store/metrics-template.csv](docs/app-store/metrics-template.csv)
- Channel content pack: [docs/app-store/channel-content-pack.md](docs/app-store/channel-content-pack.md)
- Channel post log: [docs/app-store/channel-post-log.md](docs/app-store/channel-post-log.md)

## Key Features (1.0)

- Choose an external destination folder (security-scoped bookmark).
- Scan videos from Photos.
- Sort by date or size (local-only, best-effort).
- Select videos manually, Select All, or use Quick Filter (by year/month and/or Top-N by size).
- Migrate (copy) selected videos to the destination folder.
- After a successful migration run, optionally delete migrated originals (explicit confirmation).

## Notes / Limitations

- Video size is best-effort and local-only (iCloud-only items may show `--` until downloaded/exported).
- Migration is most reliable when ClipDock stays in the foreground; background execution is limited by iOS.

## Wi-Fi Backup / Wi-Fi 备份

Build the receiver on macOS 14 or later with Xcode and Go 1.25 or later. Run these commands from the repository root.

```sh
bash Receiver/build.sh
open "build/ClipDock Receiver.app"
```

1. Choose an existing destination folder on the Mac and start receiving. Keep the Mac awake, the receiver open and the drive connected.
2. Open **Wi-Fi Backup** on iPhone and scan the Mac's QR code on the same network. Allow Local Network access. The key can also be copied on the Mac and pasted on the phone.
3. Choose the scope, then enable **Back up while charging**. The default scope includes videos captured since pairing. **Back up by month** sends a one-time batch. For an explicit charger trigger use the **Start charging backup** action in a personal Shortcuts automation.

iOS controls background wake times. A background URL session transfers queued files, while processing tasks prepare more when iOS grants time. Opening the app and tapping **Back up now** starts a pass on demand. A 100 GB night requires sustained throughput of about 3.47 MB/s for eight hours, including time waiting for the receiver or iOS.

在 Mac 上选择外接盘目录，点 **开始接收**。在 iPhone 首页打开 **Wi-Fi 备份**，扫码并允许本地网络访问。默认只包含配对后拍摄的视频，可以选择 **全部可访问的视频** 或 **按月份备份**。打开 **充电时自动备份** 后，iOS 会在满足条件时安排任务。也可以在「快捷指令」中创建连接充电器时立即运行 **开始充电备份** 的个人自动化。

The Mac helper listens on TCP 48237. Pairing pins its TLS certificate and stores a folder-specific credential in the iPhone Keychain. It writes 64 MiB parts to a hidden `.clipdock` folder on the destination volume, reads back the SHA-256 checksums and publishes a verified file under `YYYY-MM/` without replacing an existing file. The iPhone stores its queue separately from USB history. This is a one-way archive. Moving or deleting files on the Mac does not reset the phone's completed list.

The receiver uses only the Go standard library and native macOS frameworks. Run `go -C Receiver/server test -race ./...` on macOS to exercise recovery, integrity and volume handling. See [support](docs/app-store/support.md) for troubleshooting.

## Local setup

1. Ensure full Xcode is installed (not just Command Line Tools).
2. Generate the project:
   ```bash
   xcodegen generate
   ```
3. Open:
   ```bash
   open ClipDock.xcodeproj
   ```
4. Run on a real iPhone for external storage testing.

If `xcodebuild` reports Command Line Tools only, switch developer directory after installing Xcode:

```bash
sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
```

## CI

GitHub Actions runs `xcodegen generate` and `xcodebuild test` on PRs and `main`.

## App Store Links

- Privacy Policy: https://wenfeng-gao.github.io/clipdock/app-store/privacy-policy.html
- Support: https://wenfeng-gao.github.io/clipdock/app-store/support.html

## License

MIT. See `LICENSE`.
