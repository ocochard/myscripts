# FreeBSD `rge(4)` RTL8126 stuck at 1000baseT: faulty chip, not a driver bug

## Conclusion

Hosts: `framework` is a Framework Desktop that runs FreeBSD-CURRENT. For the
Linux test it booted Ubuntu with kernel 7.0.0-14. `framework2` is a second
Framework Desktop that runs Ubuntu.

The onboard RTL8126A of framework (XID `0x64a`) links only at 1000baseT.
Forcing `2500Base-T` gives permanent `no carrier`.

This unit is faulty (chip or its board path). No driver can fix it. Proof,
all on the same cable and switch port:

| Test | Result |
|---|---|
| FreeBSD `rge(4)` | 1G only, forced 2.5G: `no carrier` |
| FreeBSD Realtek vendor `if_re` (`rtl_bsd_drv` v1.102.01) | 1G only |
| Linux 7.0.0-14 `r8169` (has `VER_66` for `0x64a`) | 1G, forced 2.5G: `Link detected: no` |
| Switch port advertisement to framework | `2500baseT/Full`, `5000baseT/Full` |
| framework2 on framework's cable and port | `Speed: 2500Mb/s`, `Link detected: yes` |

## Lesson: the stepping confound

The investigation first assumed "the same board does 2.5G under Linux". That
proof came from framework2, which is a different stepping. PCI IDs are
identical, so `pciconf -lv` and `lspci` cannot show the difference. Compare
the XID before you compare two machines.

**XID**: the chip version identifier that Realtek puts in the high bits of
the MAC `TxConfig` register (offset `0x40`). It identifies the silicon
stepping. It is not the PCI revision ID. Drivers read it at attach and use it
to select the init sequence and firmware for that stepping. The name comes
from Linux `r8169`: `xid = (RTL_R32(tp, TxConfig) >> 20) & 0xfcf`. FreeBSD
`rge` reads the same bits without a shift: `TxConfig & RGE_TXCFG_HWREV`
(`0x7cf00000`), so XID `0x64a` appears as `0x64a00000`.

| | XID `0x64a` | XID `0x649` |
|---|---|---|
| Host | framework | framework2 |
| Raw `TxConfig` hwrev | `0x64a00000` | `0x64900000` |
| Realtek name | 8126A rev.b | original 8126A |
| Linux `r8169` (commit `69cb89981c7a`) | `VER_66`, added by that commit | `VER_65` |
| FreeBSD `rge` | `MAC_R26_2` | `MAC_R26_1` |
| Vendor `if_re` | `MACFG_92` | `MACFG_91` |
| Linux firmware | `rtl8126a-3.fw` (`rtl8126a-3_0.0.5 08/30/24`) | `rtl8126a-2.fw` (`rtl8126a-2_0.0.2 02/01/24`) |
| FreeBSD PHY RAM code version | `0x0060` | `0x0033` |
| PCI ID, revision, subsystem | `10ec:8126` rev `01`, `f111:000a` | identical |
| 2.5G link | fails under all drivers on framework's unit | works under Linux |

Read the XID:

```sh
# FreeBSD: rge prints the raw hwrev word
grep 'chip rev' /var/run/dmesg.boot
#   rge0: chip rev: RTL8126_2 (0x64a00000)

# Linux: r8169 prints the XID
sudo dmesg | grep XID
#   r8169 0000:bf:00.0 eth0: RTL8126A, 9c:bf:0d:00:e1:3b, XID 649, IRQ 69
```

The stepping itself is not broken: a third party reports another `0x64a`
negotiating 2.5G and 5G under OpenBSD `rge` (unverified: no dmesg or media
line seen). OpenBSD `rge` is the origin of FreeBSD `rge`, so the `MAC_R26_2`
path works on healthy silicon. Open question: chip vs board (magnetics, PCB,
UEFI state); framework2 cannot answer it, being a different stepping.

Linux supports `0x64a` only from about 6.11 (upstream `69cb89981c7a`, "r8169:
add support for RTL8126A rev.b"). An older kernel proves nothing on this chip.

## Diagnostic registers (linkdiag)

A temporary `printf` in `rge_link_state()` logs these at each link change:

| Register | Meaning |
|---|---|
| `PHYSTAT` (`0x006c`) | `0x0002` link, `0x0001` FDX, `0x0010` 1000M, `0x0400` 2500M, `0x1000` 5000M |
| OCP `0xa5d4` | local advertisement: `0x0080` 2.5G, `0x0100` 5G |
| OCP `0xa5d6` | partner advertisement, same bits |
| `BMSR` | autoneg complete |

Observed: both sides advertise 2.5G. `PHYSTAT` never reaches `0x0400`. In
autoselect the PHY withdraws its 2.5G advertisement (`0x0181` to `0x0001`) and
settles at 1G. Forced 2.5G: `adv=0x0081`, `PHYSTAT=0x0090`, no link bit.
Negotiation works; 2.5GBASE-T PMA training never converges.

## What was eliminated

Each test was a cold boot of framework with forced `2500Base-T`. All gave the
same signature as stock.

| Candidate | Test |
|---|---|
| Advertisement path (`rge_ifmedia_upd`) | same writes and order as vendor `re_ifmedia` |
| PHY MCU RAM code `mac_r26_2_mcu[]` | byte-identical to vendor; Linux `rtl8126a-3.fw` (3.4% different) transplanted |
| PHY MCU version-stamp gate in `rge_phy_config_mcu` | removed, RAM code loads every time |
| Init order in `rge_chipinit` | reordered to vendor order (MAC MCU, reset, PHY power-up) |
| ~120-write `rge_phy_config_mac_r26_2` block | stripped to Linux's minimal writes, ALDPS (`0xa430` BIT2) cleared |
| MAC MCU `rtl8126_2_mac_bps` | Linux 256-word image and its 3 breakpoints transplanted |
| OCP `0xe614` field `0x0700` | Linux value `0x0400` instead of `0x0300` |

Linux's rev.b patch adds nothing `rge` lacks for `MAC_R26_2`: the firmware,
the `0xD8`, `0xe614` and `0xea1c` writes, and the chip dispatch all exist in
`if_rge.c`.

## Safe driver swap on a single-NIC host

The RTL8126 is the only NIC on framework. `re_swap_test.sh` loads `if_re`,
runs `devctl set driver -f rge0 re`, polls `re0` for 60 s, then restores `rge`
from an EXIT trap. The host recovers even when SSH drops.

**Warning:** do not run a bare `devctl detach rge0` over SSH. It frees the only
NIC with no re-attach and takes the host offline.

## Upstreaming

No 2.5G fix exists to upstream. Drop the init-order change: it changes nothing
and diverges from OpenBSD.

One change has merit alone: remove the version-stamp gate in
`rge_phy_config_mcu` and always load the RAM code. On-chip OCP `0x801e`
survives soft reset and can be preset by UEFI, so a matching stamp can skip a
needed load. Linux `r8169_apply_firmware()` never reads the stamp. Submit it as
a robustness fix, not a 2.5G fix. Maintainers: Adrian Chadd (FreeBSD), Kevin Lo
(OpenBSD origin). Revert the linkdiag `printf` first.

## Tooling

Firmware decode and diff scripts are in this directory, see `README.md`.
