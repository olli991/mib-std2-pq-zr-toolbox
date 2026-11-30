#!/bin/ksh
# AAtoKombi "Dump files" — copy the TWO files needed to BUILD the mod for YOUR firmware to the SD:
#   * MIBHMI.jxe                       (HMI executable -> on your PC becomes MIBHMI.jar)
#   * libext.google.gal.receiver.so    (STOCK GAL library -> build the patched shim from it)
# and, for the DisplayManager hook libkb_dm.so (Android Auto map on the cluster), the files whose
# build it is tied to - it carries their addresses for one firmware build, so for another build
# they are what the addresses are taken from:
#   * cpu.conf (+ its stock copy), the DisplayManager binary, libOpenMAXAL.so.1, libtsd.common.so,
#     libmmrndclient.so.1
# Everything lands under dump/<train>/<serial>/ .
#
# MIBHMI.jxe is a real file on the unit (the JVM loads $IFSDIR/MIBHMI.jxe per runHMI.sh), so we
# copy it DIRECTLY. If for some unit it isn't found, we fall
# back to dumping the whole HMI image (tsd.mibstd2.hmi.ifs), which then needs dumpifs to unpack.
#
# Every copy is verified (size + cmp). A damaged copy - e.g. from a failing SD card that loses the
# last block of a file - is deleted from the card and reported as "ERROR:", so a broken file can
# never be mistaken for a good dump.

. /tsd/etc/persistence/esd/scripts/util_checksd.sh
. /tsd/etc/persistence/esd/scripts/util_info.sh

OUT=$VOLUME/dump/$TRAIN/$SERIAL
mkdir -p "$OUT/hmi" "$OUT/gal" "$OUT/dm"
FAILED=0

# File size in bytes (QNX has no stat/cksum/md5sum)
dump_size() { ls -la "$1" 2>/dev/null | awk '{print $5}' 2>/dev/null; }

# dump_copy SRC DST: copy, flush, then check that DST is an exact copy of SRC.
# The check is the same as in the other toolbox scripts: sizes through ls (activate_*.sh) and
# content through cmp (copy_skins.sh). On any mismatch DST is deleted (SRC is never touched).
# Returns 0 if the copy is good, 1 if it was bad and has been deleted.
dump_copy() {
	typeset SRC="$1" DST="$2" S1 S2 CMPOUT RC BAD=
	cp -f "$SRC" "$DST" 2>&1
	sync
	S1=$(dump_size "$SRC")
	S2=$(dump_size "$DST")
	if [ -z "$S1" ] || [ -z "$S2" ] || [ "$S1" != "$S2" ]; then
		BAD="size ${S1:-?} -> ${S2:-none}"
	else
		CMPOUT=$(cmp "$SRC" "$DST" 2>&1)
		RC=$?
		if [ $RC -ne 0 ] || [ -n "$CMPOUT" ]; then
			BAD="content differs"
		fi
	fi
	if [ -n "$BAD" ]; then
		echo "ERROR: ${SRC##*/} was copied damaged ($BAD); the copy is deleted from the card."
		rm -f "$DST" 2>&1
		sync
		FAILED=$((FAILED + 1))
		return 1
	fi
	return 0
}

echo "Dumping AAtoKombi build sources to: dump/$TRAIN/$SERIAL/"
echo

# --- HMI: prefer the MIBHMI.jxe file directly ---
JXE=/tsd/hmi/ifs/MIBHMI.jxe
HMI_IFS=/tsd/hmi/tsd.mibstd2.hmi.ifs
echo "== HMI =="
if [ -f "$JXE" ]; then
	echo "  + MIBHMI.jxe (direct)"
	dump_copy "$JXE" "$OUT/hmi/MIBHMI.jxe"
elif [ -f "$HMI_IFS" ]; then
	echo "  ! MIBHMI.jxe not found; dumping the whole HMI image instead."
	echo "    (you'll need dumpifs to extract MIBHMI.jxe from it)"
	dump_copy "$HMI_IFS" "$OUT/hmi/tsd.mibstd2.hmi.ifs"
else
	echo "  ! neither $JXE nor $HMI_IFS found — wrong platform?"
fi

# --- GAL: dump the STOCK libgal. If the mod is installed the LIVE file is the PATCHED one, so
#     prefer the .aatokombi.bak (that IS the stock copy); fall back to the live file otherwise. ---
GAL=/tsd/lib/sal/gal/libext.google.gal.receiver.so
GAL_BU=$GAL.aatokombi.bak
echo "== stock libgal =="
if [ -f "$GAL_BU" ]; then
	echo "  source: $GAL_BU  (mod installed -> .bak is the stock copy)"
	dump_copy "$GAL_BU" "$OUT/gal/libext.google.gal.receiver.so"
elif [ -f "$GAL" ]; then
	echo "  source: $GAL  (mod not installed -> live file is stock)"
	dump_copy "$GAL" "$OUT/gal/libext.google.gal.receiver.so"
else
	echo "  ! MISSING: $GAL"
fi

# --- DisplayManager and the libraries the libkb_dm.so hook depends on ---
CPU=/tsd/etc/system/cpu.conf
CPU_STOCK=/tsd/var/aatokombi/cpu.conf.stock
echo "== DisplayManager (for libkb_dm.so) =="
DMBIN=
LIBPATH=
rm -f "$OUT/dm/PATHS.txt"
if [ -f "$CPU" ]; then
	dump_copy "$CPU" "$OUT/dm/cpu.conf"
	# cpu.conf.stock is the copy from before the hook was installed
	[ -f "$CPU_STOCK" ] && dump_copy "$CPU_STOCK" "$OUT/dm/cpu.conf.stock"
	for x in $(sed -n '/^service iMX6.DispMg/,/^service /{s/^ *command  *\([^ ]*\).*/\1/p;}' $CPU); do
		DMBIN=$x; break
	done
	for x in $(sed -n '/^service iMX6.DispMg/,/^service /{s/^ *envar  *LD_LIBRARY_PATH  *\([^ ]*\).*/\1/p;}' $CPU); do
		LIBPATH=$(echo $x | sed 's/:/ /g'); break
	done
else
	echo "  ! MISSING: $CPU"
fi
if [ -n "$DMBIN" ] && [ -f "$DMBIN" ]; then
	echo "  + ${DMBIN##*/} ($DMBIN)"
	dump_copy "$DMBIN" "$OUT/dm/${DMBIN##*/}"
else
	echo "  ! DisplayManager binary not found (service iMX6.DispMg in cpu.conf: '$DMBIN')"
fi
# a library: first in the service's LD_LIBRARY_PATH, then in the usual places, then a search
# that stays off /net and /media
for LIB in libOpenMAXAL.so.1 libtsd.common.so libmmrndclient.so.1; do
	F=
	for d in $LIBPATH /lib /usr/lib /lib/dll /tsd/lib /usr/lib/graphics/imx6x; do
		if [ -f "$d/$LIB" ]; then F=$d/$LIB; break; fi
	done
	[ -n "$F" ] || F=$(find /lib /usr /tsd/lib /tsd/bin -name "$LIB" 2>/dev/null | head -1)
	if [ -n "$F" ] && [ -f "$F" ]; then
		echo "  + $LIB ($F)"
		dump_copy "$F" "$OUT/dm/$LIB" && echo "$LIB $F" >> "$OUT/dm/PATHS.txt"
	else
		echo "  ! MISSING: $LIB"
	fi
done
[ -n "$DMBIN" ] && echo "displaymanager $DMBIN" >> "$OUT/dm/PATHS.txt"

# fingerprint (file sizes; QNX has no cksum) so you can tell later which files a build was made from
echo "# size  file" > "$OUT/STOCK_INFO.txt"
for f in "$OUT/gal/libext.google.gal.receiver.so" "$OUT"/dm/*; do
	case "$f" in *.txt|*/cpu.conf*) continue ;; esac
	[ -f "$f" ] && echo "$(dump_size "$f") ${f#$OUT/}" >> "$OUT/STOCK_INFO.txt"
done
sync

echo
if [ $FAILED -gt 0 ]; then
	echo "ERROR: $FAILED file(s) did not copy correctly and were deleted from the card."
	echo "This dump is INCOMPLETE - do not use it. Run the dump again; if it keeps failing,"
	echo "try another SD card or USB drive."
	exit 1
fi
echo "Done. All copied files were verified."
exit 0
