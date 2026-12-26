# ClipDock Privacy Policy / 隐私政策

Last updated / 更新日期: 2026-12-26

## 1. Summary / 摘要

ClipDock copies videos to a folder you choose in Files or to your paired Mac over Wi-Fi. USB migration offers optional deletion after verification and confirmation. Wi-Fi backup keeps the originals in Photos.

ClipDock 可将相册视频复制到你在「文件」中选择的目录，也可通过 Wi-Fi 备份到已配对的 Mac。U 盘迁移支持在校验并确认后删除原片。Wi-Fi 备份会保留相册原片。

## 2. Data We Collect / 我们收集的数据

**The developer receives no personal data. When you choose Wi-Fi backup, ClipDock sends original video files, embedded metadata, capture dates, opaque file identifiers, sizes and checksums over HTTPS to your paired Mac.**

**开发者不收集个人数据。使用 Wi-Fi 备份时，ClipDock 通过 HTTPS 将视频原片、文件内嵌的元数据、拍摄时间、文件标识、大小和校验值发送到你配对的 Mac。**

ClipDock does not require account login and does not use analytics/ads SDKs.

ClipDock 不需要登录账号，也不使用统计/广告 SDK。

## 3. Data We Access on Your Device / 我们在你的设备上访问的数据

ClipDock may access the following data *on your device* to provide its core functionality:

- **Photos library videos**: to scan your video list, export/copy selected videos, and (optionally) delete originals after you confirm.
- **A folder you choose in the Files app**: to write exported video files to that destination.

ClipDock 可能会在你的设备上访问以下数据以提供核心功能：

- **相册中的视频**：用于扫描视频列表、导出/复制你选择的视频，以及在你确认后（可选）删除原件。
- **你在“文件”App 中选择的目标文件夹**：用于将导出的视频写入该目录。

## 4. Local Storage / 本地存储

ClipDock stores the following information locally on your device:

- The bookmark/permission token for the destination folder you previously selected (so you don’t need to reselect every time).
- Migration history records (timestamps, counts, per-item success/failure and error messages) for troubleshooting.

ClipDock 会在你的设备本地保存：

- 你上次选择的目标文件夹的书签/权限令牌（用于下次无需重复选择）。
- 迁移历史记录（时间、数量、每条成功/失败及错误信息）用于排障与追溯。

The iPhone Keychain stores the pairing credential and certificate fingerprint. The app keeps its queue, video identifiers, progress and the latest 30 Wi-Fi errors locally. Outgoing chunks and temporary exports are excluded from device backups. Unpairing clears this Wi-Fi history on the phone.

iPhone 钥匙串保存配对凭据和证书指纹。App 在本地保存队列、视频标识、进度和最近 30 条 Wi-Fi 错误记录。上传分块和临时导出文件已排除在设备备份之外。解除配对会清除手机上的 Wi-Fi 备份记录。

The Mac keeps pairing keys in Application Support. The chosen folder contains the videos and a hidden .clipdock directory with the folder identifier, unfinished parts and their checksums. Reset pairing in the Mac app to revoke the current key. You control removal of archived files on the Mac.

Mac 在应用支持目录保存配对密钥。所选目录保存视频和隐藏的 .clipdock 目录，后者包含目录标识、未完成的分块及其校验值。在 Mac 接收端重置配对可撤销旧密钥。已归档文件由你在 Mac 上管理。

## 5. Permissions / 权限说明

- Photo Library access: required to scan/export videos. Deleting originals requires full Photos access and your explicit confirmation.
- Files/folder access: required to write exported videos to the folder you choose.

- 相册权限：用于扫描/导出视频；删除原件需要“完全访问”相册权限，并且必须由你明确确认。
- 文件/目录权限：用于写入你选择的目标文件夹。

Camera access is optional for scanning the pairing code. Local Network access is needed for Wi-Fi backup. If enabled, background processing prepares transfers while charging. Photos may fetch originals from iCloud when you allow it.

相机权限用于可选的扫码配对。Wi-Fi 备份需要本地网络权限。开启自动备份后，App 可在充电时通过后台任务准备传输。允许下载原片时，系统相册可能从 iCloud 取回视频。

## 6. Contact / 联系方式

If you have questions about this policy, contact:

- Email: elricfeng@gmail.com

如对本隐私政策有疑问，请联系：

- 邮箱：elricfeng@gmail.com
