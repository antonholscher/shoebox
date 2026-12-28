# Keepsake

Your memories, on a drive you own. An iPhone app that copies your photos and videos to a USB-C drive, checks every copy, and can then remove them from the phone. No cloud, no account, no networking code. "Keepsake" is a working name, set in one place: `APP_DISPLAY_NAME` in `project.yml`.

**Status:** first draft. The backup logic is tested, but nothing has been tried on a real iPhone with a real drive yet. Do not remove photos you care about before the checks in [docs/DEVICE_TESTS.md](docs/DEVICE_TESTS.md) have passed.

## How it works

1. Plug in the drive and choose it, or a folder on it. The app makes its own `Photo Backup` folder there.
2. It compares the phone with the drive and says how much is new and whether it fits. If not, choose years, back up what fits, or use another drive.
3. Tap **Back Up Now**. Each file is copied, read back, compared by SHA-256, and only then given its name.
4. Optionally, tap **Review What Can Be Removed**. Every copy is read again first and compared with the photo on the phone. Favourites always stay. iOS asks for confirmation.
5. The **Memories** tab shows what is on the drive: this day in earlier years, favourites, and every year. **Save to iPhone** puts a photo back.

```
Photo Backup/
  2025/
    08/
      IMG_0001.HEIC
      IMG_0001.MOV              the moving part of a Live Photo
      IMG_0001_edited.HEIC      your edited version
      IMG_0001_editdata.plist   lets Photos reopen the edit
  Unknown date/
  .photobackup/                 the app's own list of what is backed up
```

## Rules the code enforces

- **Other files are never touched.** `BackupVolume` has no way to overwrite, rename or delete an existing file. The only files it can remove are its own unfinished copies.
- **A photo can only be removed from the phone** if every file belonging to it was read back from this drive during the current check and is identical to what is on the phone now. Favourites, RAW photos, incomplete items, originals that are only in iCloud and broken-up bursts stay.
- **Browsing only reads.** A photo put back on the phone is checked against its checksum first, and the copy on the drive stays.
- **Losing the hidden list costs time, not data.** Existing files are recognised by name, month and contents.
- **No internet.** CI fails if networking code appears.

## Layout

| Path | What |
|---|---|
| `Core/` | Backup logic, no Apple UI or Photos code. Tested on Linux and macOS. |
| `App/` | The iPhone app: Photos, drive access, background running, screens. |
| `UITests/` | Runs the real app in a simulator with its photo library. |
| `docs/` | [What iOS allows](docs/FEASIBILITY.md), [phone tests](docs/DEVICE_TESTS.md), [TestFlight setup](docs/TESTFLIGHT.md) |

## Building

```sh
swift test --package-path Core     # the logic, on Linux or macOS
brew install xcodegen && xcodegen  # makes PhotoBackup.xcodeproj; needs Xcode 27
```

To rename the app, change `APP_DISPLAY_NAME` in `project.yml`.
