"""Tests for harvest/smartsolo_bench.py (check, archive, program, wipe) on fake nodes."""

import os
import shutil
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "harvest"))

import smartsolo_bench as sb  # noqa: E402

NODE = ROOT / "data" / "nodes" / "453022522"
SERIAL = "453022522"
STAMP = "20261220_101500"


@pytest.fixture
def node(tmp_path):
    dst = tmp_path / "vol" / SERIAL
    shutil.copytree(NODE, dst)
    (dst / "seis0001X.DLD").write_bytes(b"\x00" * 4096)
    return dst


def harvest(node_dir: Path, out: Path, stamp: str = STAMP) -> Path:
    """Copy a node the way smartsolo_copy.sh does (dated folder + manifest)."""
    dest = out / SERIAL / stamp
    lines = ["# test harvest", "path\tsize_bytes\tmtime_unix\tstate\tstored_in"]
    for f in sb.node_files(node_dir):
        rel = f.relative_to(node_dir).as_posix()
        (dest / rel).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(f, dest / rel)
        st = f.stat()
        lines.append(f"{rel}\t{st.st_size}\t{int(st.st_mtime)}\tnew\t{SERIAL}/{stamp}")
    (dest / sb.MANIFEST).write_text("\n".join(lines) + "\n")
    return dest


def test_validate_settings_ok_and_bad(tmp_path):
    _, p, errors, _ = sb.validate_settings(NODE / "sct_par.xml")
    assert not errors and p["device_type"] == "IGU-16HR 3C 5Hz"
    bad = tmp_path / "bad.xml"
    bad.write_text("<script_Information><device_type>IGU-16 1C 5Hz</device_type>"
                   "<ChNumber>3</ChNumber></script_Information>")
    assert sb.validate_settings(bad)[2]


def test_log_settings_last_powerup():
    s = sb.read_log_settings(NODE / "DigiSolo.LOG")
    assert s["device_type"] == "IGU-16HR 3C 5Hz" and s["gains"][1] == 0


def test_check_flags_gain_mismatch(node, capsys):
    sct = node / "sct_par.xml"
    sct.write_text(sct.read_text().replace("<Channel_1_Gain>0<", "<Channel_1_Gain>12<"))
    assert sb.main(["check", str(node)]) == sb.EXIT_WARN
    assert "differs from log" in capsys.readouterr().out


def test_wipe_refuses_unharvested_and_wipes_harvested(node, tmp_path):
    out = tmp_path / "out"
    out.mkdir()
    assert sb.main(["wipe", str(node), "-o", str(out), "--yes"]) == sb.EXIT_FAIL   # no harvest yet
    harvest(node, out)
    (node / "late.DLD").write_bytes(b"x")                  # recorded after the harvest
    assert sb.main(["wipe", str(node), "-o", str(out), "--yes"]) == sb.EXIT_FAIL
    assert (node / "late.DLD").exists()
    (node / "late.DLD").unlink()
    assert sb.main(["wipe", str(node), "-o", str(out), "--yes"]) == sb.EXIT_OK
    left = sorted(p.name for p in node.iterdir())
    assert left == ["device.ini", "sct_par.xml", "sct_par_b.xml"]


def test_wipe_checksum_detects_changed_copy(node, tmp_path):
    out = tmp_path / "out"
    out.mkdir()
    dest = harvest(node, out)
    data = bytearray((dest / "seis0001X.DLD").read_bytes())
    data[0] = 1
    (dest / "seis0001X.DLD").write_bytes(bytes(data))
    assert sb.main(["wipe", str(node), "-o", str(out), "--checksum", "--yes"]) == sb.EXIT_FAIL
    assert (node / "seis0001X.DLD").exists()


def test_archive_roundtrip(node, tmp_path):
    out = tmp_path / "out"
    out.mkdir()
    harvest(node, out)
    assert sb.main(["archive", "-o", str(out), "-s", SERIAL]) == sb.EXIT_OK
    arc = out / "_archives" / f"{SERIAL}_{STAMP}.tar.gz"
    assert arc.exists() and sb.verify_archive(arc) == []


def test_program_backs_up_and_refuses_other_type(node, tmp_path):
    new = tmp_path / "new.xml"
    new.write_text((NODE / "sct_par.xml").read_text().replace("<Sample_Rate>100<", "<Sample_Rate>400<"))
    bk = tmp_path / "bk"
    assert sb.main(["program", str(new), str(node), "--backup-dir", str(bk), "--yes"]) == sb.EXIT_OK
    assert (node / "sct_par.xml").read_bytes() == new.read_bytes()
    assert len(list(bk.iterdir())) == 1
    other = tmp_path / "other.xml"
    other.write_text(new.read_text().replace("IGU-16HR 3C 5Hz", "IGU-16 BD3C 5s"))
    assert sb.main(["program", str(other), str(node), "--yes"]) == sb.EXIT_FAIL
    assert (node / "sct_par.xml").read_bytes() == new.read_bytes()
