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
#define MAXR		256		/* orb body radius limit, pixels */
#define ZMAX		(4 * MAXR + 4)	/* depth buffer side limit */
#define NHORN		48		/* spheres per horn */
#define NSPH		(1 + 2 * NHORN)	/* body + 2 horns */
#define DUMP_N		8		/* test build: frames to dump */
#define DUMP_DT		117		/* test build: ms between frames */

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

/* Clamp register r to 0 .. lim. */
.macro clampi r, lim
	test	\r, \r
	jns	8f
	xor	\r, \r
8:	cmp	\lim, \r
	jle	9f
	mov	\lim, \r
9:
.endm

/* rdi = address of framebuffer row r. */
.macro rowptr r
	mov	\r, %eax
	imul	dumb+drm_mode_create_dumb_pitch(%rip), %eax
	mov	dst(%rip), %rdi
	add	%rax, %rdi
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
	call	mkorb				/* 3D model of the FreeBSD orb */
#ifdef DUMP_FRAMES
	/*
	 * Test build: render DUMP_N frames at 1280x720 into memory, every
	 * DUMP_DT ms, and write them as raw BGRX pixels to a file.
	 */
	movl	$1280, width(%rip)
	movl	$720, height(%rip)
	movl	$(1280 * 4), dumb+drm_mode_create_dumb_pitch(%rip)
	lea	fbuf(%rip), %rax
	mov	%rax, dst(%rip)
	lea	framefile(%rip), %rdi
	mov	$(O_WRONLY | O_CREAT | O_TRUNC), %esi
	mov	$0644, %edx
	mov	$SYS_open, %eax
	try	1
	mov	%eax, fd(%rip)
	xor	%r14d, %r14d
dumploop:
	imul	$DUMP_DT, %r14d, %eax
	mov	%eax, t(%rip)
	call	render
	call	orb
	mov	fd(%rip), %edi
	lea	fbuf(%rip), %rsi
	mov	$(1280 * 720 * 4), %edx
	mov	$SYS_write, %eax
	try	2
	inc	%r14d
	cmp	$DUMP_N, %r14d
	jne	dumploop
	xor	%edi, %edi
	jmp	quit
#endif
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
	call	orb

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
	call	orb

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
 * The FreeBSD orb, drawn over the plasma at time t into dst.
 *
 * 3D model, in "orb units" (body radius 1, x right, y up, z toward the
 * viewer): the body is one sphere, each horn a chain of NHORN spheres of
 * decreasing radius along a curve (built once by mkorb). Each frame:
 *   - the model is rotated around the vertical axis (it rocks left/right),
 *   - each sphere is projected to the screen (orthographic: x, y scaled
 *     by the radius in pixels) and drawn as an "impostor": for every pixel
 *     of its square, the sphere surface depth and normal are computed
 *     directly from the distance to the centre,
 *   - a depth buffer (zbuf) keeps, per pixel, the nearest surface so far,
 *     so spheres hide each other correctly where horns meet the body,
 *   - the orb bounces with a parabola, landing every 2 beats of the music,
 *     above a dithered shadow on an invisible floor.
 */
orb:
	/* Body radius in pixels: Rpx = min(height / 6, MAXR). */
	mov	height(%rip), %eax
	xor	%edx, %edx
	mov	$6, %ecx
	div	%ecx
	cmp	$MAXR, %eax
	jbe	1f
	mov	$MAXR, %eax
1:	mov	%eax, rpx_i(%rip)
	cvtsi2ss %eax, %xmm0
	movss	%xmm0, rpx(%rip)
	lea	4(,%rax,4), %ecx		/* depth buffer side: 4 Rpx + 4 */
	mov	%ecx, zw(%rip)

	/* Floor at 15/16 of the screen height. */
	mov	height(%rip), %eax
	mov	%eax, %edx
	shr	$4, %edx
	sub	%edx, %eax
	cvtsi2ss %eax, %xmm0
	movss	%xmm0, floory(%rip)

	/*
	 * Bounce: p = phase in the bounce period (0..1), h = 4p(1-p) is a
	 * parabola, 0 on the floor and 1 at the top. The period is 2 beats
	 * = 937.5 ms, so in half-milliseconds: p = (2t mod 1875) / 1875.
	 */
	mov	t(%rip), %eax
	add	%eax, %eax
	xor	%edx, %edx
	mov	$1875, %ecx
	div	%ecx
	cvtsi2ss %edx, %xmm0
	mulss	f_inv1875(%rip), %xmm0		/* p */
	movss	f_one(%rip), %xmm1
	subss	%xmm0, %xmm1
	mulss	%xmm0, %xmm1
	mulss	f_four(%rip), %xmm1		/* h */

	/*
	 * Rubber ball: while h < SQ (around each landing) the orb touches
	 * the floor and is squashed, by s = (SQ - h) / SQ, 1 at the impact.
	 * It gets 30% shorter and 15% wider at most. The flight height uses
	 * hn = (h - SQ) / (1 - SQ), so it reaches the floor when s starts.
	 */
	movss	f_sq(%rip), %xmm4
	subss	%xmm1, %xmm4
	mulss	f_invsq(%rip), %xmm4
	maxss	f_zero(%rip), %xmm4		/* s */
	movss	f_one(%rip), %xmm5
	movss	%xmm4, %xmm6
	mulss	f_0_3(%rip), %xmm6
	subss	%xmm6, %xmm5			/* sy = 1 - 0.3 s */
	mulss	rpx(%rip), %xmm5
	movss	%xmm5, rpxy(%rip)		/* vertical radius scale */
	mulss	f_0_15(%rip), %xmm4
	addss	f_one(%rip), %xmm4		/* sx = 1 + 0.15 s */
	mulss	rpx(%rip), %xmm4
	movss	%xmm4, rpxx(%rip)		/* horizontal radius scale */
	subss	f_sq(%rip), %xmm1
	mulss	f_invsq1(%rip), %xmm1
	maxss	f_zero(%rip), %xmm1		/* hn */
	movss	%xmm1, hb(%rip)

	movss	floory(%rip), %xmm2		/* jump height: floor - 3.2 Rpx */
	movss	rpx(%rip), %xmm3
	mulss	f_3_2(%rip), %xmm3
	subss	%xmm3, %xmm2
	maxss	f_zero(%rip), %xmm2
	mulss	%xmm1, %xmm2
	movss	floory(%rip), %xmm0		/* cy = floor - Rpx sy - hn jump */
	subss	rpxy(%rip), %xmm0
	subss	%xmm2, %xmm0
	movss	%xmm0, cyf(%rip)

	/* cx swings across the screen: w/2 + (w/2 - 2 Rpx) sin(2 pi t / 7 s) */
	fildl	t(%rip)
	fmuls	f_w7000(%rip)
	fsin
	fstps	tmpf(%rip)
	mov	width(%rip), %eax
	shr	$1, %eax
	mov	rpx_i(%rip), %ecx
	add	%ecx, %ecx
	mov	%eax, %edx
	sub	%ecx, %edx
	cvtsi2ss %edx, %xmm0
	mulss	tmpf(%rip), %xmm0
	cvtsi2ss %eax, %xmm1
	addss	%xmm1, %xmm0
	movss	%xmm0, cxf(%rip)

	/* Rotation angle a = -0.35 + 0.6 sin(2 pi t / 4 s), then cos, sin. */
	fildl	t(%rip)
	fmuls	f_w4000(%rip)
	fsin
	fmuls	f_0_6(%rip)
	fadds	f_m0_35(%rip)
	fsincos					/* st0 = cos a, st1 = sin a */
	fstps	caf(%rip)
	fstps	saf(%rip)

	/* Depth buffer: a zw x zw square centred on the orb, cleared to -inf. */
	mov	zw(%rip), %ecx
	shr	$1, %ecx
	cvttss2si cxf(%rip), %eax
	sub	%ecx, %eax
	mov	%eax, zbx0(%rip)
	cvttss2si cyf(%rip), %eax
	sub	%ecx, %eax
	mov	%eax, zby0(%rip)
	lea	zbuf(%rip), %rdi
	mov	zw(%rip), %ecx
	imul	%ecx, %ecx
	mov	$0xff800000, %eax		/* -infinity as a float */
	rep stosl

	/*
	 * Shadow: an ellipse on the floor, smaller when the orb is high.
	 * Drawn by blacking out every other pixel (checkerboard dithering):
	 * it looks 50% darker without reading the framebuffer back, which is
	 * slow because it lives in write-combined graphics memory.
	 */
	movss	hb(%rip), %xmm1
	mulss	f_half(%rip), %xmm1
	movss	f_1_1(%rip), %xmm0
	subss	%xmm1, %xmm0
	mulss	rpxx(%rip), %xmm0		/* half width w */
	movss	%xmm0, %xmm1
	mulss	f_0_2(%rip), %xmm1		/* half height */
	movss	f_one(%rip), %xmm14
	divss	%xmm0, %xmm14
	movss	f_one(%rip), %xmm15
	divss	%xmm1, %xmm15
	movss	cxf(%rip), %xmm2
	subss	%xmm0, %xmm2
	cvttss2si %xmm2, %r11d
	clampi	%r11d, width(%rip)
	movss	cxf(%rip), %xmm2
	addss	%xmm0, %xmm2
	cvttss2si %xmm2, %r8d
	inc	%r8d
	clampi	%r8d, width(%rip)
	movss	floory(%rip), %xmm2
	subss	%xmm1, %xmm2
	cvttss2si %xmm2, %r9d
	clampi	%r9d, height(%rip)
	movss	floory(%rip), %xmm2
	addss	%xmm1, %xmm2
	cvttss2si %xmm2, %r10d
	inc	%r10d
	clampi	%r10d, height(%rip)
	cmp	%r8d, %r11d
	jge	shdone
	cmp	%r10d, %r9d
	jge	shdone
shrow:
	cvtsi2ss %r9d, %xmm2
	subss	floory(%rip), %xmm2
	mulss	%xmm15, %xmm2
	mulss	%xmm2, %xmm2			/* (dy / half height)^2 */
	rowptr	%r9d
	mov	%r11d, %ecx
shpix:
	mov	%ecx, %eax			/* checkerboard: skip odd x + y */
	xor	%r9d, %eax
	test	$1, %eax
	jnz	shnext
	cvtsi2ss %ecx, %xmm3
	subss	cxf(%rip), %xmm3
	mulss	%xmm14, %xmm3
	mulss	%xmm3, %xmm3
	addss	%xmm2, %xmm3
	comiss	f_one(%rip), %xmm3		/* inside the ellipse? */
	jae	shnext
	movl	$0, (%rdi,%rcx,4)
shnext:
	inc	%ecx
	cmp	%r8d, %ecx
	jl	shpix
	inc	%r9d
	cmp	%r10d, %r9d
	jl	shrow
shdone:

	/*
	 * Spheres. Registers while drawing one sphere:
	 *   xmm8 = 1 / y radius in pixels (differs from x when squashed),
	 *   xmm9 = centre y (screen), xmm10 = ny, xmm11 = ny^2,
	 *   xmm12 = radius (orb units), xmm13 = centre depth z,
	 *   xmm14 = centre x (screen), xmm15 = 1 / x radius in pixels,
	 *   r11d..r8d = x range, r9d..r10d = y range, rdi = framebuffer row,
	 *   rbx = depth buffer row (indexed by screen x).
	 */
	lea	sph(%rip), %r12
	mov	$NSPH, %r13d
sphloop:
	movss	(%r12), %xmm0			/* rotate around y: */
	movss	8(%r12), %xmm1
	movss	%xmm0, %xmm2			/* xr = x cos a + z sin a */
	mulss	caf(%rip), %xmm2
	movss	%xmm1, %xmm3
	mulss	saf(%rip), %xmm3
	addss	%xmm3, %xmm2
	mulss	caf(%rip), %xmm1		/* zr = z cos a - x sin a */
	mulss	saf(%rip), %xmm0
	subss	%xmm0, %xmm1
	movss	%xmm1, %xmm13
	movss	12(%r12), %xmm12

	mulss	rpxx(%rip), %xmm2		/* project to the screen */
	addss	cxf(%rip), %xmm2
	movss	%xmm2, %xmm14			/* centre x */
	movss	4(%r12), %xmm3
	mulss	rpxy(%rip), %xmm3
	movss	cyf(%rip), %xmm9
	subss	%xmm3, %xmm9			/* centre y (screen y goes down) */
	movss	%xmm12, %xmm5
	mulss	rpxx(%rip), %xmm5		/* x radius in pixels */
	movss	f_one(%rip), %xmm15
	divss	%xmm5, %xmm15
	movss	%xmm12, %xmm7
	mulss	rpxy(%rip), %xmm7		/* y radius in pixels */
	movss	f_one(%rip), %xmm8
	divss	%xmm7, %xmm8

	movss	%xmm14, %xmm6			/* bounding square, clipped */
	subss	%xmm5, %xmm6
	cvttss2si %xmm6, %r11d
	clampi	%r11d, width(%rip)
	movss	%xmm14, %xmm6
	addss	%xmm5, %xmm6
	cvttss2si %xmm6, %r8d
	inc	%r8d
	clampi	%r8d, width(%rip)
	movss	%xmm9, %xmm6
	subss	%xmm7, %xmm6
	cvttss2si %xmm6, %r9d
	clampi	%r9d, height(%rip)
	movss	%xmm9, %xmm6
	addss	%xmm7, %xmm6
	cvttss2si %xmm6, %r10d
	inc	%r10d
	clampi	%r10d, height(%rip)
	cmp	%r8d, %r11d
	jge	sphnext
	cmp	%r10d, %r9d
	jge	sphnext
	subss	f_half(%rip), %xmm14		/* sample at pixel centres */
	subss	f_half(%rip), %xmm9

sphrow:
	cvtsi2ss %r9d, %xmm0			/* ny = (centre y - y) / ry */
	movss	%xmm9, %xmm10
	subss	%xmm0, %xmm10
	mulss	%xmm8, %xmm10
	movss	%xmm10, %xmm11
	mulss	%xmm11, %xmm11
	comiss	f_one(%rip), %xmm11		/* row misses the circle */
	jae	sphrownext
	rowptr	%r9d
	mov	%r9d, %eax			/* rbx = &zbuf[row][-zbx0] */
	sub	zby0(%rip), %eax
	imul	zw(%rip), %eax
	sub	zbx0(%rip), %eax
	cltq
	lea	zbuf(%rip), %rbx
	lea	(%rbx,%rax,4), %rbx
	mov	%r11d, %ecx
sphpix:
	cvtsi2ss %ecx, %xmm0			/* nx = (x - centre x) / rx */
	subss	%xmm14, %xmm0
	mulss	%xmm15, %xmm0
	movss	%xmm0, %xmm1
	mulss	%xmm1, %xmm1
	addss	%xmm11, %xmm1			/* nx^2 + ny^2 */
	comiss	f_one(%rip), %xmm1		/* outside the circle */
	jae	sphpixnext
	movss	f_one(%rip), %xmm2		/* nz = sqrt(1 - nx^2 - ny^2) */
	subss	%xmm1, %xmm2
	sqrtss	%xmm2, %xmm2
	movss	%xmm2, %xmm3			/* surface depth = z + r nz */
	mulss	%xmm12, %xmm3
	addss	%xmm13, %xmm3
	comiss	(%rbx,%rcx,4), %xmm3		/* behind what is there? */
	jbe	sphpixnext
	movss	%xmm3, (%rbx,%rcx,4)
	call	shade
	mov	%eax, (%rdi,%rcx,4)
sphpixnext:
	inc	%ecx
	cmp	%r8d, %ecx
	jl	sphpix
sphrownext:
	inc	%r9d
	cmp	%r10d, %r9d
	jl	sphrow
sphnext:
	add	$16, %r12
	dec	%r13d
	jnz	sphloop
	ret

/*
 * Colour of a surface point with normal (nx, ny, nz) = (xmm0, xmm10,
 * xmm2), returned as 0x00RRGGBB in eax. Glossy red:
 *   diffuse  = max(0, n . L), L = light from the upper left
 *   specular = max(0, n . H)^32, H = half-way between L and the viewer
 *   rim      = (1 - nz)^2 on the left side: the white glassy edge
 * B, G, R are computed together in one SSE register (4 floats), then
 * converted and packed to bytes with saturation (values > 255 => 255).
 */
shade:
	movss	%xmm0, %xmm3			/* diffuse */
	mulss	f_lx(%rip), %xmm3
	movss	%xmm10, %xmm4
	mulss	f_ly(%rip), %xmm4
	addss	%xmm4, %xmm3
	movss	%xmm2, %xmm4
	mulss	f_lz(%rip), %xmm4
	addss	%xmm4, %xmm3
	maxss	f_zero(%rip), %xmm3

	movss	%xmm0, %xmm4			/* specular */
	mulss	f_hx(%rip), %xmm4
	movss	%xmm10, %xmm5
	mulss	f_hy(%rip), %xmm5
	addss	%xmm5, %xmm4
	movss	%xmm2, %xmm5
	mulss	f_hz(%rip), %xmm5
	addss	%xmm5, %xmm4
	maxss	f_zero(%rip), %xmm4
	mulss	%xmm4, %xmm4			/* ^2 */
	mulss	%xmm4, %xmm4			/* ^4 */
	mulss	%xmm4, %xmm4			/* ^8 */
	mulss	%xmm4, %xmm4			/* ^16 */
	mulss	%xmm4, %xmm4			/* ^32 */
	mulss	f_255(%rip), %xmm4

	movss	f_one(%rip), %xmm5		/* rim */
	subss	%xmm2, %xmm5
	movss	%xmm5, %xmm6
	mulss	%xmm6, %xmm6			/* (1 - nz)^2 */
	movss	%xmm0, %xmm5
	mulss	f_half(%rip), %xmm5
	movss	f_half(%rip), %xmm7
	subss	%xmm5, %xmm7			/* 0.5 - 0.5 nx: 1 left, 0 right */
	mulss	%xmm7, %xmm6
	mulss	f_rim(%rip), %xmm6
	addss	%xmm6, %xmm4			/* white = specular + rim */

	shufps	$0, %xmm4, %xmm4		/* broadcast to B, G, R, X */
	shufps	$0, %xmm3, %xmm3
	mulps	v_diff(%rip), %xmm3		/* diffuse * (20, 20, 178, 0) */
	addps	v_amb(%rip), %xmm3		/* + (0, 0, 77, 0) */
	addps	%xmm4, %xmm3
	cvtps2dq %xmm3, %xmm3			/* floats => int32 */
	packssdw %xmm3, %xmm3			/* => int16 */
	packuswb %xmm3, %xmm3			/* => uint8, clamped to 0..255 */
	movd	%xmm3, %eax
	ret

/*
 * Build the orb model in sph[] (x, y, z, radius per sphere): the body,
 * then for each horn NHORN spheres at u = 0 .. 1 along
 *   P(u) = B + u D + u^2 C,  radius = 0.30 - 0.28 u
 * (B on the upper body, D pointing outward, C curling the tip up/in),
 * with x negated for the left horn. Done with packed SSE: one register
 * holds (x, y, z, radius) and the 4 lanes are computed at once.
 */
mkorb:
	lea	sph(%rip), %rdi
	movaps	v_body(%rip), %xmm0
	movaps	%xmm0, (%rdi)
	add	$16, %rdi
	lea	v_sides(%rip), %rsi
	mov	$2, %r8d
mkside:
	xor	%ecx, %ecx
mkhorn:
	cvtsi2ss %ecx, %xmm0
	mulss	f_invh(%rip), %xmm0		/* u = i / (NHORN - 1) */
	shufps	$0, %xmm0, %xmm0
	movaps	v_hornd(%rip), %xmm1
	mulps	%xmm0, %xmm1
	addps	v_hornb(%rip), %xmm1
	mulps	%xmm0, %xmm0
	mulps	v_hornc(%rip), %xmm0
	addps	%xmm0, %xmm1
	mulps	(%rsi), %xmm1			/* (+-1, 1, 1, 1) */
	movaps	%xmm1, (%rdi)
	add	$16, %rdi
	inc	%ecx
	cmp	$NHORN, %ecx
	jne	mkhorn
	add	$16, %rsi
	dec	%r8d
	jnz	mkside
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
#ifdef DUMP_FRAMES
framefile: .asciz "plasma-frames.raw"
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

	.p2align 4
v_body:	.float	0, 0, 0, 1			/* body: centre 0, radius 1 */
v_hornb: .float	0.5614, 0.4411, 0.3609, 0.30	/* B, base radius */
v_hornd: .float	0.60, 0.22, 0.05, -0.28		/* D, radius change */
v_hornc: .float	-0.12, 0.38, 0, 0		/* C */
v_sides: .float	-1, 1, 1, 1			/* left horn: mirror x */
	.float	1, 1, 1, 1			/* right horn */
v_diff:	.float	20, 20, 178, 0			/* B, G, R per unit diffuse */
v_amb:	.float	0, 0, 77, 0			/* ambient red */
f_zero:	.float	0
f_half:	.float	0.5
f_one:	.float	1
f_four:	.float	4
f_0_2:	.float	0.2
f_0_6:	.float	0.6
f_m0_35: .float	-0.35
f_1_1:	.float	1.1
f_3_2:	.float	3.2
f_0_3:	.float	0.3
f_0_15:	.float	0.15
f_sq:	.float	0.15				/* SQ: squash while h < SQ */
f_invsq: .float	6.666667			/* 1 / SQ */
f_invsq1: .float 1.176471			/* 1 / (1 - SQ) */
f_255:	.float	255
f_rim:	.float	255
f_inv1875: .float 0.000533333			/* 1 / 1875 */
f_invh:	.float	0.0212766			/* 1 / (NHORN - 1) */
f_w7000: .float	0.000897598			/* 2 pi / 7000 ms */
f_w4000: .float	0.00157080			/* 2 pi / 4000 ms */
f_lx:	.float	-0.5015				/* light direction L */
f_ly:	.float	0.6018
f_lz:	.float	0.6219
f_hx:	.float	-0.2784				/* half vector H */
f_hy:	.float	0.3341
f_hz:	.float	0.9005

	.bss
	.p2align 4
sph:	.space	16 * NSPH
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
	.p2align 2
rpx_i:	.space	4
zw:	.space	4
zbx0:	.space	4
zby0:	.space	4
rpx:	.space	4
floory:	.space	4
hb:	.space	4
cxf:	.space	4
cyf:	.space	4
caf:	.space	4
saf:	.space	4
tmpf:	.space	4
rpxx:	.space	4
rpxy:	.space	4
zbuf:	.space	4 * ZMAX * ZMAX
#ifdef DUMP_FRAMES
fbuf:	.space	1280 * 720 * 4
#endif
