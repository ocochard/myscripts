# kern-test-vm

Boot a kernel under test in a throwaway bhyve guest, run a test program
from rc.local, read the results back, power off.  No network.  Derived
from ../frr-topotest-vm (same console and loader lessons).

    sudo ./mkvm.sh -k /tmp/kobj/kernel:kernel -k /tmp/kobj-base/kernel:kernel.base \
        -t /path/testdir            # testdir/run.sh is what the guest runs
    sudo ./bootvm.sh kernel         # boot one kernel, print /root/results
    sudo ./bootvm.sh kernel.base    # same image, other kernel: an A/B

Kernels build fast with the old-style config build and the host compiler:

    cd sys/amd64/conf && config -d /tmp/kobj GENERIC-NODEBUG
    cd /tmp/kobj && MODULES_OVERRIDE= make -j64

Lessons, on top of frr-topotest-vm's:
- This host's root dataset is 225G, so mkvm.sh copies the base system
  directories by name, not the whole root with --one-file-system.
- autoboot_delay="-1", not "0": with "0" an echoed console byte still
  counted as a keypress and parked the loader at OK.
- Results go to /root/results in the image as well as to the console;
  the console capture lost everything on the first boots.
- The console logger needs stty and cat on one open of the nmdm B side
  (ttydev_open() resets termios when the tty had no opener); with two
  opens the log stopped at "Trying to mount root" and a panic was lost.
  The echoing tty also slowed the guest: 1340 against 8999 lagg
  up/destroy cycles in 180 s (2026-12-09).
- A panic in run.sh shows as bhyve exit 0 (reboot) with no results: set
  debug.debugger_on_panic=0 and kern.panic_reboot_wait_time=0 in run.sh
  so the guest does not sit in ddb until the 600 s timeout. bootvm.sh
  fscks the image, since a panic leaves the root unclean.
- No modules are installed: compile needed drivers in with a config
  such as "include GENERIC / ident LAGGTEST / device lagg".
- Example of a forced race A/B (fault-injection sysctl, if_lagg):
  ../docs/if_purgeaddrs_uaf.md.

First used 2026-10-10 for the sendfile(2) fixes of the freebsd-src
`cbmc` branch (sendfile_test A/B).
