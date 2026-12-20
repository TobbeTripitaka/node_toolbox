"""
Make the figures of the Seismica Software Report (paper/figures/).

    cd paper && python make_figures.py          # all figures
    python make_figures.py 2 5                  # selected figures

Fig. 1 (workflow) is drawn with TikZ in the manuscript; the numbering of the
figure files here follows the paper (fig02 ... fig06).

Needs the sample data (git lfs pull).
"""

import sys
import warnings
from pathlib import Path

import matplotlib as mpl
import matplotlib.dates as mdates
import matplotlib.pyplot as plt
import numpy as np
import pandas as pd
from matplotlib.patches import Rectangle

import style                           # global colours, colour maps and look (paper/style.py)

warnings.filterwarnings("ignore")
HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
sys.path.insert(0, str(ROOT / "lib"))
import smartsolo_dld as dld            # noqa: E402
import smartsolo_locate as loc         # noqa: E402
import smartsolo_log as sl             # noqa: E402
import smartsolo_node as sn            # noqa: E402
import smartsolo_orientation as so     # noqa: E402
import smartsolo_waveforms as wf       # noqa: E402

OUT = HERE / "figures"
OUT.mkdir(exist_ok=True)
DML = [ROOT / "data/nodes/453021267", ROOT / "data/nodes/453022522"]
BT = ROOT / "data/break_test"
SERIALS = sorted(p.name for p in BT.iterdir() if p.is_dir() and not p.name.startswith("."))
COL = dict(zip(SERIALS, [style.C[4], style.C[0], style.C[5], style.C[1], style.C[2], style.C[3]]))
DCOL = {"453021267": style.C[0], "453022522": style.C[1]}
W2, W1 = 7.09, 3.39            # page width (18 cm) and column width (8.6 cm), inches

style.apply()


def save(fig, name):
    fig.savefig(OUT / f"{name}.pdf", bbox_inches="tight", metadata={"CreationDate": None})  # reproducible files
    fig.savefig(OUT / f"{name}.png", bbox_inches="tight", dpi=200)
    plt.close(fig)
    print("wrote", name)


label = style.label


def dfile(serial, comp="Z", session=0):
    return next((BT / serial).glob(f"*/seis{session:03d}{comp}.DLD"))


# --------------------------------------------------------------------------- #
def fig2_dld():
    f = dfile("453004362")
    h = dld.read_dld_header(f)
    tags = dld.read_dld_tags(f)
    st = dld.read_dld(f)
    tr = st[0]

    fig = plt.figure(figsize=(W2, 3.6))
    gs = fig.add_gridspec(2, 2, height_ratios=[1, 1.15], width_ratios=[1.35, 1], hspace=0.45, wspace=0.32)
    ax = fig.add_subplot(gs[0, :]); ax.set_xlim(0, 100); ax.set_ylim(0, 10); ax.axis("off")
    hc, sc_, tc = style.tint(style.C[0], 0.7), style.tint(style.C[3], 0.72), style.tint(style.C[1], 0.7)
    segs = [(0, 9, "header\n512 B", hc), (9, 30, "1000 samples × int24 LE\n3000 B", sc_),
            (39, 6, "tag\n72 B", tc), (45, 30, "1000 samples × int24 LE\n3000 B", sc_),
            (75, 6, "tag\n72 B", tc), (81, 6, "…", "white"), (87, 6, "tag", tc)]
    for x, w, t, c in segs:
        ax.add_patch(Rectangle((x, 5.2), w, 3.2, fc=c, ec="#6b6b6b", lw=0.5))
        ax.text(x + w / 2, 6.8, t, ha="center", va="center", fontsize=6.3)
    ax.text(0, 9.0, f"seis000Z.DLD of node {h['serial']}: {h['file_size']:,} B = 512 + {len(tags)} × (3000 + 72) B",
            fontsize=7)
    fields = ["flag\nint32", "GPS week |\nTOW (ms)\nint64", "UTC text\nHHMMSS.00", "date text\nYYYYMMDD",
              "latitude\nfloat64", "phase\nint32", "time since\nGPS sync\nint32", "longitude\nfloat64",
              "GPS TOW (ms)\ntext"]
    widths = [4.5, 8, 9.5, 9, 7.5, 5, 8, 7.5, 12]
    offs = [0, 4, 12, 23, 32, 40, 44, 48, 56]
    x = 5
    ax.plot([39, x], [5.2, 3.6], ":", color=style.GREY, lw=0.6)
    ax.plot([45, x + sum(widths)], [5.2, 3.6], ":", color=style.GREY, lw=0.6)
    for w, t, o in zip(widths, fields, offs):
        ax.add_patch(Rectangle((x, 0.2), w, 3.4, fc=style.tint(style.C[1], 0.86), ec="#6b6b6b", lw=0.5))
        ax.text(x + w / 2, 1.9, t, ha="center", va="center", fontsize=5.4, linespacing=1.1)
        ax.text(x + 0.2, 3.75, f"+{o}", fontsize=5, va="bottom", color="#6b6b6b")
        x += w
    ax.text(x + 1.5, 1.9, "header: serial, firmware, project,\nstart/end, sample interval,\n"
            "leap seconds (0x104),\nposition at file close", fontsize=5.8, va="center")
    label(ax, "a", dx=-0.42, dy=-0.02)

    # b: samples across a block boundary
    ax1 = fig.add_subplot(gs[1, 0])
    i = 300 * 1000
    seg = tr.data[i - 120:i + 120].astype(float)
    tt = (np.arange(len(seg)) - 120) / tr.stats.sampling_rate * 1e3
    ax1.axvline(0, color=style.ACCENT, lw=0.7, ls="--")
    ax1.plot(tt, seg, ".-", color=style.INK, ms=1.6, lw=0.4)
    ax1.set_ylim(seg.min() * 1.1, seg.max() + 0.45 * np.ptp(seg))
    d = np.abs(np.diff(tr.data.astype(float)))
    at = d[999::1000]
    ax1.text(-3, ax1.get_ylim()[1], "tag ", color=style.ACCENT, fontsize=6, va="top", ha="right")
    ax1.text(1.0, 1.0, f"median |Δ|: {np.median(at):.0f} at the {len(at)}\nboundaries, {np.median(d):.0f} elsewhere",
             transform=ax1.transAxes, fontsize=6, va="top", ha="right", color=style.INK)
    ax1.set(xlabel="time from block boundary (ms)", ylabel="counts (raw Z)", xlim=(tt[0] - 5, tt[-1] + 5))
    label(ax1, "b")

    # c: time since GPS sync (top) and tag time step (thin strip below)
    sub = gs[1, 1].subgridspec(2, 1, height_ratios=[3.2, 1], hspace=0.12)
    ax2 = fig.add_subplot(sub[0]); ax3 = fig.add_subplot(sub[1], sharex=ax2)
    t = tags.set_index("time")
    ax2.plot(t.index, t.sync_age_s, "-", color=style.INK, lw=0.7)
    ax2.set(ylabel="time since\nGPS sync (s)")
    ax2.tick_params(axis="x", labelbottom=False, length=0); ax2.spines["bottom"].set_visible(False)
    step = t.tick_ms.diff().dropna() / 1000
    ax3.plot(step.index, step, "-", color=style.C[0], lw=0.7)
    s0 = float(np.median(step))
    ax3.set_ylim(s0 - 1, s0 + 1); ax3.set_yticks([s0]); ax3.set_ylabel("step (s)")
    ax3.text(0.5, 0.92, f"tag step {s0:g} s per 1000 samples = {1000 / s0:g} sps", transform=ax3.transAxes,
             fontsize=6, va="top", ha="center", color=style.C[0])
    ax3.xaxis.set_major_locator(mdates.MinuteLocator(byminute=[0, 15, 30, 45]))
    ax3.xaxis.set_major_formatter(mdates.DateFormatter("%H:%M"))
    ax3.set_xlabel(f"UTC, {t.index[0].day} {t.index[0]:%b %Y}")
    label(ax2, "c")
    save(fig, "fig02_dld_format")


# --------------------------------------------------------------------------- #
def fig3_soh():
    df = sl.read_logs(DML)
    deps = loc.build_deployments(DML)
    rec = so.compass_records(df)
    fig, axes = plt.subplots(4, 1, figsize=(W2, 4.8), sharex=True)
    fig.subplots_adjust(hspace=0.28)
    for s, g in df.groupby("serial"):
        c = DCOL[s]
        tmp = g.temperature.dropna(); axes[0].plot(tmp.index, tmp, ".", ms=1.2, color=c)
        v = g.voltage.dropna(); axes[1].plot(v.index, v, ".", ms=1.2, color=c)
        r = rec[rec.serial == s]
        axes[2].plot(r.index, r.tilt, ".", ms=1.2, color=c)
        axes[3].plot(r.index, r.heading_raw, ".", ms=1.2, color=c)
    for _, d in deps.iterrows():
        for a in axes:
            a.axvspan(d.start, d.end, color=style.LIGHT, alpha=0.25, lw=0)
    t0, t1 = deps.start.min(), deps.end.max()
    axes[0].set_ylabel("temperature (°C)"); axes[0].set_ylim(-20, 10)
    axes[1].set_ylabel("battery (V)")
    axes[2].set_ylabel("tilt (°)"); axes[2].set_ylim(0, 8); axes[2].set_yticks([0, 3, 5, 8])
    axes[2].axhline(3, color=style.GREY, ls=":", lw=0.7)
    axes[2].text(t0 + pd.Timedelta("3h"), 3.25, "3° specification, horizontal geophones", fontsize=6, color="#6b6b6b")
    axes[3].set_ylabel("eCompass North (°)"); axes[3].set_ylim(100, 180)
    # direct labels at the right end of the series that are apart (c, d)
    end = t1 + pd.Timedelta("4h")
    for a, col in [(axes[2], "tilt"), (axes[3], "heading_raw")]:
        for s in DCOL:
            yv = rec[rec.serial == s][col].tail(200).median()
            a.text(end, yv, s, color=DCOL[s], fontsize=6.3, va="center", ha="left")
    for a, l in zip(axes, "abcd"):
        style.faint_grid(a, "y"); label(a, l, dx=-0.68, dy=-0.12)
    axes[-1].set_xlim(t0.floor("D") - pd.Timedelta("2h"), t1 + pd.Timedelta("1.6D"))
    style.date_axis(axes[-1])
    save(fig, "fig03_state_of_health")


# --------------------------------------------------------------------------- #
def fig4_location():
    df = sl.read_logs(DML)
    deps = loc.build_deployments(DML).set_index("serial")
    fig = plt.figure(figsize=(W2, 2.35))
    h = 1.6                                    # same plot height for a, b (square) and c
    left, g1, g2, gcb, wcb = 0.5, 0.55, 0.95, 0.08, 0.06
    wc = W2 - left - 2 * h - g1 - g2 - 0.15
    axes = style.row_axes(fig, [h, h, wc], h, left_in=left, gaps_in=[g1, g2], bottom_in=0.4)

    def en(g, d):
        e = np.asarray(loc.distance_m(d.latitude, g.longitude, d.latitude, d.longitude)) * np.sign(g.longitude - d.longitude)
        n = np.asarray(loc.distance_m(g.latitude, d.longitude, d.latitude, d.longitude)) * np.sign(g.latitude - d.latitude)
        return np.asarray(e), np.asarray(n)

    tmax = max((deps.loc[s].end - deps.loc[s].start).total_seconds() / 86400 for s in DCOL)
    norm = mpl.colors.Normalize(0, np.ceil(tmax))
    lines = {}
    for k, (s, lim) in enumerate([("453021267", 12), ("453022522", 80)]):
        d = deps.loc[s]
        g = df[(df.serial == s) & (df.session == d.session) & df.latitude.notna()]
        g = g[g.index >= d.start]
        e, n = en(g, d)
        days = (g.index - d.start).total_seconds() / 86400
        sc = axes[k].scatter(e, n, c=days, s=1.2, cmap=style.CMAP, norm=norm, lw=0)
        nsk = int(d.unstable_fixes_skipped or 0)
        if nsk:
            skip = g.index < d.fix_time
            axes[k].plot(e[skip], n[skip], "x", color=style.ACCENT, ms=3.5, mew=0.9)
            j = np.argmax(np.where(skip, n, -np.inf))
            axes[k].text(e[j] - 0.06 * lim, n[j], "cold-start\nfixes, skipped", color=style.ACCENT, fontsize=6,
                         ha="right", va="center")
        axes[k].plot(0, 0, "+", color=style.INK, ms=7, mew=0.8)
        axes[k].set(xlim=(-lim, lim), ylim=(-lim, lim), xlabel="east (m)", ylabel="north (m)", aspect="equal")
        axes[k].set_title(s, fontsize=7)
        label(axes[k], "ab"[k])
        r = pd.Series(np.asarray(loc.distance_m(g.latitude, g.longitude, d.latitude, d.longitude)), index=g.index)
        rr = r[r.index >= d.fix_time].rolling("1D").median()
        axes[2].plot(rr.index, rr, color=DCOL[s], lw=0.8)
        lines[s] = (rr, d.drift_m)
    # colour bar outside the data, right of b
    pb = axes[1].get_position()
    W, H = fig.get_size_inches()
    cax = fig.add_axes([pb.x1 + gcb / W, pb.y0 + 0.15 * pb.height, wcb / W, 0.7 * pb.height])
    cb = fig.colorbar(sc, cax=cax); cb.outline.set_linewidth(0.4)
    cb.set_label("days", fontsize=6, labelpad=2); cb.ax.tick_params(labelsize=5.5, length=1.5)
    # c: direct labels above (larger) and below (smaller) the curves
    (sa, (ra, da)), (sb, (rb, db)) = sorted(lines.items(), key=lambda kv: kv[1][0].iloc[-1])
    x0 = ra.index[0] + pd.Timedelta("1.5D")
    axes[2].text(x0, 3.05, f"{sb}\ndrift {db:.1f} m", color=DCOL[sb], fontsize=6, va="bottom")
    axes[2].text(x0, 1.3, f"{sa}\ndrift {da:.1f} m", color=DCOL[sa], fontsize=6, va="top")
    axes[2].set(ylabel="distance (m)", ylim=(0, 4))
    style.faint_grid(axes[2], "y"); label(axes[2], "c")
    style.date_axis(axes[2], days=(25, 1, 8))
    save(fig, "fig04_location")


# --------------------------------------------------------------------------- #
def fig5_pulse():
    folder = ROOT / "data/nodes/453022522"
    tr = sn.read_pulse(folder / "PULSE_Z.WAV")
    res = sn.analyse_pulse(tr)
    sr = tr.stats.sampling_rate
    x = tr.data.astype(float)
    fig = plt.figure(figsize=(W2, 2.3))
    h = 1.65                                   # same plot height for a, b and the square c
    ax, axz, ax3 = style.row_axes(fig, [1.95, W2 - 0.6 - 0.7 - 0.75 - 1.95 - h - 0.1, h], h, left_in=0.6,
                                  gaps_in=[0.7, 0.75], bottom_in=0.4)
    cpv = sn.counts_per_volt(0)
    ax.plot(np.arange(len(x)) / sr, x / cpv * 1e3, color=style.INK, lw=0.4)
    best = res["steps"]
    for _, r in best.iterrows():
        ax.axvline(r.time_s, color=style.ACCENT if r.kind == "off" else style.C[0], lw=0.6, ls=":")
    ax.set(xlabel="time (s)", ylabel="mV at ADC", xlim=(0, len(x) / sr))
    label(ax, "a")
    # b: zoom on a switch-off fit
    r = best[(best.kind == "off") & (best.polarity < 0)].iloc[0]
    e = int(r.time_s * sr)
    seg = x[e + 3:e + int(0.9 * sr)]
    t = np.arange(len(seg)) / sr
    axz.plot(t, seg / cpv * 1e3, ".", color=style.INK, ms=1.2)
    from scipy.optimize import curve_fit
    p, _ = curve_fit(sn._damped, t, seg, p0=[r.amplitude, r.f0_hz, r.damping, 0, np.median(seg[-100:])], maxfev=20000)
    axz.plot(t, sn._damped(t, *p) / cpv * 1e3, color=style.ACCENT, lw=0.9)
    ip = np.argmax(np.abs(seg))
    axz.text(t[ip] + 0.06, seg[ip] / cpv * 1e3, f"fit: f0 = {p[1]:.2f} Hz, h = {p[2]:.2f}", color=style.ACCENT,
             fontsize=6, va="top")
    axz.set(xlabel="time after switch-off (s)", ylabel="mV")
    label(axz, "b")
    # c: pulse vs logged boot test, all nodes
    rows = []
    folders = [folder] + [sn.find_node_folders(BT / s)[0] for s in SERIALS]
    for fo in folders:
        node = sn.read_node_folder(fo)
        info = sl.read_device_info(fo / "DigiSolo.LOG")
        qc = sn.geophone_qc(info)
        last = qc[qc.boot_no == qc.boot_no.max()]
        for _, pr in node["pulse"].iterrows():
            ch = {"X": 1, "Y": 2, "Z": 3}[pr.axis]
            q = last[last.channel == ch]
            if len(q):
                rows.append(dict(serial=fo.name if fo.parent.name != "break_test" else fo.parent.name, axis=pr.axis,
                                 f0_pulse=pr.f0_hz, h_pulse=pr.damping, f0_log=q.resonate_freq_hz.iloc[0],
                                 h_log=q.damping.iloc[0], noise=pr.noise_rms_uV))
    R = pd.DataFrame(rows)
    R = R[(R.f0_log.between(3, 8)) & (R.h_log.between(0.3, 1))]
    lo, hi = 4.4, 5.6
    ax3.plot([lo, hi], [lo, hi], ":", color=style.GREY, lw=0.7)
    ax3.text(5.45, 5.5, "1:1", color="#6b6b6b", fontsize=6, ha="right", va="bottom")
    ax3.plot(R.f0_log, R.f0_pulse, "o", ms=3, mfc="none", mew=0.7, color=style.C[0])
    ax3.set(xlabel="logged boot test f0 (Hz)", ylabel="pulse-file fit f0 (Hz)", xlim=(lo, hi), ylim=(lo, hi),
            aspect="equal")
    ax3.set_xticks([4.4, 4.8, 5.2, 5.6]); ax3.set_yticks([4.4, 4.8, 5.2, 5.6])
    label(ax3, "c")
    ax3.text(hi - 0.02, lo + 0.02, f"{len(R)} channels, {R.serial.nunique()} nodes\n"
             f"median |Δf0| = {np.median(np.abs(R.f0_pulse - R.f0_log)):.2f} Hz\n"
             f"median |Δh| = {np.median(np.abs(R.h_pulse - R.h_log)):.3f}\n"
             f"noise {R.noise.min():.2f}–{R.noise.max():.2f} µV", fontsize=6, va="bottom", ha="right")
    save(fig, "fig05_pulse_test")
    R.to_csv(OUT / "fig05_pulse_vs_log.csv", index=False)


# --------------------------------------------------------------------------- #
def fig6_timing():
    from obspy import UTCDateTime
    from obspy.signal.cross_correlation import correlate, xcorr_max
    ex = ROOT / "data/timing_example"
    files = {"453009194": ex / "453009194_seis001Z_excerpt.DLD", "453010047": ex / "453010047_seis001Z_excerpt.DLD"}
    leap = pd.Timestamp("2023-04-07 00:58:37", tz="UTC")
    fig = plt.figure(figsize=(W2, 2.3))
    axes = style.row_axes(fig, [2.85, 2.85], 1.6, left_in=0.6, gaps_in=0.8, bottom_in=0.4)
    ax = axes[0]
    for (s, f), c, ls, dy, va in zip(files.items(), [style.C[0], style.C[3]], ["-", "--"], [0.12, -0.12], ["bottom", "top"]):
        t = dld.read_dld_tags(f)
        ax.step(t.time_tow, t.label_minus_tow_s, where="post", color=c, ls=ls, lw=1.1)
        ax.text(t.time_tow.iloc[0], t.label_minus_tow_s.iloc[0] + dy, s, color=c, fontsize=6, va=va)
    ax.set(ylim=(-1.6, 1.6), ylabel="text label − UTC(TOW) (s)")
    ax.set_yticks([-1, 0, 1])
    ax.annotate("label 00:58:37 repeated:\nreceiver learns leap seconds", xy=(leap, 0.0),
                xytext=(leap + pd.Timedelta("8s"), 0.35), fontsize=6, va="bottom",
                arrowprops=dict(arrowstyle="-", lw=0.5, color=style.GREY))
    style.faint_grid(ax, "y"); label(ax, "a")
    ax = axes[1]
    for src, mk, c, yl, va in [("label", "o", style.ACCENT, 2.2, "bottom"), ("tow", "x", style.C[0], 0.2, "bottom")]:
        rows, t = [], UTCDateTime("2023-04-07T00:57:10")
        while t + 20 <= UTCDateTime("2023-04-07T01:00:05"):
            x, y = (dld.read_dld(f, starttime=t, endtime=t + 20, time_source=src).merge(fill_value=0)[0] for f in files.values())
            for z in (x, y):
                z.detrend("demean"); z.filter("bandpass", freqmin=2, freqmax=40)
            n = min(x.stats.npts, y.stats.npts)
            lag, cc = xcorr_max(correlate(x.data[:n], y.data[:n], 1500), abs_max=False)
            rows.append((pd.Timestamp((t + 10).datetime, tz="UTC"), lag / 500)); t += 10
        r = pd.DataFrame(rows, columns=["t", "lag"])
        ax.plot(r.t, r.lag, mk, ms=3.5, mew=0.8, color=c, mfc="none")
        ax.text(r.t.iloc[0], yl, f"time_source='{src}'", color=c, fontsize=6, va=va)
    ax.axvline(leap, color=style.GREY, ls=":", lw=0.7)
    ax.set(ylim=(-0.5, 2.6), ylabel="lag of max. correlation (s)")
    ax.set_yticks([0, 1, 2])
    style.faint_grid(ax, "y"); label(ax, "b")
    for a in axes:
        a.xaxis.set_major_locator(mdates.MinuteLocator()); a.xaxis.set_major_formatter(mdates.DateFormatter("%H:%M"))
        a.set_xlabel("UTC, 7 Apr 2023")
    save(fig, "fig06_timing")


FIGS = {2: fig2_dld, 3: fig3_soh, 4: fig4_location, 5: fig5_pulse, 6: fig6_timing}

NEEDS_DLD = {2, 6}          # figures that read raw DLD files (stored with Git LFS)


def dld_available():
    files = list(BT.rglob("*.DLD")) + list((ROOT / "data/timing_example").glob("*.DLD"))
    return bool(files) and all(f.read_bytes()[:len(dld.DLD_MAGIC)] == dld.DLD_MAGIC for f in files)


if __name__ == "__main__":
    which = [int(a) for a in sys.argv[1:]] or list(FIGS)
    if set(which) - set(FIGS):
        sys.exit(f"no figure {sorted(set(which) - set(FIGS))}; figures are {sorted(FIGS)} (Fig. 1 is TikZ in the manuscript)")
    have_dld = dld_available()
    if not have_dld and NEEDS_DLD & set(which):
        print("The raw DLD files are Git LFS pointers (not downloaded). Run\n"
              "    git lfs install && git lfs pull\n"
              "in the repository (install Git LFS first, e.g. 'brew install git-lfs').\n"
              f"Skipping figures {sorted(NEEDS_DLD & set(which))}.")
    for k in which:
        if k in NEEDS_DLD and not have_dld:
            continue
        FIGS[k]()
