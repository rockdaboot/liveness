#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Tim Rühsen
# SPDX-License-Identifier: MIT
"""Lock the screen when no face has been seen by the webcam for a while.

Every --interval seconds the camera is opened, one frame is taken and the camera
is closed again (there is no permanent video stream); the frame is checked for a
face (detection only, not recognition). If no face is seen for --timeout
seconds, --lock-cmd is run. While the screen is locked the camera is not used
and detection is paused until the screen is unlocked again.

The camera is found automatically (see --camera and --list-cameras).

Startup fails (non-zero exit) if no camera can deliver a frame or the lock
state cannot be queried, so a broken setup is never mistaken for a working one.
Once running, a camera that is unavailable is retried (and searched for again)
and never causes a lock.
"""

import argparse
import glob
import os
import re
import subprocess
import sys
import time

import cv2

# One thread costs about a third of the CPU time of OpenCV's default thread pool for this
# small workload, and does not wake every core (measured: 28 ms vs 79 ms per detection).
cv2.setNumThreads(1)

# Frames are analysed at this width. The detector is scale-invariant, so smaller is cheaper;
# the minimum face size is relative to it (30 px of 320 == 60 px of 640).
DETECT_WIDTH = 320
MIN_FACE = 30
SCALE_FACTOR = 1.1  # 1.2 was measurably less reliable (69% vs 94% of frames with a face in view)
WARMUP_FRAMES = 3  # frames discarded after opening, so auto-exposure can settle

# Same D-Bus service as the lock-state query; works without a logind session scope
# (e.g. from a systemd user service, where a bare `loginctl lock-session` has no session).
# --print-reply is required: without it dbus-send fires and forgets and kscreenlocker does not lock.
DEFAULT_LOCK_CMD = (
    "dbus-send --session --print-reply --dest=org.freedesktop.ScreenSaver /ScreenSaver "
    "org.freedesktop.ScreenSaver.Lock"
)

SCREENSAVER_GET_ACTIVE = [
    "dbus-send", "--session", "--print-reply",
    "--dest=org.freedesktop.ScreenSaver", "/ScreenSaver",
    "org.freedesktop.ScreenSaver.GetActive",
]


def log(msg):
    print(f"{time.strftime('%H:%M:%S')} {msg}", flush=True)


def screen_locked():
    """True/False if the screen locker is/is not active; None if the state cannot be determined.

    Uses org.freedesktop.ScreenSaver, which KDE Plasma implements.
    """
    try:
        out = subprocess.run(SCREENSAVER_GET_ACTIVE, capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if out.returncode != 0:
        return None
    if "boolean true" in out.stdout:
        return True
    if "boolean false" in out.stdout:
        return False
    return None


def wait_for(locked, timeout=None):
    """Poll until the lock state equals `locked`; False if `timeout` expired first.

    An undeterminable state (None) never matches, so it is waited out like a mismatch.
    """
    deadline = None if timeout is None else time.monotonic() + timeout
    while screen_locked() != locked:
        if deadline is not None and time.monotonic() >= deadline:
            return False
        time.sleep(1)
    return True


class CameraError(Exception):
    """The camera could not be opened or read (unplugged, busy, suspended, ...)."""


def video_devices():
    """All /dev/video* nodes, USB devices first (they are almost always real webcams), then by number."""
    def key(path):
        name = os.path.basename(path)
        try:
            usb = "/usb" in os.path.realpath(f"/sys/class/video4linux/{name}/device")
        except OSError:
            usb = False
        return (not usb, int(re.sub(r"\D", "", name) or 0))
    return sorted(glob.glob("/dev/video[0-9]*"), key=key)


def device_name(path):
    try:
        node = os.path.basename(os.path.realpath(path))  # also accepts /dev/v4l/by-id/... symlinks
        with open(f"/sys/class/video4linux/{node}/name") as f:
            return f.read().strip()
    except OSError:
        return os.path.basename(path)


def stable_path(path):
    """A /dev/v4l/by-id name for `path` if udev provides one (it survives renumbering)."""
    real = os.path.realpath(path)
    for link in sorted(glob.glob("/dev/v4l/by-id/*")):
        if os.path.realpath(link) == real:
            return link
    return None


def capture_frame(path):
    """Open the camera, take one frame, release the camera."""
    cap = cv2.VideoCapture(path, cv2.CAP_V4L2)
    try:
        if not cap.isOpened():
            raise CameraError(f"cannot open camera {path}")
        # grab() without retrieve() skips the costly decode of the frames we throw away.
        for _ in range(WARMUP_FRAMES):
            if not cap.grab():
                raise CameraError(f"cannot read from camera {path}")
        ok, frame = cap.retrieve()
        if not ok:
            raise CameraError(f"cannot read from camera {path}")
        return frame
    finally:
        cap.release()


def list_cameras():
    """Print the video devices that deliver a frame, with names to pin one via --camera."""
    found = skipped = 0
    for path in video_devices():
        try:
            capture_frame(path)
        except CameraError:
            skipped += 1
            continue
        found += 1
        print(f"{path}  {device_name(path)}")
        if stable_path(path):
            print(f"    stable name: {stable_path(path)}")
    print(f"{found} usable camera(s); {skipped} other video node(s) deliver no frames "
          "(metadata nodes, raw MIPI sensors, busy devices)")
    return found


class FaceDetector:
    def __init__(self, camera="auto"):
        path = cv2.data.haarcascades + "haarcascade_frontalface_default.xml"
        self.cascade = cv2.CascadeClassifier(path)
        if self.cascade.empty():
            sys.exit(f"cannot load cascade {path}")
        self.auto = camera == "auto"
        # An explicit camera is a device path, or a bare number meaning /dev/video<N>.
        self.explicit = None if self.auto else (f"/dev/video{camera}" if camera.isdigit() else camera)
        self.device = None  # the camera that delivered the last frame

    def _candidates(self):
        if not self.auto:
            return [self.explicit]
        devices = video_devices()  # searched anew each time: a replugged camera may get a new number
        if self.device in devices:  # the known-good one first, so the common case is a single open
            devices.remove(self.device)
            devices.insert(0, self.device)
        return devices

    def _capture(self):
        errors = []
        for path in self._candidates():
            try:
                frame = capture_frame(path)
            except CameraError as e:
                errors.append(e)
                continue
            self.device = path
            return frame
        if self.auto:
            raise CameraError(f"no usable camera found (tried {len(errors)} video devices)")
        raise errors[0]

    def face_present(self):
        frame = self._capture()
        try:
            gray = cv2.cvtColor(frame, cv2.COLOR_BGR2GRAY)
            h, w = gray.shape
            if w > DETECT_WIDTH:
                gray = cv2.resize(gray, (DETECT_WIDTH, h * DETECT_WIDTH // w), interpolation=cv2.INTER_AREA)
            faces = self.cascade.detectMultiScale(
                gray, scaleFactor=SCALE_FACTOR, minNeighbors=5, minSize=(MIN_FACE, MIN_FACE)
            )
        except cv2.error as e:  # e.g. an empty or corrupt frame
            raise CameraError(f"bad frame from camera {self.device}: {e}") from e
        return len(faces) > 0


def preflight(det):
    """Exit with an error unless the lock state is queryable and a camera yields a frame."""
    if screen_locked() is None:
        sys.exit(
            "error: cannot query the screen lock state via org.freedesktop.ScreenSaver "
            "(is dbus-send installed and a supported desktop, e.g. KDE Plasma, running?)"
        )
    try:
        det.face_present()  # a frame is required; a face is not
    except CameraError as e:
        sys.exit(f"error: {e}; see --list-cameras and --camera (README)")


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--camera", default="auto",
                   help="'auto' (default: first USB camera that delivers a frame), a number N "
                        "for /dev/videoN, or a device path such as /dev/v4l/by-id/...")
    p.add_argument("--interval", type=float, default=3.0, help="seconds between checks (default 3)")
    p.add_argument("--timeout", type=float, default=30.0, help="seconds without a face before locking (default 30)")
    p.add_argument("--lock-cmd", default=DEFAULT_LOCK_CMD, help="shell command that locks the screen")
    p.add_argument("--list-cameras", action="store_true", help="list usable cameras and exit")
    args = p.parse_args()

    if args.list_cameras:
        sys.exit(0 if list_cameras() else 1)

    det = FaceDetector(args.camera)
    preflight(det)
    last_device = None
    try:
        while True:
            if screen_locked() is True:  # also covers manual locks
                log("screen locked, waiting for unlock")
                wait_for(False)
                log("screen unlocked")

            last_seen = time.monotonic()
            camera_ok = None  # None: not yet sampled; False: unavailable, retrying
            while True:
                start = time.monotonic()
                if screen_locked() is True:  # locked by someone else (manual, idle timeout)
                    break
                try:
                    present = det.face_present()
                except CameraError as e:
                    # Without a camera we know nothing, so never lock on that basis.
                    # Retry, and give a fresh grace period once it is back.
                    present = None
                    if camera_ok is not False:
                        log(f"{e}; retrying every {args.interval:g}s, not locking while it is unavailable")
                        camera_ok = False
                if present is not None:
                    if det.device != last_device:
                        log(f"using camera {det.device} ({device_name(det.device)})")
                        last_device = det.device
                    if camera_ok is not True:
                        log("watching" if camera_ok is None else "camera is back, watching")
                        camera_ok = True
                        last_seen = start
                    if present:
                        last_seen = start
                    elif start - last_seen >= args.timeout:
                        log(f"no face for {args.timeout:g}s, locking")
                        rc = subprocess.run(args.lock_cmd, shell=True, stdout=subprocess.DEVNULL).returncode
                        if rc != 0:
                            log(f"lock command exited with status {rc}")
                        break
                time.sleep(max(0.0, args.interval - (time.monotonic() - start)))

            if not wait_for(True, timeout=10):
                log("screen did not report locked within 10s; resuming detection")
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
