# BSD make. Freestanding static ELFs, no libc.
PROGS=	tone plasma

all: ${PROGS}

# DRM ioctl numbers and struct offsets, generated from the libdrm headers.
drmdefs.h: drmdefs.c
	${CC} -I/usr/local/include -o drmdefs drmdefs.c
	./drmdefs > drmdefs.h

# Scroller font, extracted from a vt(4) console font of the base system.
FONT=	/usr/share/vt/fonts/terminus-b32.fnt
font.h: mkfont.c
	${CC} -o mkfont mkfont.c
	./mkfont ${FONT} > font.h

plasma: drmdefs.h font.h

.for p in ${PROGS}
${p}: ${p}.S
	${CC} -c -o ${p}.o ${p}.S
	${LD} -static -nostdlib -e _start -s -N --build-id=none -o ${p} ${p}.o
	brandelf -t FreeBSD ${p}
	@ls -l ${p}
.endfor

# Test build: render the music to plasma-audio.raw (48 kHz, s16le, mono)
# instead of playing it, e.g. to inspect it or play it with
# `play -t raw -r 48000 -e signed -b 16 -c 1 plasma-audio.raw`.
plasma-audio.raw: plasma.S drmdefs.h font.h
	${CC} -DDUMP_AUDIO -c -o plasma-dump.o plasma.S
	${LD} -static -nostdlib -e _start -s -N -o plasma-dump plasma-dump.o
	brandelf -t FreeBSD plasma-dump
	./plasma-dump

# Test build: render DUMP_N frames (see plasma.S) at 1280x720 to
# plasma-frames.raw (BGRX), e.g. to view them with ImageMagick:
# `magick -size 1280x720 -depth 8 bgra:plasma-frames.raw frame-%d.png`
plasma-frames.raw: plasma.S drmdefs.h font.h
	${CC} -DDUMP_FRAMES ${DUMP_FLAGS} -c -o plasma-frames.o plasma.S
	${LD} -static -nostdlib -e _start -s -N -o plasma-frames plasma-frames.o
	brandelf -t FreeBSD plasma-frames
	./plasma-frames

clean:
	rm -f ${PROGS} ${PROGS:=.o} drmdefs drmdefs.h mkfont font.h
	rm -f plasma-dump plasma-dump.o plasma-audio.raw
	rm -f plasma-frames plasma-frames.o plasma-frames.raw

.PHONY: all clean
