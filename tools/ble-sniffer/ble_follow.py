#!/usr/bin/env python3
"""Follow one BLE device with the nRF Sniffer and write a pcap.

Headless replacement for Wireshark's "Device" toolbar selection: the sniffer
locks onto the given advertiser and hops along with its next connection
(it must see the CONNECT_IND, so trigger the connection after starting).

Uses Nordic's SnifferAPI from the installed Wireshark extcap plugin.
"""

import argparse
import os
import sys
import time

DEFAULT_API_DIR = os.path.expanduser("~/.local/lib/wireshark/extcap")


def parse_args():
    p = argparse.ArgumentParser(description=__doc__,
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("address", help="device address, e.g. f5:ff:fa:7d:8a:f4")
    p.add_argument("-o", "--output", required=True, help="output pcap file")
    p.add_argument("-t", "--duration", type=float, default=60,
                   help="capture duration in seconds (default 60)")
    p.add_argument("-p", "--port", default="/dev/cuaU0", help="sniffer serial port")
    p.add_argument("--public", action="store_true",
                   help="address is public (default: random, as most BLE peripherals)")
    p.add_argument("--api-dir", default=DEFAULT_API_DIR,
                   help="directory holding the SnifferAPI package")
    return p.parse_args()


def main():
    args = parse_args()
    sys.path.insert(0, args.api_dir)
    from SnifferAPI import Sniffer, UART, Devices, Pcap

    address = [int(b, 16) for b in args.address.split(":")]
    if len(address) != 6:
        sys.exit("address must have 6 bytes")
    address.append(0 if args.public else 1)

    rates = UART.find_sniffer_baudrates(args.port)
    if rates is None:
        sys.exit("no nRF Sniffer answering on " + args.port)

    out = open(args.output, "wb")
    out.write(Pcap.get_global_header())
    count = 0

    def on_packet(notification):
        nonlocal count
        packet = notification.msg["packet"]
        out.write(Pcap.create_packet(bytes([packet.boardId] + packet.getList()),
                                     packet.time))
        count += 1

    sniffer = Sniffer.Sniffer(args.port, rates["default"])
    sniffer.subscribe("NEW_BLE_PACKET", on_packet)
    sniffer.setAdvHopSequence([37, 38, 39])
    sniffer.setSupportedProtocolVersion(3)    # firmware 4.x
    sniffer.start()
    sniffer.scan()
    time.sleep(1)

    device = Devices.Device(address=address, name='""', RSSI=0)
    sniffer.addDevice(device)
    sniffer.follow(device)
    print("following %s for %.0f s => %s" % (args.address, args.duration, args.output),
          flush=True)

    end = time.monotonic() + args.duration
    connected = False
    try:
        while time.monotonic() < end:
            time.sleep(0.2)
            sniffer.getPackets()
            if sniffer.inConnection != connected:
                connected = sniffer.inConnection
                print("%s connection %s (%d packets so far)"
                      % (time.strftime("%H:%M:%S"),
                         "started" if connected else "ended", count), flush=True)
    except KeyboardInterrupt:
        pass
    finally:
        sniffer.doExit()
        out.close()
    print("%d packets written" % count)


if __name__ == "__main__":
    main()
