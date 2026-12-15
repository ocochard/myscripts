# Bluetooth LE sniffer (nRF52840 dongle) on FreeBSD

How the Nordic nRF52840 USB dongle was turned into a passive Bluetooth LE
sniffer usable from Wireshark on FreeBSD. The original goal was to observe the
traffic between an Amazon Echo Dot and a Philips Hue bulb paired directly over
Bluetooth (no Hue Bridge).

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

The same stick can sniff Zigbee instead of BLE by flashing a different
firmware (e.g. Nordic's nRF Sniffer for 802.15.4). Use that if the bulb is
behind a Hue Bridge: the Bridge talks Zigbee to the bulbs, and Alexa reaches
the Bridge over Wi-Fi/cloud, so there is no Bluetooth to sniff in that setup.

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
tshark -i "$(tshark -D | awk '/nRF Sniffer/{sub(/\.$/, "", $1); print $1; exit}')" -w hue.pcapng
```

## Limitations

- **Encryption:** if the link is encrypted, only packet headers and timing are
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
| `~/ble-sniffer/sniffer_dongle_4.1.1_dfu.zip` | DFU package that was flashed |
| `~/.local/lib/wireshark/extcap/` | installed Wireshark plugin |
