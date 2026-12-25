# liveness (Zig)

A Zig port of [`liveness.py`](../liveness.py): same behaviour, same options, same log lines, but one
small native binary instead of Python + OpenCV. See the [top-level README](../README.md) for what the
program does, how to use it and its limits; this file covers what is different.

## Build

Needs [Zig](https://ziglang.org/download/) 0.17.1 (developed with exactly that) and a C library
(glibc or musl; libc is used only for `localtime_r` and `realpath`). No other dependencies and no
downloads: the face-detection cascade is in `data/` and is turned into Zig constants at build time.

```sh
cd zig
zig build                      # release build (ReleaseFast) in zig-out/bin/liveness, about 300 KB
zig build -Dtarget=x86_64-linux-musl   # static binary, no shared libraries
zig build test                 # unit tests
zig build test -Doptimize=safe # ... with runtime safety checks
```

Run it exactly like the Python version:

```sh
zig-out/bin/liveness --list-cameras
zig-out/bin/liveness --timeout 5 --lock-cmd 'echo would lock'
zig-out/bin/liveness
```

## Debian package and systemd service

`debian/` holds the packaging. It builds one binary package, `liveness` (amd64), containing
`/usr/bin/liveness`, a man page, and a systemd **user** service, `liveness.service`.

```sh
sudo apt install build-essential debhelper   # dpkg-buildpackage and debhelper
cd zig                                 # the source root is zig/, not the repository root
dpkg-buildpackage -us -uc -b           # unsigned, binary only; takes about 80 s with the tests
sudo apt install ../liveness_0.1.0_amd64.deb
```

The `.deb` (and the `.buildinfo` and `.changes` files) are written to the directory above `zig/`, the
repository root. Zig 0.17.1 is not packaged in Debian, so it is not in `Build-Depends`: `debian/rules`
uses the `zig` found in `PATH`, or the one named by `ZIG` (`ZIG=~/.local/bin/zig dpkg-buildpackage ...`),
and stops with a message if there is none. The build targets `x86_64-linux-gnu` with Zig's baseline CPU
(not the build machine's), keeps all Zig caches in `zig/.zig-cache/`, runs `zig build test` (skipped with
`DEB_BUILD_OPTIONS=nocheck`) and links against glibc (`libc6 >= 2.16`). Only amd64 is built and
tested.

**The service is a user service because liveness needs the user's session.** It talks to the session D-Bus
and the screen locker, which exist only after login, so a system service started at boot could neither
query nor lock anything. The unit is `WantedBy=graphical-session.target`: it starts with the desktop
session (at boot with automatic login, right after login otherwise) and stops with it. The package enables
it for every user (a symlink in `/etc/systemd/user/graphical-session.target.wants/`); users stay in control:

```sh
systemctl --user status liveness           # is it running, and what did it log
journalctl --user -u liveness -f           # follow the log
systemctl --user disable --now liveness    # turn it off for yourself
systemctl --user edit --full liveness      # change the options (the ExecStart line)
```

Things to know:

* **It watches the camera of every user who logs in to a graphical session**, because of the global
  enable. To package it disabled instead, add `--no-enable` to `dh_installsystemduser` in `debian/rules`.
* The user needs access to the camera, normally membership in the `video` group
  (`sudo adduser $USER video`, then log in again). Without it the service fails at start-up, as the
  program does when run by hand.
* It exits at start-up when no camera works or the lock state cannot be queried; the unit restarts it
  every 30 s (`Restart=on-failure`), so a camera that appears late is picked up. On a machine without a
  usable camera this is an endless, harmless loop of one log line per attempt.
* Installing or upgrading the package does not start the service in the running session; log in again
  or `systemctl --user start liveness`.

## How it differs from the Python version

* **No OpenCV.** The Haar cascade detector (`src/detect.zig`) is a port of the parts of OpenCV's
  `CascadeClassifier::detectMultiScale` that are used here, with the same parameters
  (`scaleFactor` 1.1, `minNeighbors` 5, `minSize` 30 at 320 px width). On the 68 pictures I compared
  (52 webcam frames and variants of them, 16 rescaled sample photos; OpenCV finds a face in 9) it gives
  the same face / no-face answer as OpenCV on every one. It is not bit-exact: OpenCV's bilinear resize and
  float arithmetic round slightly differently, so a borderline window is occasionally accepted by one and
  not the other (the raw candidate windows were identical in 58 of 68 pictures and differed by one to
  three windows in the rest, never by a whole face). The sample is small and mostly one room; treat it as
  evidence that the port is faithful, not as proof. Raw windows are
  clustered as OpenCV does; only the "is there a face" answer is computed, not the face rectangle.
* **No V4L2 library either.** `src/camera.zig` talks to `/dev/videoN` with ioctls and mmap'd buffers
  and reads only the luma plane of YUYV, so no colour conversion happens at all.
  **Limitation:** the camera must offer YUYV (uncompressed) at 640x480 or the nearest size the driver picks.
  Cameras that only deliver MJPEG are reported as unusable; OpenCV handles those, this port does not (yet).
* It still runs `dbus-send` for the lock-state query and the default lock command, and `/bin/sh -c` for
  `--lock-cmd`, exactly as before.
* Option parsing accepts `--opt value` and `--opt=value` but not argparse's unambiguous prefixes
  (`--cam 32`). Error messages for camera failures gain a parenthesised reason, for example
  `cannot read from camera /dev/video0 (VIDIOC_STREAMON)`.
* Ctrl-C ends the program with status 0, as the Python version does; SIGTERM is not handled specially.

## Layout

| File | Purpose |
|---|---|
| `src/main.zig` | command line, the watch loop, lock-state queries |
| `src/camera.zig` | V4L2 capture, camera discovery (`--list-cameras`) |
| `src/detect.zig` | integral images, resizing, Haar cascade, clustering |
| `src/sys.zig` | time, logging, signals, child processes (raw Linux syscalls) |
| `tools/gencascade.zig` | build step: cascade XML to Zig constants |
| `tools/detect_pgm.zig` | developer tool: run the detector on a PGM image (to compare with OpenCV) |
| `data/haarcascade_frontalface_default.xml` | OpenCV's cascade, unchanged (Intel licence in the file header) |

## CPU and memory compared with the Python version

Measured on one machine (Intel Core Ultra 7 365, 8 cores, Linux 7.3.8, `intel_pstate` powersave governor,
USB webcam delivering YUYV 640x480), default settings (one check every 3 s), each program run for
90 s (empty room, two runs) and 60 s (a face in view, one run). Both versions drive the same camera one after
the other. A no-op `dbus-send` replacement on `PATH` kept the lock state "unlocked" so the camera path
runs; the real `dbus-send` costs 2.7 ms CPU per check (about 0.09% of a core) and is identical for both,
so it is left out. CPU is the process's own user+system time from `/proc/PID/stat`, memory is sampled from
`/proc/PID/status` and `smaps_rollup` every 0.1 s. "Steady" excludes the first 10 s (start-up).

| | Python 3.14 + OpenCV 4.14 | Zig, glibc (dynamic) | Zig, musl (static) |
|---|---|---|---|
| CPU, steady state, empty room | 2.05 / 2.19 % of one core | 0.99 / 1.04 % | 1.14 / 1.13 % |
| CPU, steady state, face in view | 2.26 % | 1.06 % | 1.14 % |
| CPU incl. start-up (90 s run) | 2.85 s, 3.25 s | 0.89 s, 0.95 s | 1.04 s, 1.01 s |
| CPU per check (steady, empty room) | about 63 ms | about 30 ms | about 34 ms |
| Peak RSS (VmHWM) | 71 MB | 3.9-4.0 MB | 2.1 MB |
| Typical RSS between captures | 67 MB | 2.9 MB | 1.2 MB |
| PSS (typical / peak) | 58 / 62 MB | 1.5 / 2.7 MB | 1.2 / 2.4 MB |
| Virtual size | 1.5 GB | 4 MB | 1.8 MB |
| Threads | 15 | 1 | 1 |
| Context switches in 90 s | about 1900 | about 740 | about 740 |
| Installed size | 217 MB (`.venv`) | 306 KB | 384 KB |

So in steady state the Zig version needs about half the CPU and, by peak RSS, about 1/18 (glibc) to 1/34
(musl static) of the memory. Python's start-up (importing OpenCV and NumPy) costs another second of CPU once.

Where the time goes (per check, from a separate run): the Zig version spends about 1 ms enumerating
`/dev/video*`, 3.4 ms capturing and downscaling, and 21-25 ms detecting (almost all user time; in a
31 s run the Zig process used 20 ms of kernel time and Python, including its start-up, 530 ms). The detector itself, measured warm on 320x240 frames, takes
6.2 ms against OpenCV's 13.4 ms on an empty-room frame and 13.7 ms against 32.7 ms on a frame with a face. In the
running program it takes three to four times longer than that because each check is a 6 ms burst
after three seconds of idleness and the CPU is still near its minimum clock when it starts (repeating
the same detection 5 times in a fresh process costs 20 ms each, 400 times 6.2 ms each). That inflates the
CPU time of both versions; the ratio between them is what carries over to other machines.

Not measured: battery power (RAPL is root-only here), camera and USB power, other cameras, other
CPUs. One machine and few runs: the two empty-room runs agree to within 10%, the face-in-view
figures are a single run.
