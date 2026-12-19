# bt2iap

[한국어](README.md) · *English*

Stream an iPhone's ordinary Bluetooth A2DP audio through a Raspberry Pi that
presents an iPod USB gadget to a car radio. No phone app is required. Audio from
apps follows the iPhone's selected Bluetooth output; this is not CarPlay.

```
iPhone → Bluetooth A2DP → BlueALSA → ALSA Loopback → iPodUSB → car USB
```

## Hardware and compatibility

- **Original Zero W / Zero WH:** single-core ARMv6, 512 MB; use **Raspberry Pi OS
  Lite, Debian 12 Bookworm, 32-bit**. WH only adds the soldered GPIO header.
  This fork targets that configuration; performance and reliability still need
  testing on hardware. The old claim that the first-generation Zero “works” was
  not a hardware verification result.
- **Zero 2 W:** the existing Raspberry Pi OS Lite Bookworm 64-bit configuration
  remains supported by the installer. Both boards use their **USB data** port
  for the gadget; `PWR IN` cannot carry USB data.
- **Radio:** requires compatible USB iPod/iAP1 support. **This Ford Focus radio
  is unverified.** Apple USB enumeration on a PC does not prove car compatibility.
  Steering-wheel track controls and metadata work are outside this setup.

## Install on the Pi

Choose the Bookworm **32-bit** Lite image explicitly in Raspberry Pi Imager for
the Zero WH. Set a username, Wi-Fi, country and SSH access for installation.
These commands clone **geo-ant's fork**, not twinn1013's original. Publish the
changes from this workspace to the fork's default branch before installing.
Services use absolute paths under `/opt/bt2iap`; cloning elsewhere is insufficient.

```bash
sudo apt update
sudo apt full-upgrade -y
sudo apt install -y git ca-certificates
sudo reboot
```

Reconnect after the reboot, then:

```bash
sudo git clone https://github.com/geo-ant/bt2iap.git /opt/bt2iap
cd /opt/bt2iap
sudo ./scripts/bootstrap.sh && sudo reboot
```

Bootstrap installs `bluez-alsa-utils` (BlueALSA daemon/player), `alsa-utils`
(`alsaloop`, `aplay`, `arecord`, `speaker-test`), BlueZ, the pairing agent and build
tools. It installs `linux-headers-$(uname -r)` and validates
`/lib/modules/$(uname -r)/build`, its generated config, symbol versions and kernel
release before building. Zero WH normally has an `rpi-v6` kernel; Zero 2 W 64-bit
normally has `rpi-v8`. See the [Pi header documentation](https://www.raspberrypi.com/documentation/computers/linux_kernel.html#kernel-headers)
and Bookworm's [BlueALSA file list](https://packages.debian.org/bookworm/armhf/bluez-alsa-utils/filelist)
and [ALSA utilities](https://packages.debian.org/bookworm/alsa-utils).

If the exact headers are no longer available, bootstrap installs the current
image/headers for the running kernel's flavour (e.g. `linux-image-rpi-v6` and
`linux-headers-rpi-v6`). If the running build tree is still unusable it **stops
before compilation**. Run `sudo reboot`, reconnect, and rerun
`sudo /opt/bt2iap/scripts/bootstrap.sh`. Do not point the build symlink at headers
for a different kernel. A custom kernel needs its own matching headers.

Modules are cleaned and rebuilt on **every** bootstrap run, from inside the
upstream gadget source directory because its [Makefile](https://github.com/oandrew/ipod-gadget/blob/master/gadget/Makefile)
uses `M=$(PWD)`. Each output's kernel vermagic is checked. The Go client is also
rebuilt every time: `GOARCH=arm GOARM=6 CGO_ENABLED=0` on 32-bit Pi OS, or
`GOARCH=arm64` on 64-bit Pi OS. Serial builds reduce peak memory on the Zero WH;
compilation can take a while.

Bootstrap enables the services for the **next boot**; reboot after a successful
run. It does not silently ignore enable failures. After reboot:

```bash
sudo /opt/bt2iap/scripts/verify-audio.sh
```

These are service/card status checks, not an end-to-end audio test. Follow the
[short first-test guide](docs/first-test.md) for pairing, sample capture, Ubuntu
USB enumeration and the car test tone.

## Boot behavior

| Service | Role |
| --- | --- |
| `bluetooth` + `bluealsa` | Controller and A2DP sink (phone is the source) |
| `pair-agent` | Wait for controller; advertise `bt2iap`, accept pairing/authorization |
| `ipod-gadget` | Load USB modules and create `/dev/iap0` and `iPodUSB` |
| `ipod-session` | Run existing Go iAP responder after gadget load |
| `audio-bridge` | Receive any connected A2DP source into ALSA Loopback |
| `audio-loopback` | Forward 44.1 kHz stereo samples to `iPodUSB` |

The packaged `bluealsa-aplay.service` is disabled to avoid competing with
`audio-bridge`. No SSH session is required for the chain after boot. Pair in
iPhone Settings → Bluetooth once, select `bt2iap` as the audio output, and test a
power cycle. iOS may require selecting the saved device to reconnect; the Pi
cannot guarantee automatic iOS output selection. Pairing is continuously open
and auto-accepted; previously paired phones are authorized by the agent.

After a kernel upgrade: reboot into the new kernel, rerun bootstrap, then reboot
again. This is a manual rebuild, not DKMS; old modules cannot serve a new kernel.
For an existing checkout, run `sudo git -C /opt/bt2iap pull --ff-only` before
rerunning bootstrap.

## Troubleshooting and development

Use the unit journal (for example, `journalctl -b -u ipod-session`) and
`sudo /opt/bt2iap/scripts/collect-diagnostics.sh` for diagnostics.
[Audio topology](docs/audio-topology.md) describes the existing routing.
Changing a USB product ID is not a guarantee of Ford support.

`make check` runs the existing ShellCheck and configuration/document gates.
`make check-bootstrap` runs host-only installer regression tests (Python 3,
mocked system commands; no root or Pi needed). Physical module loading,
Bluetooth decoding, USB playback and Ford compatibility require the tests in
the first-test guide.

Upstream components: [oandrew/ipod-gadget](https://github.com/oandrew/ipod-gadget)
and [oandrew/ipod](https://github.com/oandrew/ipod). License: TBD.
