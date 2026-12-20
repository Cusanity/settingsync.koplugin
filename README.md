# SettingSync for KOReader

[简体中文](README_zh.md)

Tap **Tools → SettingSync → Sync now** to exchange settings over WebDAV. Sync is manual. Finish on one reader before starting on the next.

**The folder and profile together identify your backup.** To share settings, use the same WebDAV folder and the same **This device** name on both readers. Different names keep separate backups. Every reader starts with the name `default`. To return to that profile, select it or type `default` in full. Use a nonempty name without slashes.

## Install

Exit KOReader. Extract the plugin or repository and name the folder `settingsync.koplugin`. Copy it to the location for your reader.

| Reader | Final directory |
| --- | --- |
| Kindle | `/mnt/us/koreader/plugins/settingsync.koplugin/` |
| Kobo | `/mnt/onboard/.adds/koreader/plugins/settingsync.koplugin/` |

Check that `main.lua`, `_meta.lua`, five `settingsync_*.lua` files, `webdavapi.lua` and `l10n/` are directly inside that folder. Remove any extra directory level.

Restart KOReader. Look for **Tools → SettingSync** in the file manager or a book. If missing, enable it under **Tools → Plugin management** and restart. Enable **Cloud storage** there too if listed.

## Connect to WebDAV

1. Connect to the network. Tap **SettingSync → Set up cloud account…**.
2. Select a saved WebDAV account. To add one, tap **+ → WebDAV**. If you see **Add service**, tap it first. Enter a name, WebDAV address, username, password and optional start folder. Tap **Save**. If you used **Add service**, close that screen to return to the picker. Select the new account.
3. Open a dedicated folder such as `ReaderSync`. Use **New folder** in the folder menu if needed. **Long-press the first row** to choose the current folder, then tap **Choose**. SettingSync creates `devices/` inside this folder.
4. Tap **Cloud account** to verify the address and folder. Use **Change** to switch folders or reselect an account after editing it in KOReader's Cloud storage.

## Try one setting on two readers

Before syncing, open **What to sync**. All groups start enabled. The cloud folder can hold **plain-text credentials**. Examples include a Calibre login in **Saved passwords**, a home network password in **Saved Wi-Fi networks**, server credentials in **Cloud storage & WebDAV** and API keys in plugin groups. Disable each group you want to keep local.

1. On reader A, set **Settings → Device → Time and date → Duration format** to **Modern**. On B, choose **Classic**.
2. On A, open **Tools → SettingSync → This device → Enter a custom name…**. Replace `default` with a new name such as `Shared` and tap **Save**. Under **What to sync**, tap **Deselect all**, then enable **Language**. This group includes the time format.
3. Tap **Sync now**. Check the upload count, then open **Devices in cloud… → Shared** and look for **Language**. The backup is `ReaderSync/devices/Shared/language.lua`.
4. On B, connect to the same folder, select **Shared** under **This device** and enable only **Language**. Open **Advanced → Review and choose each change…**. Tap the `duration_format` row until it shows **Pull**, then **Apply**. Leave other rows unselected to keep B's interface language. Restart and check for **Modern** under **Time and date**.
5. Choose the groups you want on each reader. Tap **Sync now** on each in turn. Once the values match, the next run reports everything up to date.

Newly discovered groups follow your last **Select all** or **Deselect all** choice. You can override it per group.

## Resolve differences

| Difference | Sync now |
| --- | --- |
| ↑ Only on this reader | Upload to the current profile |
| ↓ Only in the cloud | Download to this reader |
| ≠ Two different values | Ask which to keep |

SettingSync cannot tell which value changed last. Removing a setting on one side can bring it back from the other. Downloads add or update settings and leave local-only keys intact.

- **Keep this device** uploads all conflicting values. **Keep cloud** downloads them.
- **Choose for each…** syncs one-sided changes first, then opens the conflicts for review. **Skip them** syncs only the one-sided changes.
- Tap a row to cycle directions and clear it. **Push** sends the local value. **Pull** takes the cloud value. If the chosen side has no value, the row is skipped. **Push all**, **Pull all** and **Clear** affect the current group.
- Each row copies a whole setting, even if the preview shows only changed fields in a gesture map or JSON value.
- **Apply** saves selected rows. **Skip**, when available, moves to the next group. **Cancel** stops here. Completed changes, including automatic ones, stay applied. To review before any changes, start under **Advanced → Review and choose each change…**.

## Restore a separate backup

For example, keep **This device** set to `Kobo` and open **Advanced → Restore from another device → Gestures**. Choose `Kindle` as the source, select **Pull** on the desired rows and tap **Apply**. This copies them to the Kobo. A **Push** here sends selected local values to the `Kobo` backup. The `Kindle` backup stays unchanged. Restore includes groups turned off for regular sync.

Both **Force** actions under **Advanced** ask for confirmation and use enabled groups in the current profile. **Force upload** replaces cloud copies of nonempty local groups and can discard cloud-only values. **Force download** overwrites matching local settings and preserves local-only keys.

## Coverage and recovery

- **Other reader settings** covers ungrouped preferences. **Custom defaults** covers `defaults.custom.lua`. SettingSync discovers generated Lua settings files under `settings/`, including subfolders. For a missing plugin group, save that plugin's settings and restart KOReader.
- Books, reading positions, highlights and the statistics database are separate. SettingSync skips its own `settings/settingsync.lua`, common history, queue, cache and stats files, and device-specific keys such as `home_dir`, `lastfile` and `device_id`. Filters check top-level names. Review nested values before copying them.
- **Restart when prompted.** Other plugins may write older values on exit. Verify the setting after reopening. If it reverted, retry the pull before editing that group.
- **Sync incomplete** reports completed transfers and skipped changes or failures. Skipping a row on purpose can trigger this message. If a group failed, check the first group named, reconnect, verify the account, folder and profile, then retry **Sync now** or reopen review. **Last synced** tracks completed **Sync now** runs. An **Incomplete listing** can omit existing backups.
- If the backup changed during review, compare again. Avoid simultaneous writes, especially on servers without ETags. **Duplicate backup name** means two plugin file paths produce the same cloud filename (for example, `a/b.lua` and `a_b.lua`). SettingSync skips both on that reader. Back them up separately.
- For repeated errors, check free space and the affected file. Look for `SettingSync:` in KOReader's local log. Report the versions, operation, group and redacted outcome. Keep credentials and settings files private.

## Update or roll back

Exit KOReader. Save copies of the plugin folder, `settings/`, `settings.reader.lua`, `defaults.custom.lua` if present, and the cloud backup outside the active directories.

Prepare the new folder separately, then replace only `plugins/settingsync.koplugin/`. Keep existing data files. Restart and check **Cloud account**, **This device**, **What to sync** and **Devices in cloud…** before syncing.

If copying was interrupted, keep KOReader closed and replace the incomplete folder with a complete copy. To roll back, restore the saved plugin folder. If data needs recovery, preserve newer changes first and restore only the affected files.

[GNU Affero General Public License v3.0](LICENSE)
