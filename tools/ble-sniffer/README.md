# Bluetooth LE and Zigbee sniffer (nRF52840 dongle) on FreeBSD

How the Nordic nRF52840 USB dongle was turned into a passive Bluetooth LE
sniffer, or a Zigbee (IEEE 802.15.4) sniffer, usable from Wireshark on FreeBSD.
The dongle runs one firmware at a time; switching takes about two minutes
(see [Zigbee firmware](#zigbee-ieee-802154-firmware)).

The original goal was to observe the traffic between an Amazon Echo and a
Philips Hue bulb that Alexa controls without a Hue Bridge. Hue "Bluetooth"
bulbs have both a BLE and a Zigbee radio, so which one carries the commands
depends on the Echo model:

- An Echo without a Zigbee hub (e.g. Echo Dot) controls the bulb over BLE.
- An Echo with a built-in Zigbee hub (Echo 4th gen, Echo Plus, Echo Show 10)
  pairs the bulb over Zigbee. The bulb keeps advertising over BLE, but no BLE
  connection is ever made, which is what a BLE capture showed here.
- With a Hue Bridge, Alexa reaches the Bridge over Wi-Fi/cloud and the Bridge
  talks Zigbee to the bulbs.

## Hardware

- **Nordic Semiconductor nRF52840 Dongle (PCA10059)**: USB stick with an
  nRF52840 SoC (Cortex-M4, 2.4 GHz radio for BLE, 802.15.4/Zigbee/Thread).
- It ships with Nordic's *Open DFU Bootloader*: the stick accepts firmware
  over USB without a debugger, and the firmware does not have to be signed.
- On FreeBSD, in bootloader mode it attaches as:

  ```
  ugen4.2: <Nordic Semiconductor Open DFU Bootloader> at usbus4
  umodem0: <Nordic Semiconductor Open DFU Bootloader, class 0/0, rev 2.00/1.00, addr 1> on usbus4
  ```

  and exposes a CDC-ACM serial port, `/dev/cuaU0` (owner `uucp:dialer`, mode 0660).
- Bootloader mode is shown by a pulsing red LED. To return to it later (to reflash),
  press the small side button marked RESET (not the big SW1 button on top).
  The sniffer firmwares cannot jump to the bootloader on their own, so this
  button press is needed before every reflash.

## Firmware: nRF Sniffer for Bluetooth LE 4.1.1

Downloaded from Nordic (product page:
<https://www.nordicsemi.com/Products/Development-tools/nRF-Sniffer-for-Bluetooth-LE/Download>):

```sh
mkdir -p ~/ble-sniffer/dl && cd ~/ble-sniffer
curl -fLo dl/nrf_sniffer.zip \
  https://nsscprodmedia.blob.core.windows.net/prod/software-and-other-downloads/desktop-software/nrf-sniffer/sw/nrf_sniffer_for_bluetooth_le_4.1.1.zip
sha256 dl/nrf_sniffer.zip
# 26502447742346cd0b0c597564b12a621859ffd4ad05c029069c4fa22deddd40
mkdir pkg && (cd pkg && unzip ../dl/nrf_sniffer.zip)
```

The package contains:

- `hex/sniffer_nrf52840dongle_nrf52840_4.1.1.hex`: firmware for this dongle.
  It is an application image starting at 0x1000 (just after the MBR) and
  needs no SoftDevice.
- `extcap/`: the Wireshark extcap plugin (Python + pyserial) that drives the sniffer.
- `doc/`: UART protocol description and API guide.

## Flashing the dongle on FreeBSD

Nordic's current `nrfutil` is a closed binary with no FreeBSD build. The legacy
open-source Python `pc-nrfutil` can do serial DFU, but it needs some work on
Python 3.12:

- PyPI only has versions up to 6.0.0a1, and 5.x is still Python 2 code.
- 6.1.7 (the last release, archived on GitHub) declares `python_requires<3.11`.
- It imports `pc_ble_driver_py`, a native BLE driver that won't build here.
  That driver is only used for DFU over BLE, and the module is needed at import
  time only for its exception classes.

Setup:

```sh
cd ~/ble-sniffer
python3 -m venv venv && . venv/bin/activate
pip install intelhex click crcmod ecdsa 'protobuf<4' pyserial pyyaml tqdm piccata libusb1
pip install --no-deps pyspinel
pip install --no-deps --ignore-requires-python \
  "git+https://github.com/NordicSemiconductor/pc-nrfutil@v6.1.7"

# Stub for the BLE driver: only the exception types nrfutil imports
SP=venv/lib/python3.12/site-packages
mkdir -p $SP/pc_ble_driver_py && touch $SP/pc_ble_driver_py/__init__.py
cat > $SP/pc_ble_driver_py/exceptions.py <<'EOF'
class NordicSemiException(Exception): pass
class NotImplementedException(NordicSemiException): pass
class InvalidArgumentException(NordicSemiException): pass
class IllegalStateException(NordicSemiException): pass
EOF

nrfutil version   # nrfutil version 6.1.7
```

Build a DFU package from the .hex. The open bootloader accepts unsigned
packages; `--sd-req 0x00` means "no SoftDevice required":

```sh
nrfutil pkg generate --hw-version 52 --sd-req 0x00 --application-version 1 \
  --application pkg/hex/sniffer_nrf52840dongle_nrf52840_4.1.1.hex \
  sniffer_dongle_4.1.1_dfu.zip
```

Flash it over USB serial (dongle in bootloader mode, red LED pulsing). Use sudo,
or be in the `dialer` group:

```sh
nrfutil dfu usb-serial -pkg sniffer_dongle_4.1.1_dfu.zip -p /dev/cuaU0
# ...
# Device programmed.
```

The dongle re-enumerates with the sniffer firmware:

```
ugen4.2: <ZEPHYR nRF Sniffer for Bluetooth LE> at usbus4
umodem0: <ZEPHYR nRF Sniffer for Bluetooth LE, class 0/0, rev 2.00/2.04, addr 1> on usbus4
```

## Wireshark setup

```sh
sudo pkg install wireshark py312-pyserial
sudo pw groupmod dialer -m $USER        # access to /dev/cuaU0; log in again afterwards

D=~/.local/lib/wireshark/extcap         # see: tshark -G folders | grep -i extcap
mkdir -p $D
cp -R ~/ble-sniffer/pkg/extcap/nrf_sniffer_ble.py \
      ~/ble-sniffer/pkg/extcap/nrf_sniffer_ble.sh \
      ~/ble-sniffer/pkg/extcap/SnifferAPI $D/
chmod +x $D/nrf_sniffer_ble.sh $D/nrf_sniffer_ble.py
```

Check that the interface is detected. Run this as your normal user after you
log in again; don't run the plugin as root:

```sh
id | grep dialer
tshark -D | grep -i nrf
```

Optionally import the Nordic Wireshark profile (`pkg/Profile_nRF_Sniffer_Bluetooth_LE`)
through *Edit > Configuration Profiles > Import*. It adds useful columns and the
sniffer toolbar.

## Usage

1. Start `wireshark`, select the **nRF Sniffer for Bluetooth LE** interface and
   start capturing. Enable *View > Interface Toolbars > nRF Sniffer for Bluetooth LE*.
2. With no device selected, the sniffer listens on the advertising channels
   (37/38/39) and shows every advertiser nearby. The *Device* drop-down fills
   with discovered addresses. Useful display filters:
   - `btle.advertising_header.pdu_type == 0x05`: CONNECT_IND (connection setup)
   - `btcommon.eir_ad.entry.device_name contains "Hue"`
   - `btle.data_header.length > 0`: data PDUs that carry a payload
3. Select the Hue bulb (or the Echo) in *Device*. The sniffer then follows only
   that device and hops along with its connection once it sees the CONNECT_IND.
4. Force a fresh connection while capturing: power-cycle the bulb, or
   turn it on or off through Alexa. A connection that was already up before
   the capture started can't be followed, because the sniffer needs the
   CONNECT_IND to learn the hopping parameters.
5. Look at the GATT traffic (`btatt`): the writes and notifications on the
   Hue light-control characteristics are the commands Alexa sends.

The capture can also run headless:

```sh
# tshark -D prints e.g. "5. nrf_sniffer_ble-... (nRF Sniffer for Bluetooth LE)"; use its index
tshark -i "$(tshark -D | awk '/nRF Sniffer for Bluetooth/{sub(/\.$/, "", $1); print $1; exit}')" -w hue.pcapng
```

Wireshark's *Device* selection is only reachable from its toolbar, so a headless
capture sees advertising from everything nearby and never follows a connection.
[`ble_follow.py`](ble_follow.py) does the selection itself through Nordic's
SnifferAPI (from the installed extcap directory) and writes a pcap:

```sh
python3 -W ignore ble_follow.py f5:ff:fa:7d:8a:f4 -t 180 -o hue-bureau.pcap
# following f5:ff:fa:7d:8a:f4 for 180 s => hue-bureau.pcap
# 16:01:02 connection started (412 packets so far)   <- only if one happens
# 1711 packets written
```

The address is taken as random by default, as for most BLE peripherals; add
`--public` for a public address. It locks onto the device about 1 s after start.

## Zigbee (IEEE 802.15.4) firmware

Nordic's *nRF Sniffer for 802.15.4* turns the same dongle into a Zigbee/Thread
sniffer. Firmware and Wireshark plugin come from
<https://github.com/NordicSemiconductor/nRF-Sniffer-for-802.15.4> (used: commit
`b692936`, 2026-08-04):

```sh
mkdir -p ~/ble-sniffer/zb && cd ~/ble-sniffer/zb
git clone --depth 1 https://github.com/NordicSemiconductor/nRF-Sniffer-for-802.15.4.git src
sha256 src/nrf802154_sniffer/nrf802154_sniffer_nrf52840dongle.hex
# 13f957ca685e47b0c87f5088847dc729a8b7d17432327599bf1b61f3d357800a
```

Like the BLE firmware, it is an application image at 0x1000 with no SoftDevice,
so it is flashed the same way with the venv from above. Press the side RESET
button first so the dongle is back in the bootloader:

```sh
cd ~/ble-sniffer && . venv/bin/activate
nrfutil pkg generate --hw-version 52 --sd-req 0x00 --application-version 1 \
  --application zb/src/nrf802154_sniffer/nrf802154_sniffer_nrf52840dongle.hex \
  zb_sniffer_dongle_dfu.zip
nrfutil dfu usb-serial -pkg zb_sniffer_dongle_dfu.zip -p /dev/cuaU0
```

To go back to BLE, press RESET and flash `sniffer_dongle_4.1.1_dfu.zip` again.

The plugin is a single Python script that needs only pyserial:

```sh
cp ~/ble-sniffer/zb/src/nrf802154_sniffer/nrf802154_sniffer.py ~/.local/lib/wireshark/extcap/
chmod +x ~/.local/lib/wireshark/extcap/nrf802154_sniffer.py
```

Both plugins can stay installed; each only lists the dongle when its own
firmware is running.

### Zigbee usage

1. The sniffer listens on one channel at a time (11 to 26, default 11). In
   Wireshark (`tshark -D` lists it as `/dev/cuaU0 (nRF Sniffer for 802.15.4)`),
   set it in the interface options (gear icon). The coordinator picks the
   channel, so scan them. Every Zigbee router broadcasts a Link Status about
   every 15 s, so capture at least 30 s per channel; 8 s can miss a network.
   The plugin can also be run directly, without Wireshark:

   ```sh
   X=~/.local/lib/wireshark/extcap/nrf802154_sniffer.py
   for ch in $(seq 11 26); do
     timeout -s INT 30 $X --capture --extcap-interface /dev/cuaU0 \
       --fifo ch$ch.pcap --channel $ch >/dev/null 2>&1
     echo "ch$ch: $(capinfos -c -M ch$ch.pcap | awk '/packets/{print $NF}') frames"
   done
   tshark -r ch25.pcap -T fields -e wpan.dst_pan -e wpan.src16 -e zbee_nwk.src64 | sort | uniq -c
   ```
2. Toggle the light from Alexa during the capture: the commands are ZCL
   *On/Off* and *Level Control* cluster frames to the bulb's short address.
3. **Decryption:** Zigbee frames are encrypted with the network key. When a
   device joins, the coordinator sends it the network key encrypted with the
   trust center link key, which for most Zigbee 3.0 devices is the public
   default `ZigBeeAlliance09`
   (`5A:69:67:42:65:65:41:6C:6C:69:61:6E:63:65:30:39`). Add it under
   *Preferences > Protocols > ZigBee > Pre-configured Keys*, then capture a
   join: reset the bulb and add it again from the Alexa app. Wireshark then
   shows the network key in the *Transport Key* frame. Add that key too, and
   all later captures decrypt as long as the coordinator doesn't rotate it.
   If the coordinator uses install codes instead of the default key, the join
   can't be decrypted this way.

Re-pairing removes the bulb from Alexa until it's discovered again, so
routines and groups that use it may need fixing afterwards.

### Result in this setup (2026-12-15)

A 30 s scan of every channel found a single Zigbee device: an orphan router
(short address `0x0002`, Silicon Labs EUI-64) on channel 25, PAN `0x7a26`,
with no coordinator. A 2-minute capture on channel 25 while Alexa toggled the
bulb 4 times showed no command traffic. So this Echo runs no Zigbee network,
and the Hue bulb is controlled over BLE.

The earlier BLE capture missed the commands too, even though the bulb kept
advertising. The likely reason is that the Echo keeps a permanent BLE
connection to the bulb, opened before the capture started; the sniffer can't
join an existing connection. To catch it, follow the bulb with `ble_follow.py`
and cut the bulb's power for about 10 s, so the Echo has to reconnect.

That worked: about 30 s after power returned, `40:00:00:96:ab:65` (a
resolvable private address, the Echo) sent CONNECT_IND to the bulb (interval
37.5 ms), and the bulb stopped advertising. The link was encrypted within
0.1 s (LL_ENC_REQ / LL_START_ENC_REQ) with no SMP pairing, so it reuses a
long-term key from the original bonding. Only packet timing and sizes are
visible; reading the commands needs that key, which can only be obtained by
capturing a new pairing (remove the bulb from Alexa, reset it and add it again
while following it) and only if the pairing is LE Legacy (`crackle`).

## Limitations

- **BLE encryption:** if the link is encrypted, only packet headers and timing are
  readable. With LE Legacy pairing, the keys can be recovered if the pairing
  exchange itself is captured (re-pair the bulb in the Alexa app while
  capturing, then run `crackle`), or entered in Wireshark
  (*Preferences > Protocols > BT LE > LTK*). LE Secure Connections pairing
  can't be decrypted passively.
- One radio: it follows a single connection at a time and can miss packets.
  Keep the dongle within a few metres of both devices.
- The sniffer is passive (receive only) and doesn't disturb the devices.

## Files

| Path | Content |
|---|---|
| `~/ble-sniffer/dl/nrf_sniffer.zip` | Nordic package as downloaded |
| `~/ble-sniffer/pkg/` | extracted package (hex, extcap, doc) |
| `~/ble-sniffer/venv/` | patched pc-nrfutil 6.1.7 venv, reusable for reflashing |
| `~/ble-sniffer/sniffer_dongle_4.1.1_dfu.zip` | BLE sniffer DFU package |
| `~/ble-sniffer/zb/src/` | clone of Nordic's 802.15.4 sniffer repository |
| `~/ble-sniffer/zb_sniffer_dongle_dfu.zip` | Zigbee sniffer DFU package |
| `~/.local/lib/wireshark/extcap/` | installed Wireshark plugins (BLE and 802.15.4) |
