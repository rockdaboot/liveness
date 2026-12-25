# liveness

Locks your screen when you walk away and forget to.

**PoC** This is a Proof of Concept. Use at your own risk.

A small Python program watches your webcam. Every 3 seconds it takes one picture and looks for a face.
If it sees none for 30 seconds, it locks the screen. While the screen is locked it does not touch the
camera; it starts again after you unlock.

**Scope:** liveness solves one problem, forgetting to lock a machine when you leave it. It does not
unlock anything. You unlock the screen as usual, with your password. It also does not recognise *who*
is in front of the camera, only that *a* face is.

It is deliberately simple: one Python file, one dependency (OpenCV), no model downloads, no
background services, no root. It is also cheap: about 2% of one CPU core while watching (measured on
an 8-core laptop with a 640x480 USB webcam), and the camera is only opened for about a second per check.

There is also a Zig port in [`zig/`](zig/README.md): one 300 KB binary, no Python, no OpenCV, about half
the CPU and about 1/20 of the memory (measured, see there). It can also be built as a Debian package
with a systemd user service that starts it with your desktop session.

## Requirements

- **Linux** with a webcam that exposes a V4L2 capture device (`/dev/videoN`). USB webcams work.
  Laptop cameras wired through raw MIPI/IPU interfaces (for example Intel IPU6/IPU7) usually do not
  deliver frames over plain V4L2 and cannot be used; liveness skips them when looking for a camera.
- **A desktop whose screen locker implements `org.freedesktop.ScreenSaver`** on the session D-Bus
  (`Lock` and `GetActive`). **KDE Plasma** does, and it is the only desktop this has been tested on
  (Plasma 6.7, X11). Other desktops (GNOME, Xfce, MATE, Cinnamon, ...) may use different D-Bus names;
  I have not checked, so treat them as unsupported. liveness refuses to start if it cannot query the
  lock state, so you will find out immediately. Wayland should work, since only V4L2 and D-Bus are
  used, but it is untested.
- **Python 3** (developed on 3.14) and the `dbus-send` command (package `dbus` or `dbus-bin`,
  normally already installed).
- **OpenCV**, installed from `requirements.txt` (`opencv-python-headless`, pinned below 5 because 5.x
  removed the face detector from the main module).
- Permission to open the camera: on most distributions your user must be in the `video` group.

## Install

With [uv](https://docs.astral.sh/uv/):

```sh
git clone https://github.com/rockdaboot/liveness.git && cd liveness
uv venv
uv pip install -r requirements.txt
```

Without uv, create a virtual environment and install into it (Debian and Ubuntu need the
`python3-venv` package for the first step):

```sh
python3 -m venv .venv
.venv/bin/pip install -r requirements.txt
```

## Use

liveness finds the camera by itself: it tries the USB video devices first, then the rest, and uses
the first one that delivers a picture. See what it will find with:

```sh
.venv/bin/python liveness.py --list-cameras
```

Try it without locking anything, using a short timeout and a harmless command:

```sh
.venv/bin/python liveness.py --timeout 5 --lock-cmd 'echo would lock'
```

You should see `using camera ...` and `watching`. Cover the camera: after 5 seconds it prints `no face for 5s, locking`.
Then run it for real:

```sh
.venv/bin/python liveness.py
```

It runs in the foreground until you press Ctrl-C. To start it at login, use your desktop's autostart
mechanism or a systemd user service (not covered here). Wherever you start it from, it needs the
session's D-Bus and the camera.

| Option | Default | Meaning |
|---|---|---|
| `--camera X` | `auto` | `auto`, a number N for `/dev/videoN`, or a device path |
| `--interval S` | `3` | seconds between checks |
| `--timeout S` | `30` | seconds without a face before locking |
| `--list-cameras` | | print the usable cameras and exit |
| `--lock-cmd CMD` | D-Bus `org.freedesktop.ScreenSaver.Lock` | shell command that locks the screen |

## Behaviour worth knowing

- **Startup is strict.** It exits with an error if no camera delivers a frame or the lock state
  cannot be queried. A wrong `--camera` is reported immediately and not left running without effect.
- **Several cameras:** `auto` takes the first USB camera that works and logs which one it chose. To
  use another, pick it from `--list-cameras` and pass it as `--camera`. The list also shows a stable
  name under `/dev/v4l/by-id/`, which survives reboots and replugging, unlike the `/dev/videoN` number.
  An infrared camera (as in Windows-Hello-style laptops) is a separate device and could be the one
  chosen; I have not tested that.
- **A camera that goes away later is not a reason to lock.** If the camera becomes unavailable while
  running (unplugged, or held by another application such as a video call), it logs once, keeps trying
  at every check (searching again, so a camera that comes back under a different number is found),
  and does not lock. Once the camera is back you get a fresh 30 seconds. Most webcams
  can be opened by one application at a time, so a video call will pause liveness. Conversely, an
  application that opens the camera in the second liveness is using it may briefly get a "busy" error
  (I have not tested this).
- **Any lock pauses it**, including a manual lock or the desktop's idle lock. Nothing is captured
  until you unlock.
- **After every unlock you get a full 30 seconds** before it can lock again.
- **The camera blinks on every few seconds.** The camera is opened for about a second per check, then
  closed, so its LED and your desktop's camera indicator will flicker while you work. There is no
  permanent video stream. Images are processed in memory and never stored or sent anywhere.
- **Locking happens between 30 and 33 seconds after you leave**, because checks are 3 seconds apart.

## Limits

- It detects faces, not people: a photo, a poster or a face on another screen counts as present.
  Poor light or an unusual head angle can make you "disappear" for a moment: in a test with a face in
  view, 92% of single pictures contained a detected face, and the misses were isolated or in pairs. The
  30 second window absorbs that; if you still get unwanted locks, raise `--timeout`.
- It is a convenience for leaving the desk, not a security boundary. Someone sitting in front of the
  camera keeps the session unlocked, and up to `--timeout` seconds pass before it locks.

## License

MIT, see [LICENSE](LICENSE).
