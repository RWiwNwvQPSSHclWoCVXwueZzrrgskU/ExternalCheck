# External Check

Keeps a list of your external drives, and checks that the files on them are still good.

## Install

Download `External.Check.zip` from the [latest release](https://github.com/RWiwNwvQPSSHclWoCVXwueZzrrgskU/ExternalCheck/releases/latest),
unzip, and move `External Check.app` to your Applications folder. Needs macOS 13 or later.

The app is ad-hoc signed but not notarized by Apple (that needs a paid developer account), so macOS warns you the first
time you open it. Right-click the app and choose **Open**. If macOS still won't open it, go to **System Settings →
Privacy & Security**, scroll down and click **Open Anyway**.

Click **Allow** when macOS asks whether it may read files on a removable drive.

## What it does

**The drive list**

- Remembers each external drive: its name, a note about what's on it, where it's kept, how full it was and when it was
  last plugged in.
- Lists the main files and folders on each drive. It keeps their names, not copies of them.
- Important drives can be pinned to the top.
- Ejects a drive, straight away or when its check has finished.
- The list is kept on the Mac, so it can be read and searched when the drives are disconnected.
- A drive can be typed in without plugging it in, and deleted when it's no longer used.
- It can only notice a drive while it is running. Closing the window leaves it in the menu bar, and it can open at login.

**Across all your drives**

- Finds any file on any recorded drive by its name or folder, even when the drive is unplugged.
- **Only One Copy** lists the files that are on one drive and no other, by comparing their checksums. It only knows about
  drives that have been recorded, not copies on the Mac or in the cloud.
- When a file is damaged or missing, it says which other drive has a good copy.

**Checking**

- Records a SHA-256 checksum of every file, then compares the files with it later.
- Tells possible damage from ordinary edits, and moved files from missing ones.
- Checks everything, or a part at a time, starting with what was checked longest ago.
- Can be paused, and carries on after being stopped, unplugged or shut down.
- Reads and writes the same checksums files as Copy Done.
- Reminds you when a check is due.
- Never changes anything on a drive, except to add a checksums file when asked.

It can't repair a damaged file, and a file that was already damaged when first recorded is taken to be right.

## Building

Needs the Xcode Command Line Tools (`xcode-select --install`).

```bash
bash test.sh && bash build.sh
```

`build.sh` compiles the app for Apple Silicon and Intel, makes the icon, signs it ad-hoc, zips it for sharing and opens
it. Add `--no-open` to skip that.

`test.sh` makes a temporary folder and three small disk images, tries everything on them, then removes them.
Your own drives and files are not used.

| File | What it does |
| --- | --- |
| `ExternalCheckApp.swift` | The app, its menu bar item and settings |
| `Views.swift` | The main window |
| `AppModel.swift` | What the window shows and what its buttons do |
| `Summary.swift` | Puts the results into words |
| `CheckEngine.swift` | Runs a check and decides what each result means |
| `DriveFiles.swift` | Lists and reads the files on a drive |
| `Records.swift` | The drive list and checksums, kept in a database |
| `DiskUse.swift` | Works out what has to finish before a drive is ejected |
| `Edits.swift` | Saves changes in the background, and finishes before quitting |
| `Volume.swift` | Tells drives apart and finds them again |
| `ChecksumLists.swift` | Loads and saves Copy Done's checksums files |
| `Checksums.swift` | The checksums file format, from Copy Done |
| `SelfTest/` | The self-test used by `test.sh` |

## Licence

GNU General Public License v3.0. See [LICENSE](LICENSE). This software comes with no warranty.
