# External Check 1.1.3

Fixes from the review of 1.1.2, and from a new test that found similar cases. Records from every earlier version are
upgraded and kept.

**If you use 1.1.2, update.** It never changes your files, but it could say that a file had a good copy when the copy had
gone or changed.

| | Finding | On the 1.1.2 code | Fix |
| --- | --- | --- | --- |
| 1 | After a check was stopped, a file it had seen was gone could still count as a copy | Reproduced. The same went for a file that had changed | Before any reading, every file that has gone or looks different is marked as one not to rely on. Only reading it again clears the mark. |
| 2 | Forgetting a missing file could bring back an older good result for it | Reproduced. So did Stop Checking, and recording a whole drive after a file in a recorded folder had gone | A result that shows something wrong marks the file's other records too, so nothing is left to bring back. |
| 3 | Upgrading from 1.1.1 could trust the older of two results | Reproduced | Two records of one file that don't agree are both marked until the next check. The checksums are kept. |

## A new kind of test

`SelfTest/RandomUse.swift` deletes, renames, damages, edits and restores files at random, and stops, resumes, forgets and
reopens in between. After each step it compares what External Check says with what is really on the drives.

- 1.1.2 gave a wrong answer in 379 of 2,000 rounds.
- 1.1.3 gave none in the same 2,000. `test.sh` runs 60 of them.

## Tested

- On Linux, with stand-ins for the Mac-only parts: all 219 tests.
- 1.1.2 passed all 182 of its tests on the owner's Mac.

## Still to be tested on a Mac

- `bash test.sh` and `bash build.sh` for this version
- Command-Q straight after typing, and cancelling when a save fails
- Ejecting by hand and automatically, and a disk with two partitions
- The sidebar and notifications after a skipped file

# External Check 1.1.2

Fixes from the follow-up review of 1.1.1, the same day. The letters are the review's. Records from every earlier version
are upgraded and kept.

| | Finding | On the 1.1.1 code | Fix |
| --- | --- | --- | --- |
| A | A resumed check could count a damaged copy as a backup | Reproduced, for damaged and missing files | Every look at a file is numbered as it happens, whether or not it worked. Where a file has two records, the last look counts, not the newest check. |
| B | Accept All could approve contents that weren't seen the last time | Reproduced, for denied and changing files | A failed try is remembered beside the earlier result. Until the file is read again, it isn't used as a copy and can't be accepted. The original checksum is kept. |
| C | An empty comparison could give an all-clear | Reproduced | Files that couldn't be compared are counted and shown. "Every recorded file has a copy" appears only if there are none, and nothing is waiting to be recorded. |
| D | Start Over could stop with an error after one of two identical files was deleted | Reproduced. Continue also named the wrong file as moved | A file that was there at the same time as the missing one is a second copy, not where it went. If records are merged, reads still waiting use the merged one. |
| E | The stress test's stop flag wasn't safe | Agreed | It uses the locked control. |
| F | A disk could be asked to eject twice, and a second save could be overlooked | Agreed from the code | Each disk is asked once, however many of its drives are waiting. Everything using a drive is counted. |

With 200,000 files, memory peaked at 421 MB on Linux, up from 366 MB because more is remembered about each file.

## Tested

- On Linux, with stand-ins for the Mac-only parts: every engine and database test. The tests for A to D fail on 1.1.1.
- The rules behind F have their own tests. The window code compiles against stand-ins for Apple's frameworks.
- 1.1.1 passed all 148 of its tests on the owner's Mac.

## Still to be tested on a Mac

- `bash test.sh` and `bash build.sh` for this version
- Command-Q straight after typing, and cancelling when a save fails
- Ejecting by hand and automatically, and a disk with two partitions
- The sidebar and notifications after a skipped file

# External Check 1.1.1

Fixes from the code review of 1.1 on 27 December 2026. The numbers are the review's. Drives, notes and checksums from
1.0 and 1.1 are upgraded and kept.

| | Finding | On the 1.1 code | Fix |
| --- | --- | --- | --- |
| 1 | A run could show green despite skipped files | Reproduced | Skipped files, and folders that can't be opened, are recorded as not checked. The window, badge and notification all read the same record. A known problem stays until the file is read again. |
| 2 | Carrying on could forget a missing file | Reproduced | A file can only have moved to one that is there now with matching details. An update that changes no record stops the check and is undone. |
| 3 | Recovery advice could name an unreliable copy, or the same file | Reproduced | Files read wrongly once no longer count as copies. A file recorded twice goes by the newer record. Another disk is preferred, a copy on the same disk is labelled, and the date it was checked is shown. |
| 4 | Simultaneous database use could mix up numbers | Reproduced | Adding a row and reading its number is one step. Comparing drives works from a single snapshot. |
| 5 | A paused read could join two files | Reproduced | After a pause, the drive and the file are identified again. A different file is read from the start. A different drive stops the check with nothing saved. |
| 6 | Only One Copy could hide visible files | Reproduced | Hidden names are ruled out before a name is chosen. Drives with only some folders recorded are pointed out. Two partitions of one disk count as one. |
| 7 | Quitting at once could lose the last note | Agreed from the code | Quitting waits for saving to finish. If saving fails, you can choose not to quit. |
| 8 | Ejecting could affect another partition being checked | Agreed from the code | Anything busy on the same disk blocks an eject and is named. An automatic eject waits for it. |

Additional checks:

- **Partial checks:** a very small drive could have nothing read. Something is now always read, empty files get their
  turn, and the button's help says "a tenth of the data". Reproduced on 1.1.
- **Search:** a failed search now says so, instead of "Nothing found".
- **Large archives:** measured, not changed, apart from one temporary copy of the file list. With 200,000 files, memory
  peaked at 366 MB on Linux.

## Tested

- On Linux, with stand-ins for the Mac-only parts: every engine and database test, including a test for each of findings
  1 to 6 that fails on 1.1 and passes here, and tests of the saving and eject rules behind 7 and 8.
- The app's window code compiles against stand-ins for Apple's frameworks.

## Still to be tested on a Mac

- `bash test.sh` and `bash build.sh`
- Quitting with Command-Q straight after typing a note
- Ejecting by hand and automatically, and a disk with two partitions
- Finding which physical disk a drive is on, for real drives
- The sidebar and notifications after a skipped file
