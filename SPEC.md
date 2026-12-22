# liveness: spec

## Goal

A "Face ID"-style lock for Linux/KDE Plasma. **Current scope (relaxed):** lock the screen when no face is
seen by the webcam. Unlocking stays manual. Face *unlocking* is out of scope.

## Requirements (as given)

1. Python program; grab a frame from the camera every 1 s [changed by user 2026-12-18: every 3 s, one picture per check, no permanent stream] and detect whether a face is present
   (detection only, not recognition).
2. No face for 30 s: run a command that locks the screen.
3. After locking, stop detection (release the camera); start again once the screen is unlocked.

Explicit specs must not be silently deviated from. Flag any deviation and why.

## Current state

`liveness.py` implements 1-3 with OpenCV Haar cascade. Options: `--camera`, `--interval` (1), `--timeout` (30),
`--lock-cmd` (default: D-Bus `org.freedesktop.ScreenSaver.Lock` via `dbus-send --print-reply`; without `--print-reply` it does NOT lock (verified); a bare `loginctl lock-session` fails from shells/services outside the session scope, as seen here). No commits yet, no tests.

Deviation/addition to confirm: detection also pauses on locks not caused by this tool (manual, idle timeout),
so the camera is never used behind the lock screen and no immediate re-lock follows an unlock.

Verified: camera 32 opens and detects a face; startup logs `watching`.
**Not verified:** the no-face timeout, the real lock, resume after unlock, and that
`org.freedesktop.ScreenSaver.GetActive` reports kscreenlocker state correctly (only seen returning `false` while unlocked).
First test: `.venv/bin/python liveness.py --camera 32 --timeout 5` (covers the camera, then lock/unlock).

Camera errors (added 2026-12-18; not in the original requirements): open/read failures no longer crash the
script. It logs once, retries every 5 s, **never locks while the camera is unavailable** (fail-open, so a
busy/unplugged camera cannot lock you out mid-call), and gives a fresh grace period once it is back.
Verified with a nonexistent camera (99) and one that opens but yields no frames (0). **Not verified:** the
"camera is back" recovery path. OpenCV prints its own WARN lines on every retry.

Startup is strict (2026-12-18, review findings 1+2): `preflight()` exits 1 unless the lock state is queryable
and the camera yields one frame (a face is not required); `screen_locked()` is tri-state (`True`/`False`/`None`)
and `None` never counts as locked or unlocked. Verified: camera 0 (no frames), 99 (absent), no `dbus-send`, no
session bus all exit 1 with a message; camera 32 starts and watches. Fail-open applies only after a successful start.

Lock-state query and default lock command use `org.freedesktop.ScreenSaver`, tested on KDE only.
Scope (user, 2026-12-18): the project only solves forgetting to lock; unlocking is explicitly not a goal.

Performance work (2026-12-18, user request: reduce CPU, stay reliable; battery not pursued):
- Measured before: 13.1% of one core (Python 12.7% + dbus-send 0.4%) at 1 s interval with a permanent stream,
  640x480 YUYV 25 fps, 8 cores. ~90% was `detectMultiScale` (79-88 ms CPU/check on OpenCV's 8-thread pool; 28 ms single-threaded).
- Now: **2.2% of one core** (0.27% of machine), 90 s at default 3 s interval, face in view. Changes: `cv2.setNumThreads(1)`;
  analyse at 320 px width with min face 30; one open/capture/close per check (warm-up 3 frames via `grab()` only).
- Rejected: `scaleFactor` 1.2 (69% of frames with a face detected vs 94% for 1.1, 32 frames each); `equalizeHist` (no gain, 5/8 on one config).
- Reliability: per-frame hit rate 55/60 = 92% (face in view; misses isolated or pairs); open+capture ~1.15 s wall per check.
  Strict run (`--timeout 9` = 3 consecutive misses, 120 s): 1 lock. Cause unknown (user may have looked away). The default 30 s
  needs ~10 consecutive misses; not tested over a long period.
- Not measured: battery/power (laptop on AC, RAPL root-only), camera/USB power, CPU with no face (cost likely similar).
- Sample sizes are small (8 frames/config in the config study); treat the 1.1-vs-1.2 gap as indicative, not proven.

Camera auto-detection (2026-12-18, user request): `--camera` defaults to `auto`; also accepts N (=/dev/videoN) or a path.
`video_devices()` lists `/dev/video*`, USB first (sysfs realpath contains `/usb`) then by number; each check tries
the last-good device first, then the others, using the first that yields a frame (probe == capture, so no double open).
No VIDIOC_QUERYCAP: probing already rejects metadata and raw-MIPI nodes (instant failure) and also proves usability.
The search is repeated on every check, so a replugged camera with a new number is found again. `--list-cameras`
prints usable cameras plus their by-id names. Several cameras: first USB one wins, logged as `using camera ...`;
if it is busy the next candidate may be used silently-but-logged. Verified here: auto, `--camera auto|32|by-id path`,
bad targets (0, 33, /dev/video99 exit 1), `--list-cameras`, and a **simulated** unplug/replug-with-new-numbers
(`video_devices` monkeypatched): logs `no usable camera found`, no lock, then `camera is back`. That also covers the
previously unverified recovery path, but not a real unplug. **Not tested:** two real cameras, an IR camera.

## Zig port (2026-12-22, user request)

`zig/` holds a rebuild of `liveness.py` in Zig 0.17.1 (installed to `~/.local/opt/zig-x86_64-linux-0.17.1`,
symlinked as `~/.local/bin/zig`; tarball checksum verified). Same options, log lines and loop; see `zig/README.md`.
It has its own Haar cascade detector (port of OpenCV's `detectMultiScale`) and raw V4L2 capture (YUYV only).
Verified: unit tests (`zig build test`, also `-Doptimize=safe`); detector parity with cv2 on 68 images (same
face/no-face on all, raw windows identical on 58); `--list-cameras` output identical; lock / wait / unlock / resume
cycle and no-lock-with-face against a mock `dbus-send`; bad `--camera` values exit 1.
**Not verified:** a real lock via D-Bus (the screen was locked/unlocked by the user during the session), the camera
recovery path, cameras without YUYV (MJPEG-only cameras are reported unusable: a gap versus OpenCV), long-term reliability.
Benchmark (steady state, default 3 s interval): Python 2.1-2.3% of a core / 67 MB RSS; Zig 1.0-1.1% / 2.9 MB (glibc)
or 1.1% / 1.2 MB (musl static). Details and caveats in `zig/README.md`.

## Environment facts

- Debian, kernel 7.3.8, KDE Plasma (version not checked; run `plasmashell --version`), Python 3.14.10, `uv` available.
- `/dev/video0`-`31` are raw Intel IPU7 MIPI nodes: **no frames via plain V4L2** (open succeeds, grab fails in ~0 ms).
  The USB "1080P Webcam" is `/dev/video32` (33 is its metadata node, not openable by OpenCV). Stable name:
  `/dev/v4l/by-id/usb-SJ-180517-N_1080P_Webcam-video-index0`.
- OpenCV pinned `<5`: 5.x has no `CascadeClassifier` in the main module (4.14.0 installed).
- No IR camera confirmed (not asked/checked).

## Known limits / open questions

- Photo spoofing: any face-like image counts. No liveness check.
- Camera stays open while watching: Plasma shows its camera indicator the whole time; a video call may conflict.
  Not yet checked whether a call app and this script can share the device.
- Haar cascade misses profile/dim faces; single-frame misses are absorbed by the 30 s window.

## Possible next steps (not requested yet)

1. Verify the lock/unlock cycle; fix whatever breaks.
2. systemd user service to start at login.
3. Recognize *your* face (not any face): ONNX SCRFD+ArcFace or dlib, with an enrollment command.
4. Camera sharing: release the camera between samples, or skip when busy.
5. Rewrite in Rust, Go, Zig or C if it grows (user's usual language).

## Prior art (searched, maintenance not verified)

- [facelock](https://github.com/luca-viola/facelock): current version is GNOME-only (Shell extension, InsightFace);
  an older Python/Qt version is on its `legacy` branch (KDE support unchecked).
- Face *unlock* via PAM, if wanted later: [Howdy](https://wiki.archlinux.org/title/Howdy) (known kscreenlocker
  issues: [KDE bug 454627](https://bugs.kde.org/show_bug.cgi?id=454627)), Rust alternatives
  [howrs](https://github.com/Eason0729/howrs), [facegate](https://github.com/me02329/facegate),
  [visage](https://github.com/sovren-software/visage), [Biopass](https://github.com/TickLabVN/biopass).
- Plasma 6.4+ can set tray entries to "Disabled" ([bug 489239](https://bugs.kde.org/show_bug.cgi?id=489239));
  relevant only if the camera indicator becomes annoying.

## Restart

```sh
cd ~/go/src/github.com/rockdaboot/liveness && claude
```

Then: "Read SPEC.md and continue."
