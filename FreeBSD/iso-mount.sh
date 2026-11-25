#!/bin/sh
# Mount a disc image (.iso) as a regular user, read-only, with the kernel
# file systems: mdconfig(8) then mount_udf(8), or mount_cd9660(8) when the
# image has no UDF part.  UDF is tried first: hybrid images often keep only a
# README in their ISO9660 part and the real content in UDF.
#
# The kernel does not require root for this, only device permissions:
#  - /dev/mdctl is root:wheel 0600 by default, open it to group operator in
#    /etc/devfs.rules (then: service devfs restart):
#        add path mdctl mode 0660 group operator
#  - the /dev/mdN it creates are root:operator 0640 (GEOM default):
#        pw groupmod operator -m $USER   (then log in again)
#  - vfs.usermount=1 and the udf module loaded at boot (sysrc kld_list+=udf):
#    a regular user cannot load kernel modules.
# Security: this lets the user feed any image to the kernel UDF/cd9660
# parsers, and operator can read every raw disk.  Fine on a single-user
# desktop, not on a shared host.
#
# The image is mounted on ~/mnt/<image name without extension>.
#
# Usage: iso-mount.sh [-o] image.iso   mount (-o: then open it in Thunar)
#        iso-mount.sh -u image.iso|dir unmount, detach the md device and
#                                      remove the mount point
#
# Thunar custom actions (Edit > Configure custom actions, pattern *.iso;*.ISO,
# appears on: other files; use the full path, Thunar's PATH lacks ~/bin):
#   Mount:   /path/to/iso-mount.sh -o %f
#   Unmount: /path/to/iso-mount.sh -u %f

set -eu

usage() {
	echo "usage: ${0##*/} [-o] image.iso | -u image.iso|dir" >&2
	exit 1
}

die() {
	echo "${0##*/}: $*" >&2
	# Thunar actions have no terminal: show the error in a dialog
	[ -t 2 ] || zenity --error --text="$*" 2>/dev/null || true
	exit 1
}

# Device mounted on $1, empty when nothing is
mounted_dev() {
	mount -p | awk -v d="$1" '$2 == d { print $1 }'
}

open=false
unmount=false
while getopts ou opt; do
	case $opt in
	o) open=true ;;
	u) unmount=true ;;
	*) usage ;;
	esac
done
shift $((OPTIND - 1))
[ $# -eq 1 ] || usage

if [ -d "$1" ]; then
	dir=$(realpath "$1")
else
	name=${1##*/}
	dir=$HOME/mnt/${name%.*}
fi

if $unmount; then
	dev=$(mounted_dev "$dir")
	[ -n "$dev" ] || die "nothing mounted on $dir"
	umount "$dir" || die "cannot unmount $dir (in use?)"
	case $dev in
	/dev/md[0-9]*) mdconfig -d -u "${dev#/dev/}" ;;
	esac
	rmdir "$dir"
	exit 0
fi

[ -f "$1" ] || die "$1: no such file"
[ -r /dev/mdctl ] && [ -w /dev/mdctl ] ||
	die "no access to /dev/mdctl: see the header of $0"
[ "$(sysctl -n vfs.usermount)" = 1 ] || die "user mounts disabled: sysctl vfs.usermount=1"
kldstat -q -m udf || die "udf module not loaded: kldload udf, sysrc kld_list+=udf"

if [ -n "$(mounted_dev "$dir")" ]; then
	echo "already mounted: $dir"
else
	md=$(mdconfig -a -t vnode -o readonly -f "$1") || die "cannot attach $1"
	mkdir -p "$dir"
	if mount_udf /dev/"$md" "$dir" 2>/dev/null; then
		fs=udf
	elif mount_cd9660 /dev/"$md" "$dir"; then
		fs=cd9660
	else
		mdconfig -d -u "$md"
		rmdir "$dir"
		die "cannot mount $1 as udf or cd9660"
	fi
	echo "mounted on $dir ($fs, /dev/$md)"
fi

if $open; then
	exec thunar "$dir"
fi
