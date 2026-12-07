# UVC camera support on the Orin

How UVC (USB Video Class) camera support is handled on the Orin.  UVC
cameras are addressed by the physical USB port they're plugged into rather
than by enumeration order or a device serial, so a camera swapped in for a
broken one is seen by the routing as the same slot — calibration being the
one thing that does not carry over (see assumptions).

## Goal

Support arbitrary USB cameras connected to the Orin, addressed by the
physical USB port they're plugged into.  A camera in robot location X is
cabled to a fixed USB port X', and when it breaks mid-event and is
physically replaced, the new camera is treated as the same slot by the
routing.

## Hardware

- **Carrier:** Seeed Studio reComputer Robotics J401, the original Orin
  devkit carrier, or the "super" carrier variant — any of the p3768-family
  carriers the tree's `conf/machine/include/p3768.inc` covers.  The J401
  is the FRC robot's carrier; the others share the same P3767 module and
  largely the same USB hub topology.
- **Module:** NVIDIA P3767-0005 (Orin Nano 8GB) on the J401.
- **Camera:** any standards-compliant UVC (USB Video Class) camera.  No
  vendor-specific driver is needed — `uvcvideo` is the mainline Linux UVC
  host driver and handles all conformant devices.

## What the Wrynose tree ships

UVC is fully mainline, so the Wrynose `linux-noble-nvidia-tegra` kernel
(`6.8.12-l4t-r39.2.1`, from
`repos/meta-tegra/recipes-kernel/linux/linux-noble-nvidia-tegra.inc`) ships
`uvcvideo` directly — there is no out-of-tree UVC driver to fetch.  The
tree additionally ships:

- `layers/meta-tegrademo/recipes-aos/configuration/aos-configuration/contents/etc/modprobe.d/uvc.conf`
  — a modprobe options file setting `quirks=128 bandwidth_quirk_divisor=16`,
  carried by the `aos-configuration` package.  The `bandwidth_quirk_divisor`
  caps the isochronous bandwidth a UVC stream can reserve, which matters on
  hubs shared with other USB devices; the `quirks=128` flag
  (`UVC_QUIRK_FIX_BANDWIDTH`) works around cameras that over-reserve
  bandwidth and block siblings.

Camera port identity is resolved in userspace (see the identity section
below), not by a udev rule.  The `uvc.conf` modprobe file stays.

## Where the missing drivers and BSP come from

Nothing is fetched.  The UVC host driver (`uvcvideo`) ships in the Wrynose
kernel, and the only tree-local artifact the camera path needs beyond the
kernel is the `uvc.conf` modprobe options, which is in place.

## How the layer is put together

There is no separate custom bblayer for UVC.  UVC support ships from
`meta-tegra`'s kernel plus the `aos-configuration` package's `uvc.conf`.
Consumers resolve the port in userspace (see the identity section below)
rather than opening a fixed `/dev/videoX` symlink.

## Camera identity is the connector port, not the device

The real requirement is **identity by physical port** so that a camera
swapped in for a broken one is seen by the routing as the same slot.  A
camera in robot location X is cabled to a fixed USB port X', and when it
breaks mid-event and is physically replaced, the new camera is on the same
port, so the routing, the `/dev/videoN` it surfaces as, and every
downstream consumer pick it up automatically.  Calibration is the one thing
that does *not* carry over — calibration is per-sensor, so a swapped camera
must be re-calibrated, or the pre-measured calibration file for that sensor
swapped in from elsewhere (see the assumption below).

The physical USB port is the right invariant for identity, not the device
serial.  A UVC camera populates an `ID_SERIAL` udev property from its USB
descriptor, but binding to the serial *breaks* on swap — a replacement
camera reports a different serial and would get a new name even though it's
on the same port.  The port is the invariant; the serial is not.

The one wrinkle is that `video4linux` enumeration order is not guaranteed
across boots, so the `/dev/videoN` minor that a given USB port gets isn't
fixed by the kernel in general — the *port* is, but the minor number can
shift.  The consuming code resolves "which `/dev/videoN` is on USB port
X?" in userspace at startup, using the kernel's own topology.  Three
mechanisms are available:

- the `ID_PATH_TAG` udev property that the `path_id` builtin computes for
  every `video4linux` device automatically — query with `udevadm info -q
  property -n /dev/videoN` or `pyudev`;
- the `/sys/class/video4linux/videoN/device` symlink back to the USB
  device node, whose path encodes the hub port — a pure-sysfs walk needs
  nothing from udev at all; or
- the media-controller entity name / `devpath` from `media-ctl -p`.

Resolving the port in userspace uses identifiers the kernel computes
anyway, with no rule file to maintain.  The exact match key (the
`ID_PATH_TAG` form for a given carrier's USB hub layout) is to be confirmed
from `udevadm info -q property -n /dev/videoN`, `media-ctl -p`, and
`/sys/class/video4linux/*/device` on the first booted board, and the lookup
is then written into the consumer.

## Design decisions

- **Port identity, not device serial.**  The physical USB port is the
  invariant a swapped camera shares with the one it replaces; the device
  serial is not, so consumers bind to the port.
- **Resolve the port in userspace, not via a udev rule.**  The kernel
  computes the port topology (`ID_PATH_TAG`, the sysfs `device` symlink)
  for every `video4linux` device automatically; consumers query it at
  startup.  This uses identifiers the kernel produces anyway, with no rule
  file to maintain as hub-port tag strings shift across JetPack/Yocto
  releases.
- **Stay on mainline `uvcvideo`.**  No vendor UVC driver is needed and
  none is fetched; UVC is a mature mainline subsystem and the Wrynose
  kernel's `uvcvideo` handles all conformant cameras.  The `uvc.conf`
  modprobe options stay because they tune bandwidth reservations for the
  Orin carriers' shared USB hubs, not because they're a driver.

## Assumptions

- **`ID_PATH_TAG` for USB is stable per physical port.**  The *structure*
  of the tag (encoding the hub port) is stable, but the exact prefix can
  shift across JetPack/Yocto releases, so the consumer matches on the port
  suffix, not on a hard-coded full tag.
- **The Orin carrier USB hub topology exposes four distinguishable ports.**
  A different carrier (e.g. the "super" variant) may expose a different
  hub topology, in which case the consumer's port-suffix match needs
  adjusting for that carrier.
- **Calibration is per-sensor and does not survive a swap.**  A
  replacement UVC camera on the same port keeps its routing identity (same
  resolved `/dev/videoN`) but is a different physical sensor with different
  intrinsics, so its calibration file must be regenerated or swapped.
  Port-identity solves routing, not calibration.
- **`uvc.conf` bandwidth quirks are needed.**  The `quirks=128` /
  `bandwidth_quirk_divisor=16` modprobe options address a real
  bandwidth-reservation problem on the Orin carriers' shared USB hubs.
  Re-evaluate if a future UVC camera or hub layout doesn't exhibit the
  over-reservation behavior.

## References

- The modprobe config:
  `layers/meta-tegrademo/recipes-aos/configuration/aos-configuration/contents/etc/modprobe.d/uvc.conf`
  — `options uvcvideo quirks=128 bandwidth_quirk_divisor=16`.
- The downstream consumer to update for userspace port resolution:
  `aos/frc/vision/single_node_camera_config.json` (in the `aos` workspace
  folder, separate repo).
- Mainline Linux UVC driver: `drivers/media/usb/uvc/` in the kernel tree —
  `uvcvideo` is the host-side V4L2 driver for all USB Video Class devices.
- `meta-tegra` kernel recipe for the L4T/JetPack version:
  `repos/meta-tegra/recipes-kernel/linux/linux-noble-nvidia-tegra.inc`
  (`6.8.12-l4t-r39.2.1`).
