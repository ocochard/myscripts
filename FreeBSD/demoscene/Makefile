# BSD make. Freestanding static ELFs, no libc.
PROGS=	tone plasma

all: ${PROGS}

# DRM ioctl numbers and struct offsets, generated from the libdrm headers.
drmdefs.h: drmdefs.c
	${CC} -I/usr/local/include -o drmdefs drmdefs.c
	./drmdefs > drmdefs.h

plasma: drmdefs.h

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
plasma-audio.raw: plasma.S drmdefs.h
	${CC} -DDUMP_AUDIO -c -o plasma-dump.o plasma.S
	${LD} -static -nostdlib -e _start -s -N -o plasma-dump plasma-dump.o
	brandelf -t FreeBSD plasma-dump
	./plasma-dump

clean:
	rm -f ${PROGS} ${PROGS:=.o} drmdefs drmdefs.h
	rm -f plasma-dump plasma-dump.o plasma-audio.raw

.PHONY: all clean
