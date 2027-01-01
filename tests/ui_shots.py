#!/usr/bin/env python3
"""Usage: ui_shots.py ACTUON_BIN OUT_DIR [BASELINE_DIR]; run on the old build, then the new one against it."""
import concurrent.futures, json, os, subprocess, sys, tempfile

binary, out = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
baseline = os.path.abspath(sys.argv[3]) if len(sys.argv) > 3 else None
root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
chart = os.path.join(root, "tests/charts/stop.bms")
KEY_START_MS, KEY_GAP_MS, SETTLE_MS = 2000, 300, 2000
# Share of pixels allowed to differ by more than the noise level. Play moves with the clock.
EXACT, MOVING = 0.002, 0.06


def tab(i, *more):
    return ["F10"] + ["Down"] * i + list(more)


SCREENS = {
    "select_root": ([], [], EXACT),
    "select_shortcuts": (["F1"], [], EXACT),
    "select_actions": (["Return", "Return", "Down", "Tab"], [], EXACT),
    "select_library": (["Return"], [], EXACT),
    "select_songs": (["Return", "Return", "Down"], [], EXACT),
    "select_options": (["F4", "F5"], [], EXACT),
    "select_assist": (["O"] + ["Down"] * 6 + ["Right", "Escape"], [], EXACT),
    "select_search": (["F6"], [], EXACT),
    "select_quit": (["Escape"], [], EXACT),
    "select_courses": (["Up", "Return"], [], EXACT),
    "select_ir": (["Return", "Return", "Down", "F9"], [], EXACT),
    "practice": (["Return", "Return", "Down", "P"], [], EXACT),
    "settings_tabs": (tab(0), [], EXACT),
    "settings_library": (tab(0, "Return"), [], EXACT),
    "settings_tables": (tab(1, "Return"), [], EXACT),
    "settings_play": (tab(2, "Return"), [], EXACT),
    "settings_assist": (tab(3, "Return"), [], EXACT),
    "settings_audio": (tab(4, "Return"), [], EXACT),
    "settings_display": (tab(5, "Return"), [], EXACT),
    "settings_skin": (tab(6, "Return"), [], EXACT),
    "live_skin": (["Return", "Return", "Down", "F3"], [], MOVING),
    "settings_timing": (tab(7, "Return"), [], EXACT),
    "settings_edit": (tab(7, "Return", "Return"), [], EXACT),
    "settings_scores": (tab(8, "Return"), [], EXACT),
    "settings_online": (tab(9, "Return"), [], EXACT),
    "settings_controls": (tab(10, "Return"), [], EXACT),
    "settings_capture": (tab(10, "Return", "Down", "Return"), [], EXACT),
    "play": ([], [chart, "--auto"], MOVING),
    "play_osu": ([], [chart, "--auto"], MOVING),
    "play_video": ([], [], MOVING),
    "play_double": ([], [os.path.join(root, "tests/charts/double.bme"), "--auto"], MOVING),
    "result": ([], [chart, "--auto"], EXACT),
    "versus_lounge": (["Return", "Return", "Down", "V"], [], EXACT),
}
# The versus screen needs a sign-in, not a server: this IR answers nobody.
SIGNED_IN = {"ir_url": "http://127.0.0.1:1", "ir_token": "t"}
RESULT_MS = 30000


def render(name):
    pressed, args, _ = SCREENS[name]
    path = os.path.join(out, name + ".bmp")
    wait = KEY_START_MS + len(pressed) * KEY_GAP_MS + SETTLE_MS
    if name == "result":
        wait = RESULT_MS
    with tempfile.TemporaryDirectory() as data:
        cfg = os.path.join(data, "actuon", "actuon")
        os.makedirs(cfg)
        if name == "play_video":
            # A small movie forces upscaling before the decoder has delivered its first frame.
            subprocess.run(["ffmpeg", "-loglevel", "error", "-f", "lavfi", "-i",
                            "color=magenta:s=128x128:r=25:d=8", "-c:v", "mpeg1video", "video.mpg"],
                           cwd=data, check=True)
            song = os.path.join(data, "video.bms")
            with open(song, "w") as f:
                f.write("#TITLE Video\n#BPM 120\n#BMP01 video.mpg\n#00004:01\n#00111:01\n#00411:01\n")
            args = [song, "--auto"]
            wait = 6500
        config = {"roots": [os.path.join(root, "tests/charts")], "tables": [], "ir_url": SIGNED_IN["ir_url"]}
        if name == "play_osu":
            config["skin"] = os.path.join(data, "skin.ini")
            with open(config["skin"], "w") as f:
                f.write("[Mania]\nKeys: 8\nColumnStart: 120\n")
        with open(os.path.join(cfg, "config.json"), "w") as f:
            json.dump({**config, **(SIGNED_IN if name.startswith("versus") else {})}, f)
        # xvfb-run -a races when several start at once, so each screen gets its own display.
        display = str(100 + list(SCREENS).index(name))
        cmd = ["xvfb-run", "-n", display, "-s", "-screen 0 1280x720x24", binary, *args, "--null-audio", "--shot", path, "--shot-after-ms", str(wait)]
        if pressed:
            cmd += ["--shot-keys", ",".join(pressed)]
        env = {**os.environ, "XDG_DATA_HOME": data}
        env.pop("WAYLAND_DISPLAY", None)
        subprocess.run(cmd, env=env, cwd=root, check=True, timeout=wait / 1000 + 60, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return name


def pixels(path):
    with open(path, "rb") as f:
        data = f.read()
    return data[int.from_bytes(data[10:14], "little"):]


def difference(a, b):
    if len(a) != len(b):
        return 1.0
    changed = sum(1 for i in range(0, len(a), 4) if max(abs(a[i] - b[i]), abs(a[i + 1] - b[i + 1]), abs(a[i + 2] - b[i + 2])) > 8)
    return changed / (len(a) / 4)


os.makedirs(out, exist_ok=True)
with concurrent.futures.ThreadPoolExecutor(4) as pool:
    list(pool.map(render, SCREENS))
failed = 0
for name, (_, _, allowed) in SCREENS.items():
    new = pixels(os.path.join(out, name + ".bmp"))
    assert any(new), f"{name}: empty image"
    if name == "play_video":
        assert sum(new[i] > 180 and new[i+1] < 60 and new[i+2] > 180
                   for i in range(0, len(new), 4)) > 10000, "missing magenta video frame"
    if baseline and not os.path.exists(os.path.join(baseline, name + ".bmp")):
        print(f"new  {name}")
    elif baseline:
        d = difference(pixels(os.path.join(baseline, name + ".bmp")), new)
        ok = d <= allowed
        failed += not ok
        print(f"{'ok  ' if ok else 'DIFF'} {name}: {d * 100:.2f}% of pixels changed")
print(f"{len(SCREENS)} screens rendered in {out}")
sys.exit(1 if failed else 0)
