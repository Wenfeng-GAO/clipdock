# ClipDock Support / 技术支持

## Quick Start / 快速开始

1. Open ClipDock and allow Photos access. It scans on its own and shows **Scanning...** until videos are listed.
2. On the **USB Drive** card, tap **Change ›** and choose the destination folder.
3. Tap **Choose myself**, or tap **Pick the 20 largest videos**.
4. Tap **Select by Month** to choose one or more months, or **Select All** beside a year. Confirm the count to replace your selection with videos from those months. Tap individual videos to adjust the batch.
5. Tap **Copy to Drive** and stay in ClipDock. The screen says **Keep ClipDock in the foreground; locking or switching apps pauses the copy**.
6. Deleting originals from Photos is optional and is available only after their external copies pass size verification. **Don't Delete Yet** leaves them in Photos.

1. 打开 ClipDock 并允许相册访问。它会自行扫描，还没有列出视频时显示 **扫描中...**。
2. 在 **U 盘** 卡片上点 **更换 ›**，选择目标文件夹。
3. 点 **自己挑**，或点 **挑最大的 20 个视频**。
4. 点 **按月份选择**，勾选一个或多个月份，也可以点年份旁的 **全选**。点 **选中 N 个** 后，这些月份的视频会替换之前的选择。还可以逐个点选调整。
5. 点 **拷到 U 盘**，并留在 ClipDock。画面会显示 **请保持 ClipDock 在前台，锁屏或切走会暂停**。
6. 是否删除相册原片由你决定；只有外置副本通过大小校验后，才可删除对应原片。点 **先不删** 会把原片留在相册里。

If Photos access is already allowed, the scan starts without asking again. **Copy to Drive** stays unavailable until a video is selected and the folder is writable. Until the size check finishes, delete reads **Delete originals (available after verification)**. It then asks **Delete Originals?** with **Delete** and **Cancel**.

若相册权限已经允许，扫描会直接开始，不再询问。至少选中 1 个视频且文件夹可写之前，**拷到 U 盘** 不可用。大小校验完成前，删除按钮是 **删除原片（校验完成后可用）**。之后会询问 **删除原视频？**，按钮为 **删除** 和 **取消**。

## Wi-Fi Backup / Wi-Fi 备份

Pair on the same local network. Open ClipDock Receiver on the Mac, select a folder and click Start receiving. Open Wi-Fi Backup on iPhone, scan the code and allow Local Network access. The pairing key also works with the Paste button. Keep it private. Use Reset pairing on the Mac to revoke it.

请让 iPhone 和 Mac 连到同一局域网。在 Mac 上打开 ClipDock Receiver，选好外接盘目录，点「开始接收」。在手机首页打开「Wi-Fi 备份」，扫码并允许本地网络访问。也可以复制配对密钥后在手机上点「粘贴」。请妥善保管密钥，需要撤销时在 Mac 上点「重置配对」。

Choose new videos captured since pairing or all videos available to the app. Back up by month sends only the chosen months. To include originals stored in iCloud, enable the download option. Downloads can use extra phone storage. Wi-Fi backup keeps originals in Photos.

备份范围默认为配对后拍摄的视频，也可选择相册中全部可访问的视频。「按月份备份」只发送所选月份。需要备份仅在 iCloud 中的原片时，请开启下载选项，手机需要额外的临时空间。Wi-Fi 备份会保留相册原片。

Enable Back up while charging. Leave the Mac open with the receiver running. iOS chooses when background work runs. For a charging trigger, in Shortcuts → Automation choose Charger → Is Connected → Run Immediately, then add the ClipDock action Start charging backup. You can also start manually on battery. After a force quit, reopen ClipDock.

打开「充电时自动备份」，保持 Mac 开盖、接收端运行。iOS 决定具体后台运行时间。要在插电时触发，请在「快捷指令 → 自动化」中选择「充电器 → 已连接 → 立即运行」，添加 ClipDock 的「开始充电备份」。手动备份也可以在电池供电时启动。若手动强制退出 App，请重新打开。

Transfers require Wi-Fi with Low Data Mode off. If pairing fails, check local network permissions and allow the receiver through the Mac firewall on your trusted network. Reconnect missing drives and restart receiving. Resume backup continues from acknowledged parts. Refresh the pairing code for a renewed key, or unpair first to switch destinations.

传输需要 Wi-Fi，并关闭该网络的低数据模式。配对失败时，检查本地网络权限和 Mac 防火墙是否允许接收端在可信网络中接入。若硬盘掉线，请重新接盘并启动接收端，点「继续备份」从已确认的分块续传。密钥更新后可重新扫码，切换到另一个接收目录前请先解除原配对。

Backups are grouped by month. The phone remembers completed videos, so manually moving a file on the Mac does not cause another upload. Check Backup errors for recent failures. A USB migration takes priority over Wi-Fi work.

视频按拍摄月份归档。手机会记住已经完成的视频，手动移动 Mac 上的文件不会触发重新上传。「备份错误记录」可以查看最近的失败原因。U 盘迁移会优先执行。

## Troubleshooting / 常见问题

### A) Migration fails with permission error / 迁移提示无权限

- Reconnect your external drive.
- Tap the saved **USB Drive** card to open **External Storage**, then tap **Recheck Folder Access**.
- If it still fails, tap **Change ›** and choose the destination folder again.

- 重新插拔外接存储。
- 点已保存的 **U 盘** 卡片，打开 **外接存储**，再点 **重新检查目录权限**。
- 若仍失败，点 **更换 ›**，重新选择目标文件夹。

### B) Video size shows "--" or ≈ / 视频大小显示 "--" 或 ≈

A size that is not known yet is shown as "--". A video that is only in iCloud can show an estimate prefixed with "≈". **Pick Videos** also shows **☁︎ Sizes for videos that are only in iCloud are estimates.**

还不知道的大小显示为 "--"。只在 iCloud 的视频可以显示以 "≈" 开头的估算大小。**挑视频** 页面还会显示 **☁︎ 只在 iCloud 的视频大小是估算值**。

### C) Only some videos copied / 一批视频只成功了一部分

Tap **View Failures** on the results screen. For a Photos or iCloud read error, open the video in Photos and check your connection and iPhone storage. For a drive write error, check free space and folder access. For a verification error, keep the original and check the drive connection. Use **Copy Error** to capture the filename and system error code.

Tap **Retry N failed** to retry only failed items. Size mismatches have a separate **Re-copy** action. Tap **Don't Delete Yet** to keep the originals and return to the picker with only unfinished items selected.

If the drive runs out of space, the folder fails a write check or three writes fail in a row, ClipDock stops the batch and disables deletion on the results screen. Tap **Review unfinished videos**, then **Choose External Folder** and choose a writable folder with enough space. After reopening the app, wait for the scan to finish and use **ⓘ → View Migration History → the affected attempt → Select N unfinished videos**. Review the selection and destination before tapping **Copy to Drive**.

To remove originals from an interrupted batch, open that attempt in history and tap **Recheck N copies** when available. Connect the original drive and select the original folder. ClipDock compares each locally available original with a distinct copy, byte for byte. Review the list and confirm deletion only after the entire set matches. Deletions sync to other devices using iCloud Photos.

ClipDock can prepare up to two videos ahead while writing one file at a time. Large files or limited free space reduce concurrency. Stage percentages use cumulative work time because operations can overlap. Effective speed uses actual elapsed time.

Open **Performance report** on the results screen or **ⓘ → View Migration History** on the home screen. Each attempt has its own timings and shareable report. The phone keeps the last 20 attempts with errors and 20 without. Effective speed uses only verified bytes and includes time spent on failures. The iCloud stage covers the entire Photos request when download progress was reported.

在拷贝结果页点 **查看失败列表**。如果相册或 iCloud 读取失败，先到「照片」中打开原片，检查网络和手机剩余空间。如果写入 U 盘失败，检查盘上剩余空间和目录权限。如果副本校验失败，保留原片并检查连接。点 **复制错误信息** 可以记录文件名和系统错误码。

点 **重试失败的 N 个** 只会重试失败项。大小不一致的项目可单独点 **重拷**。点 **先不删** 会保留原片，回到挑选页时只勾选尚未通过校验的视频。

如果目标存储空间不足、目录可写性检查失败，或连续 3 次写入失败，ClipDock 会停止本批拷贝并禁用结果页的原片删除。点 **返回并选中未完成的视频**，再点 **选择外接目录**，选择空间足够的可写目录。如果已重启应用，等相册扫描完成后，在首页点 **ⓘ → 查看迁移历史 → 对应批次 → 选中未完成的 N 个视频**。核对数量和目标目录后，点 **拷到 U 盘**。

要删除中断批次中已拷贝的原片，打开对应的迁移历史。若有 **重新核对 N 个副本** 按钮，点它并选择当时的外接盘目录。ClipDock 会将手机本地原片与各自的副本逐字节比较。全部一致后，核对名单再确认删除。删除会同步到启用 iCloud 照片的其他设备。

ClipDock 一次写入一个文件，最多提前准备两个视频。遇到大文件或手机剩余空间较少时，会减少并发。取片、写入和校验可以重叠进行，各阶段占比按累计工作时间计算，有效速度按实际经过的时间计算。

在拷贝结果页点 **性能报告**，或在首页点 **ⓘ → 查看迁移历史**。每次重试单独计时，可分享报告。本机分别保留最近 20 次有错误和 20 次无错误的迁移记录。有效迁移速度按校验通过的字节数除以总耗时计算，总耗时包含失败文件耗时。相册报告下载进度时，整次请求的耗时计入 iCloud。

## Contact / 联系方式

- Email: elricfeng@gmail.com
- GitHub Issues: https://github.com/Wenfeng-GAO/clipdock/issues
