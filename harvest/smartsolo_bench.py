#!/usr/bin/env python3
"""
smartsolo_bench.py  v0.1  -  bench tasks for SmartSolo nodes between deployments

Python standard library only (3.8+). The same tasks are options of
smartsolo_copy.sh (--check, --archive, --wipe, --program), with the same rules;
this tool is for nodes given as paths, or when nothing is copied.

  check    Read-only. Summarise the settings on each node (sct_par.xml,
           DigiSolo.LOG, device.ini) and flag problems: gains that differ
           between sct_par.xml and the log, channels with different gains,
           nodes whose settings differ from the rest of the batch, and, with
           --against FILE, nodes whose settings differ from an intended file.
  archive  Pack the complete, verified harvest of a node into one .tar.gz
           with a SHA-256 checksum for every file, then verify the archive.
  program  Validate a settings file and copy it onto nodes as sct_par.xml.
           Refuses nodes of another device type, backs up the old file,
           writes atomically and reads the file back.
  wipe     Delete the data on nodes, keeping device.ini and the settings
           files. A node is only wiped if every file on it is in the latest
           verified harvest in --out (same size and modification time, and a
           stored copy of the same size). With --checksum the contents are
           compared instead.

Nodes are given as paths (mount points or folders), or found under
--volumes-root as folders named with a 9-digit serial. Mounting and ejecting
are left to smartsolo_copy.sh and the operating system.

program and wipe change the nodes. Both show a plan and ask for confirmation
(type "yes"); -n / --dry-run shows the plan only, and --yes skips the
question (for scripts). See README.md (harvest) for details.

Exit codes: 0 OK, 1 some nodes skipped or warnings, 2 errors or refused,
3 no nodes found.
"""
from __future__ import annotations

import argparse
import csv
import datetime as dt
import hashlib
import io
import os
import platform
import re
import shutil
import sys
import tarfile
import xml.etree.ElementTree as ET
from pathlib import Path

VERSION = "0.1"
MANIFEST = "_harvest_manifest.tsv"
INCOMPLETE = ".incomplete"

EXIT_OK, EXIT_WARN, EXIT_FAIL, EXIT_NONODES = 0, 1, 2, 3

# Files and folders the operating system puts on USB drives (same list as smartsolo_copy.sh).
OS_DIRS = {".Spotlight-V100", ".fseventsd", ".Trashes", ".TemporaryItems",
           ".DocumentRevisions-V100", "System Volume Information"}
OS_FILES = {".DS_Store"}

# Kept on the node when wiping (top folder only, case-insensitive).
WIPE_KEEP = ("device.ini", "sct_par.xml", "sct_par_b.xml")

# Settings file (sct_par.xml) checks.
SCT_ROOT = "script_Information"
SCT_MAX_BYTES = 64 * 1024
SCT_REQUIRED = ("script_file_name", "device_type", "ChNumber", "Sample_Rate",
                "begin_Day", "begin_time", "end_time")
USUAL_RATES_HZ = (50, 100, 125, 200, 250, 500, 1000, 2000, 4000)
# Settings compared across a batch and against --against FILE.
COMPARE_TAGS = ("script_file_name", "device_type", "ChNumber", "Sample_Rate",
                "begin_Day", "begin_time", "end_time", "MiniSeed_Output_Mode",
                "Low_Cut_Filter", "Anti_Alias_Filter", "GPS_Mode")

SERIAL_RE = re.compile(r"^\d{9}$")
STAMP_RE = re.compile(r"^\d{8}_\d{6}(_\d+)?$")


# ----------------------------------------------------------------------------- helpers

def human(n: float) -> str:
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if abs(n) < 1024 or unit == "TB":
            return f"{n:.0f} {unit}" if unit == "B" else f"{n:.2f} {unit}"
        n /= 1024
    return f"{n:.2f} TB"


def ci_file(folder: Path, name: str) -> Path | None:
    """File `name` in `folder`, ignoring case (FAT cards differ between firmware)."""
    try:
        for p in folder.iterdir():
            if p.name.lower() == name.lower() and p.is_file():
                return p
    except OSError:
        pass
    return None


def node_files(root: Path) -> list[Path]:
    """Every regular file below root, without OS junk, sorted (like list_files in the copy script)."""
    out = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if d not in OS_DIRS)
        for f in sorted(filenames):
            if f in OS_FILES or f.startswith("._") or f == MANIFEST:
                continue
            p = Path(dirpath) / f
            if p.is_file() and not p.is_symlink():
                out.append(p)
    return out


def sha256(path: Path, bufsize: int = 1 << 20) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(bufsize), b""):
            h.update(chunk)
    return h.hexdigest()


def same_content(a: Path, b: Path, bufsize: int = 1 << 20) -> bool:
    try:
        if a.stat().st_size != b.stat().st_size:
            return False
        with open(a, "rb") as fa, open(b, "rb") as fb:
            while True:
                x, y = fa.read(bufsize), fb.read(bufsize)
                if x != y:
                    return False
                if not x:
                    return True
    except OSError:
        return False


def confirm(question: str, assume_yes: bool) -> bool:
    if assume_yes:
        return True
    if not sys.stdin.isatty():
        print("No terminal to confirm on: nothing changed. Use --yes in scripts.")
        return False
    try:
        return input(f"{question} Type 'yes' to continue: ").strip().lower() == "yes"
    except EOFError:
        return False


# ----------------------------------------------------------------------------- nodes

class Node:
    """One node: a mount point or a folder with the files of one node."""

    def __init__(self, path: Path):
        self.path = Path(path)
        self.device_ini: dict = {}
        self.sct: dict = {}            # sct_par.xml tags
        self.sct_error = ""
        self.log: dict = {}            # last power-up in DigiSolo.LOG: device_type, gains
        self._read()

    @property
    def serial(self) -> str:
        sn = self.device_ini.get("sn", "")
        if sn:
            return sn
        return self.path.name if SERIAL_RE.match(self.path.name) else "?"

    @property
    def firmware(self) -> str:
        return self.device_ini.get("firmwareVersion", "")

    @property
    def device_type(self) -> str:
        """Device type from sct_par.xml, else SCT_INT.XML, else the log."""
        return (self.sct.get("device_type") or self.log.get("device_type") or "").strip()

    def looks_like_node(self) -> bool:
        return bool(self.device_ini) or ci_file(self.path, "DigiSolo.LOG") is not None

    def _read(self):
        ini = ci_file(self.path, "device.ini")
        if ini:
            try:
                for line in ini.read_text(errors="replace").splitlines():
                    if "=" in line:
                        k, v = line.split("=", 1)
                        self.device_ini[k.strip()] = v.strip()
            except OSError:
                pass
        sct = ci_file(self.path, "sct_par.xml") or ci_file(self.path, "SCT_INT.XML")
        if sct:
            try:
                self.sct = parse_sct(sct.read_bytes())
            except (OSError, ValueError) as e:
                self.sct_error = f"{sct.name}: {e}"
        log = ci_file(self.path, "DigiSolo.LOG")
        if log:
            self.log = read_log_settings(log)


def find_nodes(paths: list[str], volumes_root: str | None) -> list[Node]:
    cand: list[Path] = [Path(p) for p in paths]
    if volumes_root:
        root = Path(volumes_root)
        if root.is_dir():
            cand += sorted(p for p in root.iterdir() if p.is_dir() and SERIAL_RE.match(p.name))
    nodes, seen = [], set()
    for p in cand:
        if not p.is_dir():
            print(f"WARNING: {p} is not a folder - ignored", file=sys.stderr)
            continue
        key = p.resolve()
        if key in seen:
            continue
        seen.add(key)
        n = Node(p)
        if n.looks_like_node():
            nodes.append(n)
        else:
            print(f"WARNING: {p} has no device.ini or DigiSolo.LOG - not a node, ignored", file=sys.stderr)
    return nodes


def default_volumes_root() -> str | None:
    if platform.system() == "Darwin":
        return "/Volumes"
    user = os.environ.get("USER", "")
    for r in (f"/media/{user}", f"/run/media/{user}", "/media", "/mnt"):
        if os.path.isdir(r):
            return r
    return None


# ----------------------------------------------------------------------------- settings files

def parse_sct(raw: bytes) -> dict:
    """Flat {tag: text} of a settings file. Raises ValueError if it is not one."""
    text = raw.decode("utf-8-sig", errors="strict").strip()
    root = ET.fromstring(text)
    if root.tag != SCT_ROOT:
        raise ValueError(f"root element is <{root.tag}>, expected <{SCT_ROOT}>")
    return {c.tag: (c.text or "").strip() for c in root}


def read_log_settings(path: Path) -> dict:
    """Device type and channel gains of the LAST power-up recorded in DigiSolo.LOG."""
    out: dict = {"gains": {}}
    try:
        lines = path.read_text(errors="replace").splitlines()
    except OSError:
        return out
    dev, gains = None, {}
    for line in lines:
        s = line.strip()
        m = re.match(r"Device Type\s*=\s*(.+)$", s, re.I)
        if m:
            dev, gains = m.group(1).strip(), {}      # a new power-up section starts
            continue
        m = re.match(r"Channel\s*(\d+)\s*Gain\s*=\s*(-?\d+)", s, re.I)
        if m:
            gains[int(m.group(1))] = int(m.group(2))
    if dev:
        out["device_type"] = dev
    out["gains"] = gains
    return out


def sample_rate_hz(p: dict) -> float | None:
    """<Sample_Rate> is the sample interval in units of 10 microseconds."""
    try:
        v = int(p["Sample_Rate"])
        return 1e5 / v if v > 0 else None
    except (KeyError, ValueError):
        return None


def channel_count(p: dict) -> int:
    try:
        return int(p.get("ChNumber", 0))
    except ValueError:
        return 0


def sct_gains(p: dict) -> dict:
    out = {}
    for n in range(1, channel_count(p) + 1):
        try:
            out[n] = int(p[f"Channel_{n}_Gain"])
        except (KeyError, ValueError):
            pass
    return out


def output_format(p: dict) -> str:
    mode = p.get("MiniSeed_Output_Mode")
    return {"1": "MiniSEED", "0": "DLD"}.get(mode or "", "DLD (default)" if mode in (None, "") else f"? ({mode})")


def validate_settings(path: Path) -> tuple[bytes, dict, list[str], list[str]]:
    """Check a settings file before it is copied to nodes.
    Returns (raw bytes, tags, errors, warnings). Do not use the file if errors is non-empty."""
    errors: list[str] = []
    warnings: list[str] = []
    try:
        raw = path.read_bytes()
    except OSError as e:
        return b"", {}, [f"cannot read: {e}"], []
    if not raw.strip():
        return raw, {}, ["file is empty"], []
    if len(raw) > SCT_MAX_BYTES:
        return raw, {}, [f"file is {len(raw)} bytes - too large for a settings file"], []
    try:
        text = raw.decode("utf-8-sig")
    except UnicodeDecodeError:
        return raw, {}, ["not a text file"], []
    if any(ord(c) > 127 for c in text):
        warnings.append("contains non-ASCII characters")
    try:
        root = ET.fromstring(text.strip())
    except ET.ParseError as e:
        return raw, {}, [f"not well-formed XML: {e}"], warnings
    if root.tag != SCT_ROOT:
        return raw, {}, [f"root element is <{root.tag}>, expected <{SCT_ROOT}>"], warnings
    p: dict = {}
    for c in root:
        if len(c):
            errors.append(f"<{c.tag}> has nested elements")
        if c.tag in p:
            errors.append(f"<{c.tag}> appears more than once")
        p[c.tag] = (c.text or "").strip()
    for tag in SCT_REQUIRED:
        if not p.get(tag):
            errors.append(f"<{tag}> missing or empty")
    if errors:
        return raw, p, errors, warnings

    nch = channel_count(p)
    if not 1 <= nch <= 4:
        errors.append(f"<ChNumber> = {p['ChNumber']!r}, expected 1 to 4")
    m = re.search(r"(\d)C\b", p["device_type"], re.I)
    if m and nch and int(m.group(1)) != nch:
        errors.append(f"<ChNumber> = {nch}, but device type '{p['device_type']}' has {m.group(1)} channel(s)")
    for n in range(1, nch + 1):
        for tag in (f"Channel_{n}_type", f"Channel_{n}_Gain"):
            if not p.get(tag):
                errors.append(f"<{tag}> missing (ChNumber = {nch})")
    for n, g in sct_gains(p).items():
        if not 0 <= g <= 36:
            errors.append(f"<Channel_{n}_Gain> = {g} dB, expected 0 to 36")
        elif g % 6:
            warnings.append(f"<Channel_{n}_Gain> = {g} dB is not one of 0, 6, ..., 36")
    if len(set(sct_gains(p).values())) > 1:
        warnings.append("channel gains differ")
    hz = sample_rate_hz(p)
    if hz is None:
        errors.append(f"<Sample_Rate> = {p['Sample_Rate']!r} is not a positive whole number")
    elif round(hz, 6) not in USUAL_RATES_HZ:
        warnings.append(f"<Sample_Rate> = {p['Sample_Rate']} gives {hz:g} Hz, which is unusual")
    if p.get("MiniSeed_Output_Mode", "") not in ("", "0", "1"):
        warnings.append(f"<MiniSeed_Output_Mode> = {p['MiniSeed_Output_Mode']!r}, expected 0 (DLD) or 1 (MiniSEED)")
    try:
        dt.datetime.strptime(p["begin_Day"], "%Y/%m/%d")
    except ValueError:
        errors.append(f"<begin_Day> = {p['begin_Day']!r} is not YYYY/MM/DD")
    for tag in ("begin_time", "end_time"):
        try:
            dt.datetime.strptime(p[tag], "%H,%M,%S")
        except ValueError:
            errors.append(f"<{tag}> = {p[tag]!r} is not HH,MM,SS")
    return raw, p, errors, warnings


def settings_summary(p: dict) -> str:
    hz = sample_rate_hz(p)
    gains = ", ".join(str(g) for g in sct_gains(p).values()) or "?"
    return "\n".join([
        f"  Script:        {p.get('script_file_name', '?')}",
        f"  Device type:   {p.get('device_type', '?')}",
        f"  Output format: {output_format(p)}",
        f"  Channels:      {p.get('ChNumber', '?')}, gain {gains} dB",
        f"  Sample rate:   {hz:g} Hz" if hz else "  Sample rate:   ?",
        f"  Start:         {p.get('begin_Day', '?')} {p.get('begin_time', '?').replace(',', ':')}",
    ])


# ----------------------------------------------------------------------------- harvests (out_path)

def harvest_folders(out: Path, serial: str) -> list[Path]:
    """Finished dated harvest folders of a node, oldest first (never *.incomplete)."""
    base = out / serial
    if not base.is_dir():
        return []
    return sorted(p for p in base.iterdir() if p.is_dir() and STAMP_RE.match(p.name)
                  and (p / MANIFEST).is_file())


def read_manifest(path: Path) -> dict[str, dict]:
    """{relative path: {size, mtime, stored_in}} from a _harvest_manifest.tsv."""
    rows: dict[str, dict] = {}
    with open(path, newline="") as fh:
        lines = [ln for ln in fh if not ln.startswith("#")]
    for r in csv.DictReader(lines, delimiter="\t"):
        try:
            rows[r["path"]] = dict(size=int(r["size_bytes"]), mtime=int(float(r["mtime_unix"])),
                                   stored_in=r["stored_in"])
        except (KeyError, ValueError, TypeError):
            continue
    return rows


def latest_manifest(out: Path, serial: str) -> tuple[Path | None, dict]:
    folders = harvest_folders(out, serial)
    if not folders:
        return None, {}
    m = folders[-1] / MANIFEST
    return m, read_manifest(m)


def stored_copy(out: Path, row: dict, rel: str) -> Path:
    return out / row["stored_in"] / rel


# ----------------------------------------------------------------------------- check

def cmd_check(args) -> int:
    nodes = find_nodes(args.paths, args.volumes_root)
    if not nodes:
        print("No nodes found.")
        return EXIT_NONODES
    want: dict = {}
    if args.against:
        _, want, errs, _ = validate_settings(Path(args.against))
        if errs:
            print(f"ERROR: {args.against} is not a valid settings file:")
            for e in errs:
                print(f"  - {e}")
            return EXIT_FAIL

    # most common value of each compared setting = what the batch "should" be
    # a setting held by more than half of the nodes is what the batch "should" be;
    # settings without such a majority are reported once for the whole batch
    majority: dict = {}
    split: list[str] = []
    for tag in COMPARE_TAGS:
        vals = [n.sct.get(tag) for n in nodes if n.sct.get(tag) is not None]
        if not vals or len(set(vals)) == 1:
            continue
        top = max(set(vals), key=vals.count)
        if 2 * vals.count(top) > len(vals):
            majority[tag] = top
        else:
            split.append(f"{tag} ({', '.join(sorted(set(vals)))})")

    rows, n_flag = [], 0
    for n in nodes:
        flags = []
        if n.sct_error:
            flags.append(n.sct_error)
        if not n.sct:
            flags.append("no settings file")
        sg = sct_gains(n.sct)
        lg = {c: g for c, g in n.log.get("gains", {}).items() if not sg or c in sg}
        if len(set(sg.values())) > 1:
            flags.append(f"channel gains differ in settings {sorted(sg.values())}")
        diff = {ch: (sg[ch], lg[ch]) for ch in sg if ch in lg and sg[ch] != lg[ch]}
        if diff:
            flags.append("gain in sct_par.xml differs from log: "
                         + ", ".join(f"ch{c} {a}/{b} dB" for c, (a, b) in diff.items())
                         + " (the log is what the node recorded with)")
        if n.sct.get("device_type") and n.log.get("device_type") and \
                n.sct["device_type"].strip() != n.log["device_type"].strip():
            flags.append(f"device type differs: settings '{n.sct['device_type']}', log '{n.log['device_type']}'")
        if len(nodes) > 1:
            odd = [t for t in COMPARE_TAGS if t in majority and n.sct.get(t) not in (None, majority[t])]
            if odd:
                flags.append("differs from batch: " + ", ".join(f"{t}={n.sct.get(t)}" for t in odd))
        if want:
            off = [t for t in COMPARE_TAGS + tuple(f"Channel_{c}_Gain" for c in range(1, 5))
                   if want.get(t) is not None and n.sct.get(t) != want.get(t)]
            if off:
                flags.append("differs from " + Path(args.against).name + ": "
                             + ", ".join(f"{t}={n.sct.get(t)} (want {want[t]})" for t in off))
        n_flag += bool(flags)
        hz = sample_rate_hz(n.sct)
        rows.append(dict(
            serial=n.serial, firmware=n.firmware, device_type=n.device_type,
            script=n.sct.get("script_file_name", ""), output=output_format(n.sct) if n.sct else "",
            sample_rate_hz=f"{hz:g}" if hz else "", gains_db="/".join(str(g) for g in sg.values()),
            log_gains_db="/".join(str(g) for g in lg.values()),
            start=f"{n.sct.get('begin_Day', '')} {n.sct.get('begin_time', '').replace(',', ':')}".strip(),
            status="FLAG" if flags else "OK", notes="; ".join(flags), path=str(n.path)))

    cols = ("serial", "firmware", "device_type", "script", "output", "sample_rate_hz",
            "gains_db", "log_gains_db", "start", "status")
    width = {c: max(len(c), *(len(r[c]) for r in rows)) for c in cols}
    print("  ".join(c.upper().ljust(width[c]) for c in cols))
    for r in rows:
        print("  ".join(r[c].ljust(width[c]) for c in cols))
        if r["notes"]:
            print(f"    -> {r['notes']}")
    if split:
        print("\nSettings that differ across the batch with no majority: " + "; ".join(split))
    print(f"\n{len(nodes)} node(s), {n_flag} flagged.")
    if args.csv:
        new = not Path(args.csv).exists()
        with open(args.csv, "a", newline="") as fh:
            w = csv.DictWriter(fh, fieldnames=["check_time", *rows[0].keys()])
            if new:
                w.writeheader()
            now = dt.datetime.now().isoformat(timespec="seconds")
            for r in rows:
                w.writerow({"check_time": now, **r})
        print(f"Appended to {args.csv}")
    return EXIT_WARN if n_flag or split else EXIT_OK


# ----------------------------------------------------------------------------- archive

def cmd_archive(args) -> int:
    out = Path(args.out)
    dest_dir = Path(args.dest) if args.dest else out / "_archives"
    serials = list(args.serial)
    if args.all:
        serials += sorted(p.name for p in out.iterdir() if p.is_dir() and SERIAL_RE.match(p.name))
    if not serials:
        print("Give one or more --serial, or --all.")
        return EXIT_NONODES
    rc = EXIT_OK
    for serial in dict.fromkeys(serials):
        mpath, rows = latest_manifest(out, serial)
        if not rows:
            print(f"SKIP  {serial}: no finished harvest with a manifest in {out}")
            rc = max(rc, EXIT_WARN)
            continue
        missing = [rel for rel, r in rows.items()
                   if not stored_copy(out, r, rel).is_file()
                   or stored_copy(out, r, rel).stat().st_size != r["size"]]
        if missing:
            print(f"FAIL  {serial}: {len(missing)} file(s) in {mpath.parent.name} have no stored copy "
                  f"of the right size, e.g. {missing[0]}")
            rc = EXIT_FAIL
            continue
        name = f"{serial}_{mpath.parent.name}.tar.gz"
        target = dest_dir / name
        total = sum(r["size"] for r in rows.values())
        if target.exists():
            print(f"SKIP  {serial}: {target} exists")
            continue
        print(f"{'PLAN' if args.dry_run else 'PACK'}  {serial}: {len(rows)} files, {human(total)} -> {target}")
        if args.dry_run:
            continue
        dest_dir.mkdir(parents=True, exist_ok=True)
        tmp = target.with_name(target.name + ".part")
        sums = []
        try:
            with tarfile.open(tmp, "w:gz", compresslevel=args.level) as tar:
                for rel, r in sorted(rows.items()):
                    src = stored_copy(out, r, rel)
                    sums.append(f"{sha256(src)}  {serial}/{rel}")
                    tar.add(src, arcname=f"{serial}/{rel}", recursive=False)
                for extra_name, data in (("SHA256SUMS", "\n".join(sums) + "\n"),
                                         (MANIFEST, mpath.read_text())):
                    info = tarfile.TarInfo(f"{serial}/{extra_name}")
                    payload = data.encode()
                    info.size, info.mtime = len(payload), int(dt.datetime.now().timestamp())
                    tar.addfile(info, io.BytesIO(payload))
            bad = verify_archive(tmp)
            if bad:
                print(f"FAIL  {serial}: archive check failed ({bad[0]}); kept as {tmp.name}")
                rc = EXIT_FAIL
                continue
            os.replace(tmp, target)
            print(f"OK    {serial}: {target} ({human(target.stat().st_size)}, checksums verified)")
        except (OSError, tarfile.TarError) as e:
            print(f"FAIL  {serial}: {e}")
            rc = EXIT_FAIL
    return rc


def verify_archive(path: Path) -> list[str]:
    """Re-read a .tar.gz written by `archive` and check every file against SHA256SUMS."""
    problems = []
    with tarfile.open(path, "r:gz") as tar:
        members = {m.name: m for m in tar.getmembers() if m.isfile()}
        sums_m = [n for n in members if n.endswith("/SHA256SUMS")]
        if not sums_m:
            return ["no SHA256SUMS in archive"]
        for line in tar.extractfile(members[sums_m[0]]).read().decode().splitlines():
            digest, name = line.split("  ", 1)
            if name not in members:
                problems.append(f"missing {name}")
                continue
            h = hashlib.sha256()
            fh = tar.extractfile(members[name])
            for chunk in iter(lambda: fh.read(1 << 20), b""):
                h.update(chunk)
            if h.hexdigest() != digest:
                problems.append(f"checksum differs: {name}")
    return problems


# ----------------------------------------------------------------------------- program

def cmd_program(args) -> int:
    settings = Path(args.settings)
    raw, p, errors, warnings = validate_settings(settings)
    print(f"Settings file {settings}:")
    if p:
        print(settings_summary(p))
    for w in warnings:
        print(f"  WARNING: {w}")
    if errors:
        print("  Not valid - nothing programmed:")
        for e in errors:
            print(f"  - {e}")
        return EXIT_FAIL

    nodes = find_nodes(args.paths, args.volumes_root)
    if not nodes:
        print("No nodes found.")
        return EXIT_NONODES
    want_type = p["device_type"].strip()
    ok, refused = [], []
    for n in nodes:
        if not n.device_type:
            refused.append((n, "device type unknown (no settings file or log on the node)"))
        elif n.device_type != want_type:
            refused.append((n, f"node is '{n.device_type}', file is for '{want_type}'"))
        else:
            ok.append(n)
    print(f"\nWill program {len(ok)} node(s): " + (", ".join(n.serial for n in ok) or "none"))
    for n, why in refused:
        print(f"  REFUSED {n.serial}: {why}")
    backup = Path(args.backup_dir)
    print(f"The old sct_par.xml of each node is saved to {backup}/")
    if not ok or args.dry_run:
        return EXIT_FAIL if not ok else EXIT_OK
    if not confirm(f"Write {settings.name} to {len(ok)} node(s)?", args.yes):
        return EXIT_WARN
    rc = EXIT_OK if not refused else EXIT_WARN
    stamp = dt.datetime.now().strftime("%Y%m%d_%H%M%S")
    for n in ok:
        try:
            dest = ci_file(n.path, "sct_par.xml") or n.path / "sct_par.xml"
            if dest.is_file():
                backup.mkdir(parents=True, exist_ok=True)
                shutil.copy2(dest, backup / f"{n.serial}_{stamp}_sct_par.xml")
            tmp = n.path / "sct_par.xml.part"
            with open(tmp, "wb") as fh:
                fh.write(raw)
                fh.flush()
                os.fsync(fh.fileno())
            os.replace(tmp, dest)
            if dest.read_bytes() != raw:
                raise OSError("read-back does not match")
            print(f"OK    {n.serial}: {dest}")
        except OSError as e:
            print(f"FAIL  {n.serial}: {e}")
            rc = EXIT_FAIL
    return rc


# ----------------------------------------------------------------------------- wipe

def wipe_plan(node: Node, out: Path, checksum: bool, keep=WIPE_KEEP):
    """(files to delete, bytes, problems). Problems non-empty = the node must not be wiped."""
    keep_l = {k.lower() for k in keep}
    targets = [f for f in node_files(node.path)
               if not (f.parent == node.path and f.name.lower() in keep_l)]
    if node.serial == "?":
        return targets, 0, ["serial unknown (no device.ini and folder not named by serial)"]
    mpath, rows = latest_manifest(out, node.serial)
    if not rows:
        return targets, 0, [f"no finished harvest of {node.serial} in {out}"]
    problems = []
    for f in targets:
        rel = f.relative_to(node.path).as_posix()
        r = rows.get(rel)
        if r is None:
            problems.append(f"{rel}: not in latest harvest {mpath.parent.name}")
            continue
        st = f.stat()
        copy = stored_copy(out, r, rel)
        if not copy.is_file() or copy.stat().st_size != st.st_size:
            problems.append(f"{rel}: no stored copy of the same size")
        elif checksum:
            if not same_content(f, copy):
                problems.append(f"{rel}: content differs from stored copy")
        elif st.st_size != r["size"] or int(st.st_mtime) != r["mtime"]:
            problems.append(f"{rel}: size or time changed since harvest (try --checksum)")
    return targets, sum(f.stat().st_size for f in targets), problems


def cmd_wipe(args) -> int:
    out = Path(args.out)
    if not out.is_dir():
        print(f"ERROR: --out {out} is not a folder")
        return EXIT_FAIL
    nodes = find_nodes(args.paths, args.volumes_root)
    if not nodes:
        print("No nodes found.")
        return EXIT_NONODES
    keep = tuple(args.keep) if args.keep else WIPE_KEEP
    ok, refused = [], []
    for n in nodes:
        try:
            if out.resolve().is_relative_to(n.path.resolve()):
                refused.append((n, ["--out is on this node"]))
                continue
        except AttributeError:     # Python < 3.9
            if str(out.resolve()).startswith(str(n.path.resolve()) + os.sep):
                refused.append((n, ["--out is on this node"]))
                continue
        targets, nbytes, problems = wipe_plan(n, out, args.checksum, keep)
        (refused if problems else ok).append((n, problems) if problems else (n, targets, nbytes))
    print(f"Keeping on each node: {', '.join(keep)}")
    for n, targets, nbytes in ok:
        print(f"WIPE    {n.serial}: {len(targets)} files, {human(nbytes)}  (all in the latest harvest)")
    for n, problems in refused:
        print(f"REFUSED {n.serial}: {len(problems)} problem(s), e.g. {problems[0]}")
        for p in problems[1:args.show]:
            print(f"          {p}")
    if not ok or args.dry_run:
        return EXIT_FAIL if refused and not ok else (EXIT_WARN if refused else EXIT_OK)
    if not confirm(f"Delete the data on {len(ok)} node(s)? This cannot be undone.", args.yes):
        return EXIT_WARN
    rc = EXIT_WARN if refused else EXIT_OK
    for n, targets, _ in ok:
        n_del, freed, failed = 0, 0, 0
        for f in targets:
            try:
                size = f.stat().st_size
                f.unlink()
                n_del, freed = n_del + 1, freed + size
            except OSError as e:
                failed += 1
                print(f"  {n.serial}: could not delete {f.relative_to(n.path)}: {e}")
        for dirpath, _, _ in sorted(os.walk(n.path), key=lambda t: -len(t[0])):
            d = Path(dirpath)
            if d != n.path and not set(d.relative_to(n.path).parts) & OS_DIRS:
                try:
                    d.rmdir()                       # only empty folders
                except OSError:
                    pass
        status = "OK  " if not failed else "FAIL"
        rc = max(rc, EXIT_FAIL if failed else EXIT_OK)
        print(f"{status}  {n.serial}: deleted {n_del} files, {human(freed)} freed" +
              (f", {failed} could not be deleted" if failed else ""))
    return rc


# ----------------------------------------------------------------------------- CLI

def main(argv=None) -> int:
    ap = argparse.ArgumentParser(prog="smartsolo_bench.py", description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--version", action="version", version=f"%(prog)s {VERSION}")
    sub = ap.add_subparsers(dest="cmd", required=True)

    def nodes_args(p):
        p.add_argument("paths", nargs="*", help="node mount points or folders")
        p.add_argument("--volumes-root", nargs="?", const=default_volumes_root(), default=None,
                       metavar="DIR", help="also use every 9-digit folder in DIR "
                       "(no DIR: /Volumes on macOS, /media/$USER ... on Linux)")

    p = sub.add_parser("check", help="read-only settings summary and checks")
    nodes_args(p)
    p.add_argument("--against", metavar="FILE", help="intended settings file to compare with")
    p.add_argument("--csv", metavar="PATH", help="append one row per node to this CSV")
    p.set_defaults(func=cmd_check)

    p = sub.add_parser("archive", help="pack verified harvests into .tar.gz with checksums")
    p.add_argument("-o", "--out", required=True, help="out_path of smartsolo_copy.sh")
    p.add_argument("-s", "--serial", action="append", default=[], help="node serial (repeatable)")
    p.add_argument("--all", action="store_true", help="every node in --out")
    p.add_argument("--dest", help="where archives go (default: <out>/_archives)")
    p.add_argument("--level", type=int, default=1, help="gzip level 1-9 (default 1, fast)")
    p.add_argument("-n", "--dry-run", action="store_true")
    p.set_defaults(func=cmd_archive)

    p = sub.add_parser("program", help="copy a validated settings file to nodes as sct_par.xml")
    p.add_argument("settings", help="settings file to write")
    nodes_args(p)
    p.add_argument("--backup-dir", default="sct_par_backups", help="where old sct_par.xml files go")
    p.add_argument("-n", "--dry-run", action="store_true")
    p.add_argument("--yes", action="store_true", help="do not ask for confirmation")
    p.set_defaults(func=cmd_program)

    p = sub.add_parser("wipe", help="delete data on nodes that are fully harvested")
    nodes_args(p)
    p.add_argument("-o", "--out", required=True, help="out_path of smartsolo_copy.sh")
    p.add_argument("--checksum", action="store_true", help="compare contents with the stored copies")
    p.add_argument("--keep", action="append", help=f"file to keep (repeatable; default {', '.join(WIPE_KEEP)})")
    p.add_argument("--show", type=int, default=5, help="problems listed per refused node")
    p.add_argument("-n", "--dry-run", action="store_true")
    p.add_argument("--yes", action="store_true", help="do not ask for confirmation")
    p.set_defaults(func=cmd_wipe)

    args = ap.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
