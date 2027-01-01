"""Tests for harvest/smartsolo_copy.sh (copy, check, archive, wipe, program) on fake nodes.

The script runs with --no-scan on folders named like nodes, so nothing is mounted.
"""

import os
import shutil
import subprocess
import sys
import tarfile
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "harvest" / "smartsolo_copy.sh"
NODE_A = ROOT / "data" / "nodes" / "453022522"
NODE_B = ROOT / "data" / "break_test" / "453004362" / "20230407040654"
sys.path.insert(0, str(ROOT / "harvest"))

import smartsolo_bench as sb  # noqa: E402

BASH = shutil.which("bash")
pytestmark = pytest.mark.skipif(BASH is None or not NODE_A.is_dir() or not NODE_B.is_dir(),
                                reason="needs bash and the sample nodes in data/")


@pytest.fixture
def vol(tmp_path):
    v = tmp_path / "vol"
    shutil.copytree(NODE_A, v / "453022522")
    shutil.copytree(NODE_B, v / "453004362")
    (v / "453004362" / "device.ini").write_bytes(b"[deviceInfo]\r\nsn=453004362\r\nfirmwareVersion=V1.0.8.1be\r\n")
    (v / "453022522" / "sub").mkdir()
    (v / "453022522" / "sub" / "seis0002X.DLD").write_bytes(os.urandom(20000))
    return v


def run(vol, out, *args, stdin=subprocess.DEVNULL):
    cmd = [BASH, str(SCRIPT), "--volumes-root", str(vol), "--no-scan", "--expect", "2",
           "-o", str(out), "--no-progress", *args]
    p = subprocess.run(cmd, stdin=stdin, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                       text=True, timeout=300, cwd=str(out.parent))
    return p.returncode, p.stdout


def harvests(out, serial):
    return sorted(p for p in (out / serial).iterdir() if p.is_dir() and not p.name.endswith(".incomplete"))


def test_syntax():
    assert subprocess.run([BASH, "-n", str(SCRIPT)]).returncode == 0


def test_check_only_matches_python(vol, tmp_path):
    rc, txt = run(vol, tmp_path / "out", "--check", "--no-copy")
    assert rc == 1                                  # script and rate differ with no majority
    assert "2 node(s), 0 flagged." in txt
    assert not any(p.name.isdigit() for p in (tmp_path / "out").iterdir())   # nothing copied
    sct = vol / "453022522" / "sct_par.xml"
    sct.write_text(sct.read_text().replace("<Channel_2_Gain>0<", "<Channel_2_Gain>12<"))
    rc, txt = run(vol, tmp_path / "out", "--check", "--no-copy")
    assert "gain in sct_par.xml differs from log: ch2 12/0 dB" in txt
    assert "1 flagged" in txt


def test_copy_archive_and_verify(vol, tmp_path):
    out = tmp_path / "out"
    rc, txt = run(vol, out, "--archive")
    assert rc == 0, txt
    stamp = harvests(out, "453022522")[-1].name
    arc = out / "_archives" / f"453022522_{stamp}.tar.gz"
    assert arc.is_file() and "checksums verified" in txt
    assert sb.verify_archive(arc) == []
    names = tarfile.open(arc).getnames()
    assert "453022522/SHA256SUMS" in names and "453022522/_harvest_manifest.tsv" in names
    assert "453022522/sub/seis0002X.DLD" in names
    rc, txt = run(vol, out, "--archive", "--no-copy")          # exists already: skipped, not overwritten
    assert "exists" in txt


def test_wipe_refuses_new_file_then_wipes(vol, tmp_path):
    out = tmp_path / "out"
    assert run(vol, out)[0] == 0
    late = vol / "453022522" / "late.DLD"
    late.write_bytes(b"x")                                      # recorded after the harvest
    rc, txt = run(vol, out, "--no-copy", "--wipe", "--yes")
    assert "REFUSED 453022522" in txt and "late.DLD: not in latest harvest" in txt
    assert late.exists()
    assert sorted(p.name for p in (vol / "453004362").iterdir()) == ["device.ini", "sct_par.xml"]
    # without a terminal and without --yes nothing is changed
    late.unlink()
    rc, txt = run(vol, out, "--no-copy", "--wipe")
    assert "no node changed" in txt and (vol / "453022522" / "DigiSolo.LOG").exists()
    rc, txt = run(vol, out, "--no-copy", "--wipe", "--yes")
    assert rc == 0, txt
    assert sorted(p.name for p in (vol / "453022522").iterdir()) == ["device.ini", "sct_par.xml", "sct_par_b.xml"]


def test_wipe_checksum_and_dry_run(vol, tmp_path):
    out = tmp_path / "out"
    assert run(vol, out)[0] == 0
    copy = harvests(out, "453022522")[-1] / "PULSE_X.WAV"
    st = copy.stat()
    data = bytearray(copy.read_bytes()); data[100] ^= 1
    copy.write_bytes(bytes(data)); os.utime(copy, (st.st_atime, st.st_mtime))
    rc, txt = run(vol, out, "--no-copy", "--wipe", "--checksum", "-n")
    assert "PULSE_X.WAV: content differs from stored copy" in txt and "Dry run - no node changed" in txt
    assert (vol / "453004362" / "DigiSolo.LOG").exists()         # dry run: nothing deleted


def test_wipe_compares_content(vol, tmp_path):
    out = tmp_path / "out"
    assert run(vol, out)[0] == 0
    f = vol / "453022522" / "PULSE_X.WAV"
    st = f.stat()
    data = bytearray(f.read_bytes()); data[100] ^= 1
    f.write_bytes(bytes(data)); os.utime(f, (st.st_atime, st.st_mtime))
    rc, txt = run(vol, out, "--no-copy", "--wipe", "--yes")
    assert "PULSE_X.WAV: content differs from stored copy" in txt and f.exists()
    _, _, problems = sb.wipe_plan(sb.Node(vol / "453022522"), out, checksum=False)
    assert "PULSE_X.WAV: content differs from stored copy" in problems


def test_program_backup_and_refusals(vol, tmp_path):
    out = tmp_path / "out"
    new = tmp_path / "new.xml"
    new.write_text((NODE_A / "sct_par.xml").read_text().replace("<Sample_Rate>100<", "<Sample_Rate>400<"))
    rc, txt = run(vol, out, "--no-copy", "--program", str(new), "--yes")
    assert rc == 0, txt
    for s in ("453022522", "453004362"):
        assert (vol / s / "sct_par.xml").read_bytes() == new.read_bytes()
    assert len(list((out / "_sct_par_backups").iterdir())) == 2
    other = tmp_path / "other.xml"
    other.write_text(new.read_text().replace("IGU-16HR 3C 5Hz", "IGU-16 BD3C 5s"))
    rc, txt = run(vol, out, "--no-copy", "--program", str(other), "--yes")
    assert rc == 2 and "REFUSED 453022522: node is 'IGU-16HR 3C 5Hz'" in txt
    bad = tmp_path / "bad.xml"
    bad.write_text(new.read_text().replace("<ChNumber>3<", "<ChNumber>1<"))
    rc, txt = run(vol, out, "--no-copy", "--program", str(bad), "--yes")
    assert rc == 2 and "has 3 channel(s)" in txt
    assert (vol / "453022522" / "sct_par.xml").read_bytes() == new.read_bytes()


def test_validation_same_as_python(tmp_path, vol):
    base = (NODE_A / "sct_par.xml").read_text()
    cases = {
        "gain": base.replace("<Channel_1_Gain>0<", "<Channel_1_Gain>40<"),
        "root": base.replace("script_Information", "settings"),
        "date": base.replace("2024/11/13", "2024/02/30"),
        "time": base.replace("<begin_time>00,00,00<", "<begin_time>24,00,00<"),
        "missing": base.replace("<Channel_3_type>98</Channel_3_type>", ""),
        "dup": base.replace("<GPS_Mode>1</GPS_Mode>", "<GPS_Mode>1</GPS_Mode><GPS_Mode>2</GPS_Mode>"),
    }
    for name, text in cases.items():
        f = tmp_path / f"{name}.xml"
        f.write_text(text)
        errors = sb.validate_settings(f)[2]
        rc, txt = run(vol, tmp_path / "out", "--no-copy", "--program", str(f), "-n")
        assert errors and rc == 2, name
        assert all(e in txt for e in errors), (name, errors, txt)


def test_failed_copy_node_not_wiped(vol, tmp_path):
    if os.geteuid() == 0:
        pytest.skip("root can read anything")
    out = tmp_path / "out"
    unreadable = vol / "453004362" / "PULSE_X.WAV"
    unreadable.chmod(0)
    try:
        rc, txt = run(vol, out, "--wipe", "--yes")
    finally:
        unreadable.chmod(0o644)
    assert rc == 2
    assert "REFUSED 453004362: copy status FAIL" in txt
    assert (vol / "453004362" / "DigiSolo.LOG").exists()
    assert not (vol / "453022522" / "DigiSolo.LOG").exists()     # the OK node was wiped


def test_progress_bar_only_on_terminal(vol, tmp_path):
    out = tmp_path / "out"
    rc, txt = run(vol, out)
    assert "\033[K" not in txt and "START  453022522" in txt
    if shutil.which("script") is None or sys.platform == "darwin":
        return
    cmd = (f"{BASH} {SCRIPT} --volumes-root {vol} --no-scan --expect 2 -o {out}")
    p = subprocess.run(["script", "-qc", cmd, "/dev/null"], stdin=subprocess.DEVNULL,
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=300)
    assert p.returncode == 0
    for log in (out / "_harvest_logs").iterdir():
        text = log.read_text()
        assert "\033" not in text and "START" in text
