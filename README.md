# Car USB stick prep

Prepares a USB stick for an older car head unit (written for a Ford Focus) on Windows:

1. Checks for ffmpeg and offers to install it with `winget` (package `Gyan.FFmpeg`).
2. Lets you pick a USB drive, with safety checks (see below).
3. Warns if the stick is USB 3.x. Older head units are sometimes picky about those.
4. Scans the files and marks audio the car can't play for conversion to MP3 (default) or AAC.
   It checks the codec, not just the extension: ALAC in `.m4a`, 24-bit/96 kHz `.wav`, HE-AAC
   and WMA Pro/Lossless get converted too.
5. If the stick isn't **FAT32 on an MBR partition table**, it backs everything up, verifies
   the backup, converts, reformats and copies everything back **in sorted order**.
   Otherwise it converts in place and moves the originals to the work folder.

## Usage

Double-click `Prepare-CarUsb.bat`. It asks for admin rights, which formatting needs.

Try a dry run first. It shows the plan and changes nothing:

```
Prepare-CarUsb.bat -AnalyzeOnly
```

Or from PowerShell: `.\Prepare-CarUsb.ps1 -AnalyzeOnly`. See `Get-Help .\Prepare-CarUsb.ps1 -Detailed` for all options.

| Option | Default | |
|---|---|---|
| `-TargetFormat mp3\|aac` | asks (MP3 suggested) | Format for converted files |
| `-Bitrate 192k` | `256k` | Constant bitrate for converted files |
| `-KeepFormats mp3,wma` | `mp3,wma,aac,wav` | Formats the car plays. Anything else gets converted |
| `-ForceReformat` | | Reformat even if already FAT32/MBR, e.g. to fix track order |
| `-MaxPartitionGB 16` | `32` | Size of the new FAT32 partition |
| `-WorkDir D:\tmp` | `%USERPROFILE%\CarUsbPrep` | Backups, converted files, log |
| `-KeepJunk` | | Keep `._*`, `.DS_Store`, `Thumbs.db` etc. |
| `-Jobs 4` | CPU cores | Parallel conversions |
| `-AllowLargeOrFixedDisk` | | Allow disks over 128 GB or reporting as HDD/SSD |

## Safety

- Only disks on the USB bus are listed. A disk can't be picked if it holds Windows or the
  page file, holds the work folder, is offline or read-only, is larger than 128 GB, or
  reports itself as an HDD/SSD. The last two can be overridden with a command-line switch,
  never from a prompt.
- Before a reformat you have to type `FORMAT <letter>`. The prompt shows the disk's name,
  size, serial and every partition, including the ones that won't be backed up.
- Nothing is erased until a backup exists and has been checked file by file. Right before
  wiping, the script re-reads the disk and aborts if its serial, ID or size changed.
- Conversion happens **before** the reformat. The script also checks that everything will
  fit in the new partition before wiping anything.
- The work folder is never deleted automatically. Delete it once the stick works in the car.

## If the car still won't play the stick

- **Not recognised at all:** try a smaller partition (`-ForceReformat -MaxPartitionGB 16`, or 8/4).
  Also try a USB 2.0 stick.
- **Tracks out of order:** many units play in the order files were written, not by name. Run
  with `-ForceReformat` to rewrite everything sorted.
- **AAC/WMA/WAV files skipped:** drop that format from `-KeepFormats` so those files get
  converted to MP3.
- **Folders missing:** older units often limit files per folder (255 is common) and folder
  depth (around 8 levels). The plan warns when you're over those.

## Notes and limitations

- Converted files are 44.1 kHz stereo CBR with ID3v2.3 + ID3v1 tags and no embedded cover
  art, the combination old units handle best.
- Existing MP3s are left untouched. If their tags show up as "Unknown", they may be ID3v2.4,
  which older units can't read. This script doesn't rewrite those tags.
- Playlists (`.m3u` etc.) aren't updated when the files they list are renamed by conversion.
- FAT32 can't hold files over 4 GB. Such files stay in the backup and are listed in the plan.
- Windows won't format FAT32 partitions over 32 GB, so on bigger sticks the rest of the
  space stays unused. Old head units usually don't handle more than that anyway.
- If Windows refuses to create the new partition (e.g. "Not enough available capacity"),
  the script refreshes Windows' disk cache and retries. If that still fails, it uses
  `diskpart` on the already wiped stick. Either way, the disk layout is written to the log
  (`log.txt` in the work folder).
