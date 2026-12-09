# BSD make. Freestanding static ELFs, no libc.
PROGS=	tone demo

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

demo: drmdefs.h font.h

.for p in ${PROGS}
${p}: ${p}.S
	${CC} -c -o ${p}.o ${p}.S
	${LD} -static -nostdlib -e _start -s -N --build-id=none -o ${p} ${p}.o
	brandelf -t FreeBSD ${p}
	@ls -l ${p}
.endfor

# Test build: render the music to demo-audio.raw (48 kHz, s16le, mono)
# instead of playing it, e.g. to inspect it or play it with
# `play -t raw -r 48000 -e signed -b 16 -c 1 demo-audio.raw`.
demo-audio.raw: demo.S drmdefs.h font.h
	${CC} -DDUMP_AUDIO -c -o demo-dump.o demo.S
	${LD} -static -nostdlib -e _start -s -N -o demo-dump demo-dump.o
	brandelf -t FreeBSD demo-dump
	./demo-dump

# Test build: render DUMP_N frames (see demo.S) at 1280x720 to
# demo-frames.raw (BGRX), e.g. to view them with ImageMagick:
# `magick -size 1280x720 -depth 8 bgra:demo-frames.raw frame-%d.png`
demo-frames.raw: demo.S drmdefs.h font.h
	${CC} -DDUMP_FRAMES ${DUMP_FLAGS} -c -o demo-frames.o demo.S
	${LD} -static -nostdlib -e _start -s -N -o demo-frames demo-frames.o
	brandelf -t FreeBSD demo-frames
	./demo-frames

# The whole demo as a video file, rendered offline (needs multimedia/ffmpeg):
# 1920x1080 at 60 fps, H.264 + AAC. The frames go through a named pipe
# straight into ffmpeg, so the raw video (about 39 GB) never hits the disk.
VIDEO_W?=	1920
VIDEO_H?=	1080
VIDEO_FPS?=	60
demo.mp4: demo.S drmdefs.h font.h demo-audio.raw
	${CC} -DDUMP_FRAMES -DDUMP_W=${VIDEO_W} -DDUMP_H=${VIDEO_H} \
	    -DDUMP_FPS=${VIDEO_FPS} '-DDUMP_N=(DURATION_MS * DUMP_FPS / 1000)' \
	    '-DDUMP_FILE="demo-video.fifo"' -c -o demo-video.o demo.S
	${LD} -static -nostdlib -e _start -s -N -o demo-video demo-video.o
	brandelf -t FreeBSD demo-video
	rm -f demo-video.fifo
	mkfifo demo-video.fifo
	./demo-video & \
	ffmpeg -y -loglevel warning -stats \
	    -f rawvideo -pixel_format bgr0 -video_size ${VIDEO_W}x${VIDEO_H} \
	    -framerate ${VIDEO_FPS} -i demo-video.fifo \
	    -f s16le -ar 48000 -ac 1 -i demo-audio.raw \
	    -c:v libx264 -crf 18 -pix_fmt yuv420p -c:a aac -b:a 192k \
	    -shortest demo.mp4; \
	st=$$?; wait; rm -f demo-video.fifo; exit $$st
	@ls -l demo.mp4

clean:
	rm -f ${PROGS} ${PROGS:=.o} drmdefs drmdefs.h mkfont font.h
	rm -f demo-dump demo-dump.o demo-audio.raw
	rm -f demo-frames demo-frames.o demo-frames.raw
	rm -f demo-video demo-video.o demo-video.fifo demo.mp4

.PHONY: all clean
