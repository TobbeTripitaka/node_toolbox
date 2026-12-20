# Harvest: copying data off SmartSolo nodes

`smartsolo_copy.sh` (v2.2) copies the data from SmartSolo nodes connected over
USB into one backup folder and prints a quality check (QC). A node shows up as
a USB drive named with its 9-digit serial number, for example
`/Volumes/453021191`. It can also do the bench tasks between deployments:
check the settings, archive, wipe and program the nodes (see
[Bench tasks](#bench-tasks)).

It is plain bash and runs on macOS (including the default bash 3.2) and on
Linux. It needs no Python, and no `sudo`.

## Quick start

```bash
cd harvest
cp smartsolo_copy.conf.example smartsolo_copy.conf    # once; set out_path
./smartsolo_copy.sh -n --expect 12                     # dry run: what is found, what is new
./smartsolo_copy.sh    --expect 12                     # copy
./smartsolo_copy.sh    --expect 12 --check --no-copy   # settings of each node only
```

Always give `--expect N` with the number of nodes you connected. If fewer
are found, nothing is copied (see [Finding nodes](#finding-nodes)).

## Folder layout

```
out_path/
  453021191/
    20261116_173026/              first harvest: every file on the node
      seis00010.DLD ...
      DigiSolo.LOG
      _harvest_manifest.tsv
    20261120_101500/              later harvest: only files that are new or changed
      seis00011.DLD
      DigiSolo.LOG                (the log grew, so it is stored again)
      _harvest_manifest.tsv       lists ALL files on the node at that time
  453021636/
    ...
  _harvest_logs/
    harvest_20261120_101500.log   full screen output of every run
  qc_log.csv                      (if csv_path is set)
```

- A harvest folder is named after the time the run started
  (`YYYYmmdd_HHMMSS`). If the name already exists, `_2`, `_3` ... is added.
- A file counts as unchanged if an earlier harvest of the same node already
  has the same path with the same size and modification time. It is not
  copied again. With `--checksum` the contents are compared instead.
- New and changed files go into the new folder. Nothing is overwritten. When
  a log grows, both versions are kept.
- Every harvest folder has `_harvest_manifest.tsv`, with one row per file on
  the node: `path`, `size_bytes`, `mtime_unix`, `state` (`new` or
  `unchanged`), and `stored_in` (the folder that holds that version). The
  manifest is written even when nothing is new, so each harvest is fully
  documented.
- Old (v1) folders, `<serial>/` with files in it and `<serial>_YYYYmmdd_HHMMSS/`,
  count as earlier harvests. Nothing in them is moved or changed. For a node
  that only has an old folder, the first v2 harvest goes into a dated
  subfolder of `<serial>/`, next to the old files.
- To get the complete set of files of a node, take the manifest of its
  latest harvest: `stored_in` says where each file is. D43 notebook 01 reads
  this layout directly and keeps one copy of each file.
- `--legacy-layout` (or `layout=legacy`) gives the v1 behaviour: a full copy
  into `<serial>/`, or `<serial>_YYYYmmdd_HHMMSS/` if that exists.

## Safety

- **The nodes are only read, unless you give `--wipe` or `--program`.**
  Nodes that the script mounts itself are mounted read-only. `--wipe` and
  `--program` show a plan and change nothing until you type `yes` (see
  [Bench tasks](#bench-tasks)).
- **Nothing in `out_path` is overwritten or deleted.** Every harvest gets a
  new folder.
- **No half-finished harvests in the archive.** A harvest is first copied into
  `<stamp>.incomplete/`. It is renamed to `<stamp>/` only after every new file
  has been checked against the node (size and modification time; with
  `--checksum`, the contents too).
  - If the copy fails, or the run is interrupted (Ctrl-C, cable pulled), the
    folder stays `.incomplete`. It is never used as an earlier harvest, so the
    next run copies those files again.
  - Every run warns about `.incomplete` folders. Delete them by hand once a
    later harvest of that node is OK.
- **It does not start with nodes missing.** See below.
- **One run at a time.** A lock (`out_path/.smartsolo_copy.lock`) stops a
  second run writing to the same `out_path`. A lock left by a crashed run is
  removed automatically.
- **Other checks before copying:**
  - The script stops if `out_path` is on one of the nodes.
  - It checks there is room for the new data, plus 1 GB to spare. Nodes that
    do not fit are skipped (SKIP).
  - Nodes with files that cannot be read, or with no files at all, are
    skipped too.
- **Only nodes whose copy passed QC can be ejected, wiped or programmed.** A
  node with FAIL or SKIP status is left as it is, whatever the options say.
  See [Ejecting](#ejecting).
- **A node is wiped only if every file on it is in its latest finished
  harvest.** See [wipe](#wipe).
- **Bad settings stop the run** before anything happens: an unknown option, or
  a bad value in the config file (for example `eject=maybe`).
- Keep the data on the nodes until the QC says OK and the backup disk has been
  copied again.

## Finding nodes

Before anything is copied, the script makes sure it sees every node.

1. **Mount what the system missed.** It lists attached FAT/exFAT partitions on
   external drives whose label is a 9-digit serial, or whose label cannot be
   read yet. It mounts those read-only: `diskutil mount readOnly` on macOS,
   `udisksctl mount -o ro` on Linux.
   - A partition whose label was unreadable is kept only if it turns out to be
     a node. Other USB sticks are unmounted again and left alone.
2. **Retry.** A mount that fails is tried again every few seconds, for up to
   `--wait` seconds (default 60). Some nodes only mount after several
   attempts; the screen shows `attempt N` when they do.
   - If macOS is still running a file-system check (`fsck`) on a node, the
     script waits for it rather than interrupting it. This can take minutes for
     a full card that was not ejected cleanly.
3. **Check.** The script then compares what is mounted with what you said:
   - with `--expect N`: exactly N nodes must be mounted;
   - with `--drive ID`: every node you asked for must be mounted;
   - always: no node may be attached but still unmounted.

   If any check fails, the script prints what is missing and why, prints
   `NOT STARTED - nothing copied`, and stops with exit code 3. Reconnect the
   missing nodes and run again, or:
   - `--interactive` (`-i`): fix it without restarting. Reconnect the nodes,
     then press Enter to rescan, `s` to start, or `q` to quit. Starting with
     nodes still missing asks for confirmation.
   - `--allow-missing`: copy what was found anyway. It still warns, and exits
     with code 1.

`--no-scan` skips the mounting and waiting, and uses only what is already
mounted. The check against `--expect` and `--drive` still applies. A dry run
(`-n`) also mounts nodes (read-only) and shows the plan even when a check
fails, so you can see what is wrong.

### Nodes that never show up

If a node is not listed at all by `diskutil list external` (macOS) or
`lsblk` (Linux), the computer does not see it on the USB bus, and no script
can mount it. What usually helps:

- Reseat the node in its cable or cradle, and wait 10 to 20 s before
  connecting the next one.
- Use a powered USB hub, with fewer nodes per hub. Try `-j 1` if the hub drops
  nodes while copying.
- On macOS 13 or later on Apple silicon laptops, each new USB device must be
  allowed: answer "Allow accessory to connect?", or set System Settings >
  Privacy & Security > Allow accessories to connect to "Automatically when
  unlocked".
- Do not use the Finder on a node while it is mounting.

## Options

| Option | Meaning |
|---|---|
| `-o, --out PATH` | Output folder. Overrides the config file. |
| `-c, --config FILE` | Config file. Default: `./smartsolo_copy.conf`. |
| `--csv PATH` | Add one QC row per node to this CSV. |
| `-j, --jobs N` | Nodes copied at the same time. Default 4. |
| `-d, --drive ID` | Copy only this node. Can be repeated. If it is missing, the run does not start. |
| `-n, --dry-run` | Show the nodes, what is new, where it would go, and the plan of the bench tasks. Changes nothing on the nodes and writes nothing to `out_path`. |
| `--eject MODE` | At the end of the run: `auto` ejects every node whose copy is OK; `ask` lists them and asks first; `no` never ejects (default). |
| `-e` | Same as `--eject auto`. |
| `--volumes-root DIR` | Where drives are mounted. Default `/Volumes` (macOS); `/media/$USER`, `/run/media/$USER`, `/media`, `/mnt` (Linux). |
| `--expect N` | Number of nodes connected. If a different number is found, the run does not start. |
| `--allow-missing` | Start even if nodes are missing (warns, exit code 1). |
| `--wait SEC` | Keep mounting and rescanning for at most SEC seconds. Default 60. |
| `--no-scan` | Do not mount or wait. |
| `-i, --interactive` | Rescan by hand before starting: Enter = rescan, `s` = start, `q` = quit. |
| `--checksum` | Compare file contents instead of size and modification time. Slower. |
| `--legacy-layout` | v1 behaviour: full copy to `<serial>/` or `<serial>_YYYYmmdd_HHMMSS/`. |
| `--no-progress` | No progress line while copying. |
| `--no-copy` | Do not copy; only do the bench tasks given. |
| `--check` | Settings of each node, with flags. Read-only. |
| `--against FILE` | Also compare the nodes with this settings file. Implies `--check`. |
| `--check-csv PATH` | Add one row per node to this CSV. |
| `--archive` | Pack the latest finished harvest of each node into a checked `.tar.gz`. |
| `--archive-dest DIR` | Where archives go. Default `out_path/_archives`. |
| `--wipe` | Delete the data on nodes whose files are all in their latest harvest. |
| `--program FILE` | Check FILE and write it to the nodes as `sct_par.xml`. |
| `--yes` | Do not ask before `--wipe` or `--program` change the nodes. |
| `-h, --help` | Help. |

## Config file

Put the settings you always use in `smartsolo_copy.conf`, in the folder you
run the script from. Command-line options override it.

```ini
out_path=/Volumes/LaCie/MINIS/smart_solo_backup
csv_path=/Volumes/LaCie/MINIS/smart_solo_backup/qc_log.csv
jobs=4
eject=no            # auto, ask or no
scan=yes
wait=60
#expect=12          # usually better given on the command line for each batch
allow_missing=no
checksum=no
layout=dated
#volumes_root=/Volumes
progress=yes        # progress line while copying (only on a terminal)
check=no            # --check on every run
#against=/Volumes/LaCie/MINIS/next_survey.xml
#check_csv=/Volumes/LaCie/MINIS/smart_solo_backup/bench_log.csv
archive=no          # --archive on every run
#archive_dest=/Volumes/Archive
```

`wipe` and `program` cannot be set in the config file. Give them on the
command line each time.

`~` is expanded in paths. `yes`/`no` keys also accept `true`/`false` and
`1`/`0`.

## Examples

A batch of 12 nodes, ejecting the ones that copied OK straight away:

```bash
./smartsolo_copy.sh --expect 12 --eject auto
```

The same, but confirming before anything is ejected:

```bash
./smartsolo_copy.sh --expect 12 --eject ask
```

Nodes that are hard to mount: wait longer, and rescan by hand after
reseating the missing ones:

```bash
./smartsolo_copy.sh --expect 12 --wait 120 -i
```

Two particular nodes, one at a time, comparing file contents:

```bash
./smartsolo_copy.sh -d 453021191 -d 453021636 -j 1 --checksum
```

Copy, check the settings first, archive, then wipe the nodes that are fully
harvested and program them for the next deployment. You see the plan and
type `yes` before any node is changed:

```bash
./smartsolo_copy.sh --expect 12 --check --archive --wipe --program next_survey.xml --eject auto
```

Archive what is already in `out_path`, with no nodes connected:

```bash
./smartsolo_copy.sh --archive --no-copy
```

In another script, stopping if anything went wrong:

```bash
./smartsolo_copy.sh --expect 12 || { echo "check the output (exit $?)"; exit 1; }
```

## Bench tasks

The tasks of [smartsolo_bench.py](#bench-tasks-smartsolo_benchpy) are also
options of the copy script. They follow the same rules; see that section for
the details of each check. In one run the order is:

1. find nodes,
2. `--check`,
3. copy and QC (skipped with `--no-copy`),
4. `--archive`,
5. `--wipe`,
6. `--program`,
7. eject.

- `--check --no-copy` only shows the settings of the nodes. It changes
  nothing (it still writes the run log).
- `--archive`, `--wipe` and `--program` also work with `--no-copy`, using the
  harvests already in `out_path`. A node is then wiped only if its latest
  harvest still covers every file on it.
- `--archive --no-copy` on its own needs no nodes: it packs the latest
  harvest of every node in `out_path`, or of the ones given with `-d`.
- Nodes with FAIL or SKIP in this run are not archived, wiped or programmed.
- The settings files given with `--program` and `--against` are checked
  before anything else. An invalid file stops the run (exit code 2).
- `--wipe` and `--program` print one plan for both, then ask you to type
  `yes`. `-n` shows the plan only. `--yes` skips the question. Without a
  terminal and without `--yes`, no node is changed.
- In a dry run that also copies, the wipe plan assumes the copy will be OK.
- **Read-only nodes.** Nodes that the script mounted itself are read-only.
  Before wiping or programming, such a node is unmounted and mounted again
  read-write: `diskutil unmount` and `diskutil mount` on macOS, `udisksctl
  unmount` and `udisksctl mount` on Linux. No `sudo` is needed. Nodes that are
  already writable are left mounted as they are. A node that cannot be made
  writable is reported as FAIL and not changed.
- The old `sct_par.xml` is saved to `out_path/_sct_par_backups/` as
  `<serial>_<run time>_sct_par.xml`. Archives go to `out_path/_archives/`
  (or `--archive-dest`). An archive is read back by unpacking it into a
  temporary folder next to it, so that disk needs room for one more copy of
  the harvest for a moment.
- After `--wipe` or `--program`, nodes that are OK are ejected as usual with
  `--eject`. With `--no-copy`, every node without a failed task counts as OK.

## Ejecting

Ejecting happens at the end of the run, and only for nodes whose status is
OK. Nodes with FAIL or SKIP are always left mounted so you can check them.

| Mode | What happens |
|---|---|
| `--eject no` | Nothing is ejected. This is the default. |
| `--eject auto` (or `-e`) | Every OK node is ejected straight away. Unplug them once the script says `They can be unplugged`. |
| `--eject ask` | The OK nodes are listed and you choose: `a` = eject all, `o` = one by one (y/N for each), `n` or Enter = none. |

- `ask` needs a terminal. If the script runs from another script or a
  scheduler, it warns and ejects nothing.
- Nothing is ejected in a dry run.
- A failed eject is reported (`EJECT FAILED`), and the script exits with
  code 1. Eject that node by hand.
- In the config file, `eject=auto|ask|no`. The old `eject=yes` still works and
  means `auto`.

## Output

```
Finding nodes (mount attached ones read-only, retry for up to 60s) ...
  mounted (read-only)  453021191  (/dev/disk4s1, attempt 1)
  [  7s] mounted: 11 of 12 expected, not mounted yet: 1
  mounted (read-only)  453021636  (/dev/disk9s1, attempt 3)
  [ 20s] mounted: 12 of 12 expected

NODE         FILES    NEW    NEW_SIZE  EARLIER ACTION       DESTINATION
453021191      214      3    48.20 MB        1 copy         453021191/20261120_101500
453021636      214      0         0 B        1 manifest     453021636/20261120_101500
...
==================================== QC SUMMARY ====================================
NODE        STATUS   FILES     NEW UNCHANGED    NEW_SIZE  FILE TYPES
453021191   OK         214       3       211    48.20 MB  DLD:212;LOG:1;ini:1
453021636   OK         214       0       214         0 B  DLD:212;LOG:1;ini:1
            -> nothing new since the last harvest (manifest only)
```

(The numbers are illustrative.) `EARLIER` is the number of earlier harvests
of that node that were found. `manifest` means nothing is new, so only the
file list is written.

While copying, a terminal also shows one progress line that is updated every
second:

```
[#########-----------]  45%  8.3 GB of 18.3 GB  nodes 5/12  41.2 MB/s  ETA 4:02
```

It counts the data in the `.incomplete` folders. It is not written to the
run log, and it is not shown when the output goes to a file or another
program. `--no-progress` turns it off.

### QC status

| Status | Meaning |
|---|---|
| `OK` | Every new file was copied and checked. The folder is final (`<stamp>/`). |
| `FAIL` | The copy failed or could not be checked. The folder stays `<stamp>.incomplete/`, and the last error lines are shown. |
| `SKIP` | Not copied: not enough free space, unreadable files, or an empty node. |

Files the operating system puts on USB drives (`.Spotlight-V100`,
`.fseventsd`, `.Trashes`, `.TemporaryItems`, `System Volume Information`,
`.DS_Store`, `._*`) are neither copied nor counted.

### QC CSV

One row per node and run:

```
run_time,drive_id,source,destination,status,note,src_files,new_files,unchanged_files,src_bytes,new_bytes,duration_s,method,file_types
```

### Exit codes

| Code | Meaning |
|---|---|
| 0 | All nodes OK (and ejected, if asked). |
| 1 | Some nodes skipped, flagged by `--check` or refused by `--wipe`/`--program`, nothing confirmed, an eject failed, or started with `--allow-missing` while nodes were missing. |
| 2 | At least one FAIL (copy, archive, wipe or program), all nodes refused, an invalid settings file, or an error in the options. |
| 3 | Not started: nodes missing or not mounted, or none found. Nothing copied. |
| 4 | Another run is writing to the same `out_path`. |

## Notes

- **Timestamps.** FAT/exFAT cards store local time. If the computer's time
  zone changed since the last harvest, files can look changed. They are then
  copied again, which is safe but wastes space. Use `--checksum`, or keep
  the harvest computer on one time zone (UTC).
- **Copy tools.** Copying uses `rsync -a --files-from` (never `--delete`),
  or `cp -p` if `rsync` is missing.
- **Mounting.** Uses `diskutil` on macOS and `lsblk`/`udisksctl` on Linux.
  Without `udisksctl`, Linux nodes must be mounted by the desktop or by hand.
- **Ejecting.** Uses `diskutil eject` on macOS; `udisksctl` unmount and
  power-off, or `umount`, on Linux.

## Bench tasks: smartsolo_bench.py

`smartsolo_bench.py` (v0.1) does the bench work between deployments. It is a
single Python file that needs Python 3.8 or newer and nothing else (no
ObsPy, no pandas), so it runs on the same field laptop as `smartsolo_copy.sh`.
The same tasks are options of `smartsolo_copy.sh` (`--check`, `--archive`,
`--wipe`, `--program`; see [Bench tasks](#bench-tasks)), with the same rules.
Use the Python tool for nodes given as paths, or when you do not copy.

Nodes are given as paths (`/Volumes/453021191 ...`), or with
`--volumes-root [DIR]` every folder named with a 9-digit serial is used
(default `/Volumes` on macOS, `/media/$USER` ... on Linux). The tool does not
mount or eject; use `smartsolo_copy.sh` or the operating system for that.

| Command | Changes nodes | What it does |
|---|---|---|
| `check` | no | Settings summary per node and checks before a deployment |
| `archive` | no | Packs a verified harvest into one `.tar.gz` with checksums |
| `program` | yes | Copies a checked settings file to nodes as `sct_par.xml` |
| `wipe` | yes | Deletes the data on nodes that are fully harvested |

`program` and `wipe` print a plan and ask you to type `yes`. `-n` shows the
plan only; `--yes` skips the question (for scripts). Without a terminal and
without `--yes`, nothing is changed.

### check

```bash
python3 smartsolo_bench.py check --volumes-root
python3 smartsolo_bench.py check --volumes-root --against next_survey.xml --csv bench_log.csv
```

One row per node: serial, firmware, device type, script name, output format
(DLD or MiniSEED), sample rate, gains in `sct_par.xml` and in the last
power-up of `DigiSolo.LOG`, and start time. A node is flagged when:

- the gain in `sct_par.xml` differs from the gain the log says the node
  recorded with (the log is what applies to the data),
- its channels have different gains,
- the device type in the settings file and the log disagree,
- a setting (script, sample rate, start, output format, filters, GPS mode)
  differs from the majority of the batch, or
- with `--against FILE`, a setting or gain differs from that file.

### archive

```bash
python3 smartsolo_bench.py archive -o /Volumes/LaCie/smart_solo_backup --all
python3 smartsolo_bench.py archive -o /Volumes/LaCie/smart_solo_backup -s 453021191 --dest /Volumes/Archive
```

Takes the latest finished harvest of each node (its `_harvest_manifest.tsv`
says which harvest folder holds each file), and writes
`<serial>_<harvest stamp>.tar.gz` to `<out>/_archives/` (or `--dest`). The
archive contains every file, the manifest and `SHA256SUMS`. It is written as
`.part`, read back and checked against the checksums, and only then renamed.
Existing archives are never overwritten. The archives are plain `.tar.gz`
files; `sha256sum -c SHA256SUMS` checks an unpacked copy.

### program

```bash
python3 smartsolo_bench.py program next_survey.xml --volumes-root -n     # check only
python3 smartsolo_bench.py program next_survey.xml --volumes-root --backup-dir sct_par_backups
```

The settings file is checked first. Errors stop everything:

- well-formed XML with a `<script_Information>` root, no duplicate or nested
  tags, at most 64 KB;
- `script_file_name`, `device_type`, `ChNumber`, `Sample_Rate`, `begin_Day`
  (YYYY/MM/DD), `begin_time` and `end_time` (HH,MM,SS) present and valid;
- `ChNumber` matches the device type (a "3C" type has 3 channels), and every
  channel has a type and a gain between 0 and 36 dB.

Warnings (shown, but not blocking): gains that are not a multiple of 6 dB or
differ between channels, an unusual sample rate, an unclear
`MiniSeed_Output_Mode`, non-ASCII characters.

Each node must report exactly the same `device_type` as the file (from its
`sct_par.xml`, `SCT_INT.XML` or log); other nodes are refused. The old
`sct_par.xml` is copied to `--backup-dir` as `<serial>_<time>_sct_par.xml`,
the new file is written to a temporary name, renamed, and read back.

### wipe

```bash
python3 smartsolo_bench.py wipe --volumes-root -o /Volumes/LaCie/smart_solo_backup -n
python3 smartsolo_bench.py wipe --volumes-root -o /Volumes/LaCie/smart_solo_backup --checksum
```

Deletes every file on the node except `device.ini`, `sct_par.xml` and
`sct_par_b.xml` in its top folder (change with `--keep`), then removes empty
folders. Folders managed by the operating system are left alone.

A node is only wiped if **every** file to be deleted is in the latest
finished harvest of that node in `-o` (the `out_path` of `smartsolo_copy.sh`):

- the file is listed in that harvest's `_harvest_manifest.tsv`,
- the stored copy exists and has the same size, and
- the file on the node still has the size and modification time recorded at
  the harvest, or, with `--checksum`, the same content as the stored copy.

Anything recorded after the last harvest, a missing copy, or an
`.incomplete` harvest means the node is refused and listed with the reason.
Run `smartsolo_copy.sh` again and repeat. `--out` on the node itself is
refused. Keep a second copy of the backup disk before wiping.

### Exit codes

| Code | Meaning |
|---|---|
| 0 | All OK. |
| 1 | Some nodes flagged, refused or skipped, or nothing confirmed. |
| 2 | Errors: an invalid settings file, failed writes, or all nodes refused. |
| 3 | No nodes found. |

DumbSolo (<https://github.com/filefolder/DumbSolo>) offers the same bench
tasks in a desktop GUI; the checks for settings files follow the same rules.
