# First tests: Zero WH and Ford Focus

Use a known USB data cable in the Pi's **USB** port, not `PWR IN`. Keep Wi-Fi/SSH
available for these diagnostics. Use one suitable power source during testing;
start with the Ubuntu PC's USB port powering the Pi for the PC test. The tests
below separate Bluetooth reception, USB enumeration and radio playback.

## 1. At the desk: pair and prove samples arrive

After bootstrap and reboot, on the Pi:

```bash
uname -m                         # armv6l on original Zero WH
uname -r                         # normally ends in -rpi-v6
sudo /opt/bt2iap/scripts/verify-audio.sh
bluetoothctl show
sudo journalctl -b -u pair-agent -u bluealsa -u audio-bridge --no-pager -n 50
```

Expect the seven services in README.en.md to be active (`ipod-gadget` is
`active (exited)`), `/dev/iap0` present, and `aplay -l` to list `Loopback` and
`iPodUSB`. `bluetoothctl show` should show `Powered: yes`, `Discoverable: yes`,
`Pairable: yes`, and the Audio Sink UUID `0000110b-0000-1000-8000-00805f9b34fb`.
Investigate missing sink UUID in `journalctl -b -u bluealsa`.

On the iPhone, open Settings → Bluetooth, pair with **bt2iap**, then select it
as the audio output and play a familiar song. No special app is needed.
`bluetoothctl devices` lists its MAC; `bluetoothctl info AA:BB:CC:DD:EE:FF`
should show `Paired: yes` and `Connected: yes`. If desired, during this initial
setup persist trust with `sudo bluetoothctl trust AA:BB:CC:DD:EE:FF`.

To capture samples, temporarily stop **only the second routing leg** so it
releases the loopback capture device; leave `audio-bridge` running:

```bash
sudo systemctl stop audio-loopback.service
sudo arecord -D hw:Loopback,1,0 -t raw -f S16_LE -r 44100 -c 2 -d 5 /tmp/iphone.s16
od -An -t d2 -N 128 /tmp/iphone.s16
python3 - <<'PY'
from pathlib import Path
samples = Path('/tmp/iphone.s16').read_bytes()
print(f'{len(samples)} bytes; nonzero audio: {any(samples)}')
PY
sudo systemctl start audio-loopback.service
```

While the song plays, expect about **882000 bytes** (5 s, 44100 Hz, 2 channels,
16 bits) with changing, nonzero samples. A file full of zeros is silence, not a
successful reception test. If recording blocks, Ctrl-C and inspect
`journalctl -b -u audio-bridge -u bluealsa`; check the iPhone output selection.
Always restart `audio-loopback` after testing, even if capture fails.

## 2. Ubuntu PC: verify Apple USB enumeration

Connect the Pi's USB data port to the PC, let it boot, then on **Ubuntu**:

```bash
sudo apt install -y usbutils
sudo dmesg --follow              # Ctrl-C after seeing the new USB device
lsusb -d 05ac:
sudo lsusb -v -d 05ac:
```

Expect **05ac:1297** with the upstream defaults. A configured product ID changes
the second number. The description depends on the Ubuntu USB ID database. Descriptors should include the gadget's audio and HID interfaces.
An Apple entry establishes enumeration only; Ubuntu need not choose the iPod
configuration or consume its audio, and there need not be audible output.
If absent, on the Pi check `/sys/class/udc`, `/dev/iap0`, `aplay -l` and
`sudo journalctl -b -u ipod-gadget -u ipod-session`. Check the cable and data port.

## 3. Ford: local tone first, then iPhone audio

Park, connect the Pi's USB data port to the radio, allow boot, select the radio's
iPod/USB input and lower the volume. Keep the existing `ipod-gadget` and
`ipod-session` services running. **Stop `audio-loopback`** before the tone: it
normally owns the `iPodUSB` playback device exclusively.

On the Pi over SSH, this block restores routing when the tone exits, fails, or
you press Ctrl-C:

```bash
sudo bash <<'SH'
set -e
trap 'systemctl start audio-loopback.service' EXIT
systemctl stop audio-loopback.service
speaker-test -D plughw:CARD=iPodUSB,DEV=0 -t sine -f 440 -r 44100 -F S16_LE -c 2 -l 1
SH
```

Expect a 440 Hz tone alternating between the car's channels. `Device or resource
busy` means another process still owns the PCM; inspect
`sudo fuser -v /dev/snd/*` (from `psmisc` if needed). The tone targets `iPodUSB`
directly; the ALSA default targets Loopback. A silent or rejected USB session
at this stage is a gadget/iAP/radio problem, before Bluetooth is involved.

After the tone, confirm `systemctl is-active audio-loopback`, pair/connect the
iPhone and play music with `bt2iap` selected. Expect audio through the Ford.
Power-cycle the Pi, wait for boot and retry with the saved pairing: no SSH login
or phone app should be needed to start the Pi services. Record whether iOS
reconnects automatically or needs selecting `bt2iap` again. Check CPU usage with
`top` if the original Zero stutters; successful sample capture does not prove it
can sustain the full path without dropouts.

Ford Focus compatibility remains **unverified** until the local tone and iPhone
tests both pass. Steering-wheel controls are outside this first test.
