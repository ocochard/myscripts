#!/bin/sh
# Mount a disc image (.iso) as a regular user, read-only.
#
# Thunar cannot mount an ISO on FreeBSD: on Linux it relies on udisks2 loop
# devices, and here mdconfig(8) needs root.  archivemount (libarchive over
# FUSE, ISO9660 and UDF) works unprivileged when fusefs.ko is loaded and
# vfs.usermount=1.  It is slower than mdconfig + mount_cd9660 on big images.
#
# The image is mounted on ~/mnt/<image name without extension>.
#
# Usage: iso-mount.sh [-o] image.iso   mount (-o: then open it in Thunar)
#        iso-mount.sh -u image.iso|dir unmount and remove the mount point
#
# Thunar custom actions (Edit > Configure custom actions, pattern *.iso;*.ISO):
#   Mount:   iso-mount.sh -o %f
#   Unmount: iso-mount.sh -u %f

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
	dir=$1
else
	name=${1##*/}
	dir=$HOME/mnt/${name%.*}
fi

if $unmount; then
	umount "$dir" || die "cannot unmount $dir"
	rmdir "$dir"
	exit 0
fi

[ -f "$1" ] || die "$1: no such file"
command -v archivemount >/dev/null || die "archivemount missing: pkg install archivemount"
kldstat -q -m fusefs || die "fusefs not loaded: kldload fusefs (add fusefs_load=YES to /boot/loader.conf)"
[ "$(sysctl -n vfs.usermount)" = 1 ] || die "user mounts disabled: sysctl vfs.usermount=1"

if mount -p | awk -v d="$dir" '$2 == d { f = 1 } END { exit !f }'; then
	echo "already mounted: $dir"
else
	mkdir -p "$dir"
	if ! archivemount -o ro "$1" "$dir"; then
		rmdir "$dir"
		die "cannot mount $1"
	fi
	echo "mounted on $dir"
fi

if $open; then
	exec thunar "$dir"
fi
