/*
 * plasma: freestanding FreeBSD/amd64 intro, no libc, no libdrm.
 *
 * Video: picks the first connected connector and its first (preferred)
 * mode, creates two 32 bpp dumb buffers, mmaps them and sets one on the
 * CRTC. Each frame is drawn into the hidden buffer, then shown with a
 * page flip that the kernel performs at the next vertical blank (vsync).
 *
 * Audio: a forked child process synthesizes a chiptune (square-wave
 * arpeggio and bass, sine kick drum) and streams it to OSS /dev/dsp.
 *
 * After DURATION_MS the parent kills the child, restores the previous
 * CRTC state and exits.
 *
 * Needs DRM master: run from a text console, not from inside X/Wayland
 * (switching away from the X VT releases master).
 *
 * Exit status: 0 on success, otherwise the number of the failing step
 * (see the `try`/`drm` call sites).
 */
#include <sys/syscall.h>
#include "drmdefs.h"

#define O_WRONLY	1
#define O_RDWR		2
#define O_CREAT		0x200
#define O_TRUNC		0x400
#define CLOCK_MONOTONIC	4
#define SIGKILL		9
#define DURATION_MS	15000
#define MAXCONN		32
#define MAXMODES	256
#define MAXW		8192

/* From <sys/soundcard.h> (not assembler-safe, so values are copied). */
#define SNDCTL_DSP_SPEED	0xc0045002
#define SNDCTL_DSP_SETFMT	0xc0045005
#define SNDCTL_DSP_CHANNELS	0xc0045006
#define AFMT_S16_LE		0x10

/* Music: 48 kHz mono, one step = a 16th note at 128 BPM = 5625 samples. */
#define RATE		48000
#define STEP_LEN	5625
#define NSTEPS		(DURATION_MS * (RATE / 1000) / STEP_LEN)
#define KICK_INC	16106127	/* 180 Hz, see `chords` */
#define KICK_MIN	4921317		/* 55 Hz: where the kick pitch stops */
#define KICK_AMP	(368 << 16)	/* kick start amplitude, 16.16 fixed point */
#define HAT_LEN		1500		/* hi-hat length in samples (31 ms) */

/* Issue the syscall prepared in rax/args; on error exit with status k. */
.macro try k
	syscall
	movl	$\k, step(%rip)		/* mov leaves the carry flag intact */
	jc	fail
.endm

/* ioctl(fd, req, &arg) with error step k. */
.macro drm req, arg, k
	mov	fd(%rip), %edi
	mov	$\req, %esi
	lea	\arg(%rip), %rdx
	mov	$SYS_ioctl, %eax
	try	\k
.endm

	.text
	.globl	_start
_start:
	/* sintab[i] = 128 + 127 * sin(2*pi*i/256), via x87. */
	fldpi
	fidivl	c128(%rip)			/* st0 = pi/128 */
	lea	sintab(%rip), %rsi
	xor	%ebx, %ebx
sinloop:
	mov	%ebx, tmp(%rip)
	fildl	tmp(%rip)
	fmul	%st(1), %st
	fsin
	fimull	c127(%rip)
	fistpl	tmp(%rip)
	mov	tmp(%rip), %eax
	add	$128, %eax
	mov	%al, (%rsi,%rbx)
	inc	%ebx
	cmp	$256, %ebx
	jne	sinloop
	fstp	%st(0)
#ifdef DUMP_AUDIO
	jmp	music				/* test build: audio only */
#endif

	/* fd = open("/dev/dri/card0", O_RDWR) */
	lea	card(%rip), %rdi
	mov	$O_RDWR, %esi
	mov	$SYS_open, %eax
	try	1
	mov	%eax, fd(%rip)

	/*
	 * One GETRESOURCES call: with counts preset to the array sizes the
	 * kernel fills the arrays when they are large enough, and always
	 * writes back the real counts.
	 */
	lea	conn_ids(%rip), %rax
	mov	%rax, res+drm_mode_card_res_connector_id_ptr(%rip)
	lea	crtc_ids(%rip), %rax
	mov	%rax, res+drm_mode_card_res_crtc_id_ptr(%rip)
	movl	$MAXCONN, res+drm_mode_card_res_count_connectors(%rip)
	movl	$MAXCONN, res+drm_mode_card_res_count_crtcs(%rip)
	drm	DRM_IOCTL_MODE_GETRESOURCES, res, 2
	movl	$3, step(%rip)
	cmpl	$MAXCONN, res+drm_mode_card_res_count_connectors(%rip)
	ja	fail
	cmpl	$MAXCONN, res+drm_mode_card_res_count_crtcs(%rip)
	ja	fail

	/* First connected connector with at least one mode. */
	lea	conn(%rip), %rbx
	xor	%r13d, %r13d
connloop:
	movl	$4, step(%rip)
	cmp	res+drm_mode_card_res_count_connectors(%rip), %r13d
	jae	fail
	mov	%rbx, %rdi			/* the kernel writes back counts: */
	xor	%eax, %eax			/* start each query from zero */
	mov	$drm_mode_get_connector_sizeof, %ecx
	rep stosb
	lea	conn_ids(%rip), %rax
	mov	(%rax,%r13,4), %eax
	mov	%eax, drm_mode_get_connector_connector_id(%rbx)
	lea	modes(%rip), %rax
	mov	%rax, drm_mode_get_connector_modes_ptr(%rbx)
	movl	$MAXMODES, drm_mode_get_connector_count_modes(%rbx)
	drm	DRM_IOCTL_MODE_GETCONNECTOR, conn, 5
	inc	%r13d
	cmpl	$DRM_MODE_CONNECTED, drm_mode_get_connector_connection(%rbx)
	jne	connloop
	mov	drm_mode_get_connector_count_modes(%rbx), %eax
	test	%eax, %eax
	jz	connloop
	cmp	$MAXMODES, %eax
	ja	connloop

	mov	drm_mode_get_connector_connector_id(%rbx), %eax
	mov	%eax, connid(%rip)

	/* CRTC: the one the current encoder drives, else the first one. */
	mov	crtc_ids(%rip), %eax
	mov	%eax, crtcid(%rip)
	mov	drm_mode_get_connector_encoder_id(%rbx), %eax
	test	%eax, %eax
	jz	1f
	mov	%eax, enc+drm_mode_get_encoder_encoder_id(%rip)
	drm	DRM_IOCTL_MODE_GETENCODER, enc, 6
	mov	enc+drm_mode_get_encoder_crtc_id(%rip), %eax
	test	%eax, %eax
	jz	1f
	mov	%eax, crtcid(%rip)
1:
	/* Save the current CRTC state to restore it on exit. */
	mov	crtcid(%rip), %eax
	mov	%eax, saved+drm_mode_crtc_crtc_id(%rip)
	drm	DRM_IOCTL_MODE_GETCRTC, saved, 7

	movzwl	modes+drm_mode_modeinfo_hdisplay(%rip), %eax
	mov	%eax, width(%rip)
	movzwl	modes+drm_mode_modeinfo_vdisplay(%rip), %ecx
	mov	%ecx, height(%rip)
	movl	$8, step(%rip)
	cmp	$MAXW, %eax
	ja	fail

	/* Two buffers (front/back): dumb buffer, framebuffer, CPU mapping. */
	mov	%eax, dumb+drm_mode_create_dumb_width(%rip)
	mov	%ecx, dumb+drm_mode_create_dumb_height(%rip)
	movl	$32, dumb+drm_mode_create_dumb_bpp(%rip)
	mov	%eax, fbcmd+drm_mode_fb_cmd_width(%rip)
	mov	%ecx, fbcmd+drm_mode_fb_cmd_height(%rip)
	movl	$32, fbcmd+drm_mode_fb_cmd_bpp(%rip)
	movl	$24, fbcmd+drm_mode_fb_cmd_depth(%rip)
	xor	%r14d, %r14d			/* buffer index, kept by syscalls */
bufloop:
	drm	DRM_IOCTL_MODE_CREATE_DUMB, dumb, 9

	mov	dumb+drm_mode_create_dumb_pitch(%rip), %eax
	mov	%eax, fbcmd+drm_mode_fb_cmd_pitch(%rip)
	mov	dumb+drm_mode_create_dumb_handle(%rip), %eax
	mov	%eax, fbcmd+drm_mode_fb_cmd_handle(%rip)
	drm	DRM_IOCTL_MODE_ADDFB, fbcmd, 10
	lea	fbid(%rip), %rax
	mov	fbcmd+drm_mode_fb_cmd_fb_id(%rip), %edx
	mov	%edx, (%rax,%r14,4)

	mov	dumb+drm_mode_create_dumb_handle(%rip), %eax
	mov	%eax, mapd+drm_mode_map_dumb_handle(%rip)
	drm	DRM_IOCTL_MODE_MAP_DUMB, mapd, 11

	xor	%edi, %edi
	mov	dumb+drm_mode_create_dumb_size(%rip), %rsi
	mov	$PROT_RW, %edx
	mov	$MAP_SHARED, %r10d
	mov	fd(%rip), %r8d
	mov	mapd+drm_mode_map_dumb_offset(%rip), %r9
	mov	$SYS_mmap, %eax
	try	12
	lea	fbmem(%rip), %rdx
	mov	%rax, (%rdx,%r14,8)

	inc	%r14d
	cmp	$2, %r14d
	jne	bufloop

	/* Draw frame 0 into buffer 0 so the first thing shown is a plasma. */
	movl	$0, t(%rip)
	mov	fbmem(%rip), %rax
	mov	%rax, dst(%rip)
	call	render

	/* Modeset: buffer 0 on the chosen CRTC/connector/mode. */
	lea	connid(%rip), %rax
	mov	%rax, crtc+drm_mode_crtc_set_connectors_ptr(%rip)
	movl	$1, crtc+drm_mode_crtc_count_connectors(%rip)
	mov	crtcid(%rip), %eax
	mov	%eax, crtc+drm_mode_crtc_crtc_id(%rip)
	mov	fbid(%rip), %eax
	mov	%eax, crtc+drm_mode_crtc_fb_id(%rip)
	movl	$1, crtc+drm_mode_crtc_mode_valid(%rip)
	lea	modes(%rip), %rsi
	lea	crtc+drm_mode_crtc_mode(%rip), %rdi
	mov	$drm_mode_modeinfo_sizeof, %ecx
	rep movsb
	drm	DRM_IOCTL_MODE_SETCRTC, crtc, 13

	/* Music in a child process: fork returns 0 in the child. */
	mov	$SYS_fork, %eax
	try	14
	test	%eax, %eax
	jz	music
	mov	%eax, child(%rip)

	/* Page flips always ask for a completion event. */
	mov	crtcid(%rip), %eax
	mov	%eax, flip+drm_mode_crtc_page_flip_crtc_id(%rip)
	movl	$DRM_MODE_PAGE_FLIP_EVENT, flip+drm_mode_crtc_page_flip_flags(%rip)

	call	now
	mov	%rax, t0(%rip)
	movl	$1, back(%rip)			/* buffer 0 is on screen */
frame:
	call	now
	sub	t0(%rip), %rax
	cmp	$DURATION_MS, %rax
	jae	done
	mov	%eax, t(%rip)

	mov	back(%rip), %eax		/* draw the hidden buffer */
	lea	fbmem(%rip), %rdx
	mov	(%rdx,%rax,8), %rdx
	mov	%rdx, dst(%rip)
	call	render

	mov	back(%rip), %eax		/* show it at the next vblank */
	lea	fbid(%rip), %rdx
	mov	(%rdx,%rax,4), %eax
	mov	%eax, flip+drm_mode_crtc_page_flip_fb_id(%rip)
	drm	DRM_IOCTL_MODE_PAGE_FLIP, flip, 15

	/* Block until the flip-complete event: the old front is now free. */
	mov	fd(%rip), %edi
	lea	event(%rip), %rsi
	mov	$64, %edx
	mov	$SYS_read, %eax
	try	16

	xorl	$1, back(%rip)
	jmp	frame

done:
	lea	connid(%rip), %rax
	mov	%rax, saved+drm_mode_crtc_set_connectors_ptr(%rip)
	movl	$1, saved+drm_mode_crtc_count_connectors(%rip)
	drm	DRM_IOCTL_MODE_SETCRTC, saved, 17
	movl	$0, step(%rip)
fail:
	mov	child(%rip), %edi		/* stop the music, if started */
	test	%edi, %edi
	jz	1f
	mov	$SIGKILL, %esi
	mov	$SYS_kill, %eax
	syscall
1:
	mov	step(%rip), %edi
quit:
	mov	$SYS_exit, %eax			/* exit closes fd, frees the FBs */
	syscall

/* rax = CLOCK_MONOTONIC in milliseconds. */
now:
	mov	$CLOCK_MONOTONIC, %edi
	lea	ts(%rip), %rsi
	mov	$SYS_clock_gettime, %eax
	syscall
	imul	$1000, ts(%rip), %rcx
	mov	ts+8(%rip), %rax
	xor	%edx, %edx
	mov	$1000000, %r8d
	div	%r8
	add	%rcx, %rax
	ret

/*
 * One frame at time t (ms) into the buffer at dst. Four sine terms summed
 * into 0..1020, then >> 2 indexes a 256-entry palette that itself cycles
 * with t:
 *   v = S[x/4 + t/16] + S[y/4 + t/32] + S[(x+y)/8 - t/16]
 *     + S[S[x/8 - t/32] + S[y/8 + t/64]]
 */
render:
	lea	sintab(%rip), %rsi

	/* Palette: R, G, B sines at different phases and speeds. */
	lea	pal(%rip), %rdi
	xor	%ecx, %ecx
palloop:
	mov	t(%rip), %eax
	shr	$3, %eax
	add	%ecx, %eax
	movzbl	%al, %eax
	movzbl	(%rsi,%rax), %edx
	shl	$16, %edx
	mov	t(%rip), %eax
	shr	$4, %eax
	lea	85(%rax,%rcx), %eax
	movzbl	%al, %eax
	movzbl	(%rsi,%rax), %eax
	shl	$8, %eax
	or	%eax, %edx
	mov	t(%rip), %eax
	shr	$5, %eax
	neg	%eax
	lea	170(%rax,%rcx,2), %eax
	movzbl	%al, %eax
	movzbl	(%rsi,%rax), %eax
	or	%eax, %edx
	mov	%edx, (%rdi,%rcx,4)
	inc	%ecx
	cmp	$256, %ecx
	jne	palloop

	/* Column terms, computed once per frame. */
	lea	xa(%rip), %r8
	lea	xb(%rip), %r9
	mov	width(%rip), %ebx
	xor	%ecx, %ecx
colloop:
	mov	%ecx, %eax
	shr	$2, %eax
	mov	t(%rip), %edx
	shr	$4, %edx
	add	%edx, %eax
	movzbl	%al, %eax
	movzbl	(%rsi,%rax), %eax
	mov	%al, (%r8,%rcx)
	mov	%ecx, %eax
	shr	$3, %eax
	mov	t(%rip), %edx
	shr	$5, %edx
	sub	%edx, %eax
	movzbl	%al, %eax
	movzbl	(%rsi,%rax), %eax
	mov	%al, (%r9,%rcx)
	inc	%ecx
	cmp	%ebx, %ecx
	jb	colloop

	/* Rows. */
	lea	pal(%rip), %r10
	mov	t(%rip), %r11d
	shr	$4, %r11d
	neg	%r11d				/* diagonal phase */
	mov	dst(%rip), %rdi
	xor	%r13d, %r13d			/* y */
rowloop:
	mov	%r13d, %eax			/* ebp = S[y/4 + t/32] */
	shr	$2, %eax
	mov	t(%rip), %edx
	shr	$5, %edx
	add	%edx, %eax
	movzbl	%al, %eax
	movzbl	(%rsi,%rax), %ebp
	mov	%r13d, %eax			/* r15 = S[y/8 + t/64] */
	shr	$3, %eax
	mov	t(%rip), %edx
	shr	$6, %edx
	add	%edx, %eax
	movzbl	%al, %eax
	movzbl	(%rsi,%rax), %r15d
	xor	%ecx, %ecx			/* x */
pixloop:
	movzbl	(%r8,%rcx), %eax
	add	%ebp, %eax
	lea	(%rcx,%r13), %edx
	shr	$3, %edx
	add	%r11d, %edx
	movzbl	%dl, %edx
	movzbl	(%rsi,%rdx), %edx
	add	%edx, %eax
	movzbl	(%r9,%rcx), %edx
	add	%r15d, %edx
	movzbl	%dl, %edx
	movzbl	(%rsi,%rdx), %edx
	add	%edx, %eax
	shr	$2, %eax
	mov	(%r10,%rax,4), %eax
	mov	%eax, (%rdi,%rcx,4)
	inc	%ecx
	cmp	%ebx, %ecx
	jb	pixloop
	mov	dumb+drm_mode_create_dumb_pitch(%rip), %eax
	add	%rax, %rdi
	inc	%r13d
	cmp	height(%rip), %r13d
	jb	rowloop
	ret

/*
 * Child process: techno synthesizer. Never returns.
 *
 * The song is 4 bars of 16 steps over Am F C G at 128 BPM. A beat is
 * 4 steps; the position in the beat (step % 4) picks the instruments:
 *   0: kick  = sine starting at 180 Hz, pitch falls to 55 Hz, then rings
 *              with an exponential decay through position 1 (~200 ms)
 *   2-3: bass = saw + sine sub, two octaves below the chord root,
 *              plucked envelope, octave up on position 3 (off-beat bass)
 *   2: hat   = short burst of noise on the off-beat
 *   all: lead = quiet square arpeggio, one octave above the chord
 * Kick + bass go through a soft clipper (saturation), which adds the
 * harmonics that make low notes audible, then the hat and lead are added.
 * Oscillators are 32-bit phase accumulators: phase += inc each sample,
 * the top bit gives the square wave, the top 8 bits index sintab, and the
 * phase itself read as a signed number is a sawtooth.
 * The kick state lives in memory (kinc, kphase, kamp) because it spans
 * several steps and syscalls zero r8-r10 on return.
 * If /dev/dsp cannot be opened the child just exits and the demo is silent.
 */
music:
#ifdef DUMP_AUDIO
	/* Test build: write raw samples to a file instead of /dev/dsp. */
	lea	dumpfile(%rip), %rdi
	mov	$(O_WRONLY | O_CREAT | O_TRUNC), %esi
	mov	$0644, %edx
	mov	$SYS_open, %eax
	try	20
	mov	%eax, fd(%rip)
#else
	lea	dsp(%rip), %rdi
	mov	$O_WRONLY, %esi
	mov	$SYS_open, %eax
	try	20
	mov	%eax, fd(%rip)			/* child's own copy of fd */
	drm	SNDCTL_DSP_SETFMT, fmt, 21
	drm	SNDCTL_DSP_CHANNELS, chans, 22
	drm	SNDCTL_DSP_SPEED, rate, 23
#endif

	xor	%r13d, %r13d			/* step number */
	xor	%r14d, %r14d			/* lead phase */
	xor	%r15d, %r15d			/* bass phase */
mstep:
	cmp	$NSTEPS, %r13d
	jae	mdone
	lea	sintab(%rip), %rsi		/* write() below reuses rsi */
	mov	%r13d, %eax			/* rbx = chords[bar % 4] */
	shr	$4, %eax
	and	$3, %eax
	shl	$4, %eax
	lea	chords(%rip), %rbx
	add	%rax, %rbx
	mov	%r13d, %eax
	and	$3, %eax
	mov	(%rbx,%rax,4), %r8d		/* lead inc, one octave up */
	shl	$1, %r8d
	mov	(%rbx), %r9d			/* bass inc, two octaves down */
	shr	$2, %r9d
	mov	%r13d, %ebp			/* ebp = position in the beat */
	and	$3, %ebp
	cmp	$3, %ebp
	jne	1f
	shl	$1, %r9d			/* last 16th: bass octave jump */
1:
	test	%ebp, %ebp			/* on the beat: restart the kick */
	jnz	2f
	movl	$KICK_INC, kinc(%rip)
	movl	$0, kphase(%rip)
	movl	$KICK_AMP, kamp(%rip)
2:
	mov	kinc(%rip), %r10d
	mov	kphase(%rip), %r11d
	mov	kamp(%rip), %r12d

	lea	abuf(%rip), %rdi
	mov	$STEP_LEN, %ecx			/* countdown, also the envelope */
msample:
	/* Kick, every sample: its tail spans the following step. */
	add	%r10d, %r11d
	mov	%r11d, %edx
	shr	$24, %edx
	movzbl	(%rsi,%rdx), %edx
	sub	$128, %edx			/* sine, -127..127 */
	mov	%r12d, %eax
	shr	$16, %eax			/* amplitude, 368 => 0 */
	imul	%edx, %eax			/* peak about +/- 46700 */
	mov	%eax, %ebx			/* ebx = low end (kick + bass) */
	mov	%r12d, %eax			/* amp *= 1 - 1/4096: -12 dB/step */
	shr	$12, %eax
	sub	%eax, %r12d
	cmp	$KICK_MIN, %r10d
	jbe	1f
	mov	%r10d, %eax			/* pitch *= 1 - 1/1024 */
	shr	$10, %eax
	sub	%eax, %r10d
1:
	cmp	$2, %ebp			/* bass: positions 2 and 3 */
	jb	msat
	add	%r9d, %r15d
	mov	%r15d, %eax			/* saw: phase as signed, +/- 4096 */
	sar	$19, %eax
	mov	%r15d, %edx			/* sub: sine, +/- 4064 */
	shr	$24, %edx
	movzbl	(%rsi,%rdx), %edx
	sub	$128, %edx
	shl	$5, %edx
	add	%edx, %eax
	imul	%ecx, %eax			/* envelope: ecx = STEP_LEN => 0 */
	sar	$11, %eax			/* peak about +/- 22400 */
	add	%eax, %ebx

msat:
	/*
	 * Soft clip x = ebx: clamp to +/-32767, then
	 * y = (3x - x^3 / 2^30) / 2, a smooth curve that bends loud samples
	 * toward +/-32768 instead of cutting them flat. Then scale by 3/4 to
	 * leave room for the hat and lead.
	 */
	cmp	$32767, %ebx
	jle	1f
	mov	$32767, %ebx
1:	cmp	$-32767, %ebx
	jge	2f
	mov	$-32767, %ebx
2:	movslq	%ebx, %rax
	mov	%rax, %rdx
	imul	%rdx, %rdx			/* x^2 */
	imul	%rax, %rdx			/* x^3, fits in 64 bits */
	sar	$30, %rdx
	lea	(%rax,%rax,2), %rax		/* 3x */
	sub	%rdx, %rax
	sar	$1, %rax			/* +/- 32768 */
	lea	(%rax,%rax,2), %rax
	sar	$2, %rax			/* * 3/4: +/- 24576 */
	mov	%eax, %ebx

	add	%r8d, %r14d			/* lead: +/- ecx/4 */
	mov	%r14d, %edx
	sar	$31, %edx			/* 0 or -1 from the top bit */
	mov	%ecx, %eax
	shr	$2, %eax
	xor	%edx, %eax
	sub	%edx, %eax			/* negate when edx = -1 */
	add	%eax, %ebx

	cmp	$2, %ebp			/* hat: off-beat only */
	jne	mmix
	mov	%ecx, %eax
	sub	$(STEP_LEN - HAT_LEN), %eax	/* amplitude HAT_LEN => 0 */
	jle	mmix
	imul	$1103515245, noise(%rip), %edx	/* noise: linear congruential */
	add	$12345, %edx			/* generator, as in C rand() */
	mov	%edx, noise(%rip)
	sar	$21, %edx			/* +/- 1024 */
	imul	%edx, %eax
	sar	$9, %eax			/* peak about +/- 3000 */
	add	%eax, %ebx
mmix:
	mov	%bx, (%rdi)
	add	$2, %rdi
	dec	%ecx
	jnz	msample

	mov	%r10d, kinc(%rip)		/* save the kick for next step */
	mov	%r11d, kphase(%rip)
	mov	%r12d, kamp(%rip)

	lea	abuf(%rip), %r12		/* write the step, short writes ok */
	mov	$(STEP_LEN * 2), %ebx
mwrite:
	mov	fd(%rip), %edi
	mov	%r12, %rsi
	mov	%rbx, %rdx
	mov	$SYS_write, %eax
	try	24
	add	%rax, %r12
	sub	%rax, %rbx
	jnz	mwrite
	inc	%r13d
	jmp	mstep
mdone:
	xor	%edi, %edi
	jmp	quit

	.section .rodata
card:	.asciz	"/dev/dri/card0"
dsp:	.asciz	"/dev/dsp"
#ifdef DUMP_AUDIO
dumpfile: .asciz "plasma-audio.raw"
#endif
	.p2align 2
c128:	.long	128
c127:	.long	127
fmt:	.long	AFMT_S16_LE
chans:	.long	1
rate:	.long	RATE
/*
 * Phase increments: inc = round(freq * 2^32 / 48000).
 * Each chord: root, third, fifth, octave.
 */
chords:
	.long	19685267, 23410256, 29494793, 39370534	/* Am: A3 C4 E4 A4 */
	.long	15623838, 19685267, 23410256, 31248571	/* F:  F3 A3 C4 F4 */
	.long	23410256, 29494793, 35075566, 46819617	/* C:  C4 E4 G4 C5 */
	.long	17537783, 22095817, 26276252, 35075566	/* G:  G3 B3 D4 G4 */

	.bss
	.p2align 3
t0:	.space	8
dst:	.space	8
fbmem:	.space	8 * 2
ts:	.space	16
res:	.space	drm_mode_card_res_sizeof
conn:	.space	drm_mode_get_connector_sizeof
	.p2align 3
crtc:	.space	drm_mode_crtc_sizeof
saved:	.space	drm_mode_crtc_sizeof
dumb:	.space	drm_mode_create_dumb_sizeof
mapd:	.space	drm_mode_map_dumb_sizeof
flip:	.space	drm_mode_crtc_page_flip_sizeof
event:	.space	64
	.p2align 2
enc:	.space	drm_mode_get_encoder_sizeof
fbcmd:	.space	drm_mode_fb_cmd_sizeof
fbid:	.space	4 * 2
step:	.space	4
fd:	.space	4
child:	.space	4
back:	.space	4
width:	.space	4
height:	.space	4
crtcid:	.space	4
connid:	.space	4
t:	.space	4
tmp:	.space	4
noise:	.space	4
kinc:	.space	4
kphase:	.space	4
kamp:	.space	4
conn_ids: .space 4 * MAXCONN
crtc_ids: .space 4 * MAXCONN
pal:	.space	4 * 256
modes:	.space	drm_mode_modeinfo_sizeof * MAXMODES
sintab:	.space	256
xa:	.space	MAXW
xb:	.space	MAXW
abuf:	.space	STEP_LEN * 2
