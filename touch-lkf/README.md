# Touchscreen and pen (ThinkPad X1 Fold Gen 1)

The X1 Fold's touchscreen and pen (a Wacom digitizer, `WCOM5102`) sit behind Intel's
**Touch Host Controller** (THC, PCI `8086:98d0`). Linux's own THC drivers only cover newer
chips, so this uses the out-of-tree driver [ithc](https://github.com/quo/ithc-linux) with a
small patch for Lakefield (`ithc-lkf.patch`). The kernel's own `wacom` driver then handles
finger multitouch and the pen (pressure, tilt, eraser, buttons).

## Install

```
./setup.sh            # as your user; asks for sudo
```

It downloads ithc (pinned commit), applies the patch and installs it as a DKMS module, so it
is rebuilt automatically on kernel updates. With the default MSI mode nothing else is needed:
a test with the keyboard dock re-probe disabled gave 10 of 10 undocks with working touch and
no stalls. With `--intx` it also installs a small rule that re-initializes the driver whenever
the keyboard is put on or taken off the screen (needed there because of the lost-interrupt
stall); a plain re-run removes it again. For touch and pen to line
up with the picture when the screen turns or the keyboard lies on it, also install the fold
helper (`../fold-lkf/autobuild/setup.sh`).

Undo everything with `./setup.sh --remove`.

## ⚠ Security note: the driver adjusts one IOMMU interrupt entry

**Read this before installing.**

The computer's IOMMU (Intel VT-d) checks that every interrupt a device sends really comes
from that device, by its PCI address. On Lakefield (and Tiger Lake) the THC has a hardware
quirk: it signs its modern interrupts (MSI) as `01:05.0`, an address that doesn't exist on
this machine, instead of its own `00:11.0`. The IOMMU therefore blocks them, and the firmware
doesn't describe this alias anywhere (it's almost certainly a silicon erratum; Intel fixed it
in later chips).

To make MSI work, **the patched driver changes the THC's own interrupt-remapping entry so
the IOMMU expects `01:05.0` instead of `00:11.0`.** Checking stays fully on, for that entry
too, just against the address the hardware really uses; no other device's entry is touched,
and the IOMMU's memory (DMA) protection is unaffected.

How it does it is the part to be aware of: the kernel has no interface for this, so the
driver edits the kernel's own cached copy of that entry (a private structure inside the
Intel IOMMU code) right after setting up its interrupt, and the kernel then writes it to the
hardware through its normal path. Before touching anything it checks that the entry looks
exactly as expected (Intel interrupt remapping, entry present, verifying `00:11.0`, the right
vector); if anything differs, for example after a future kernel changes that structure, it
leaves it alone and falls back to the legacy interrupt line. It logs what it did:

```
ithc 0000:00:11.0: MSI: interrupt remapping entry 61 now verifies requester 01:05.0 (was 00:11.0)
```

### Alternatives

| Mode | Touch/pen | Security | How |
|---|---|---|---|
| **MSI + entry fix** (default) | no lost interrupts (0 in ~26 000) | full checking; driver edits its own IOMMU entry as above | `./setup.sh` |
| **Legacy interrupt line (INTx)** | ~0.3-0.9 lost interrupts per 1000 under heavy use; each is caught within ~100 ms (a short hitch, then the queued input arrives), nothing stays stuck | unchanged; what Windows uses on this machine | `./setup.sh --intx` (sets `options ithc intx=1`) |
| **MSI + `intremap=nosid`** | no lost interrupts | turns off the source check for *all* devices' interrupts (remapping and DMA protection stay on) | not automated: add `intremap=nosid` to the kernel command line and set `options ithc msisid=0 intx=0` |

On the risk of `intremap=nosid`: only a device that can send PCIe messages could exploit the
missing check, by firing another device's interrupts. On this machine that means a
compromised internal device (Wi-Fi or SSD firmware); the USB-C ports carry no PCIe, so
nothing plugged in can. Spoofed interrupts are normally just spurious ones; doing harm
would need an additional driver bug.

## Module options

`/etc/modprobe.d/*.conf`, `options ithc …`:

- `intx=1` legacy interrupt line instead of MSI; `intx=0` force MSI, no fallback (default `-1`:
  MSI with the entry fix on Lakefield; INTx if the fix can't be applied or if the device
  never answers over MSI, which is logged as "falling back to legacy INTx")
- `msisid=0` don't adjust the IOMMU entry (then MSI only works with `intremap=nosid`)
- `rescue=0` disable the lost-interrupt check (default 100 ms on Lakefield; it costs one
  register read after each burst of input and nothing while idle)

## Troubleshooting

- `sudo dmesg | grep ithc` shows the interrupt mode and any recovery
  (`lost interrupt, draining RX` / `RX DMA stalled` are the safety net at work).
- `grep ithc /proc/interrupts`: `IR-PCI-MSI` = MSI, `IO-APIC` = legacy line.
- `sudo dmesg | grep INTR-REMAP` should be empty; "Blocked an interrupt request due to
  source-id verification failure" means MSI is blocked (then use `--intx`).
