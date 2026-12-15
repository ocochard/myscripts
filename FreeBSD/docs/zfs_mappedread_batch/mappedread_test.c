/*
 * Throughput and correctness test for read(2) of a ZFS file that has
 * pages in its VM object, the case zfs_read() sends through mappedread().
 *
 *   mappedread_test perf <file> <size_mb> <bs_kb> <reps>
 *	Writes the file, then times sequential pread() of the whole file
 *	with nothing mapped, after touching page 0 through mmap(), and
 *	after touching one page per MiB.  Prints MB/s (best of reps).
 *
 *   mappedread_test phase <file> <size_mb> <bs_kb> <reps> nomap|page0
 *	One of the perf states alone, with a 3 s pause before the reads
 *	to start a profiler.
 *
 *   mappedread_test verify <file> <size_mb>
 *	For each layout below: writes the file, dirties some pages through
 *	a shared mapping, and checks that pread() returns the mapped bytes
 *	for those pages and the file bytes elsewhere, for several request
 *	sizes and misaligned offsets, with the mapping kept and after
 *	munmap().
 *	  dense:  every 7th page dirtied.  Fault read-ahead makes every
 *		  page resident, so only the resident-page copy runs.
 *	  sparse: every 7th page, MADV_RANDOM: only the dirtied pages are
 *		  resident, runs of 6 non-resident pages between them.
 *	  permib: one page per MiB, MADV_RANDOM: runs of 255 pages, longer
 *		  than most requests.
 *	mincore() checks the sparse and permib layouts before and after the
 *	mapped pass; a layout that is not reached fails the test.
 */
#include <sys/param.h>
#include <sys/mman.h>
#include <sys/time.h>

#include <err.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define	MB	(1024 * 1024)

static long pagesz;

static uint64_t
pattern(uint64_t off)
{
	return ((off / 8) * 0x9E3779B97F4A7C15ULL ^ 0x5DEECE66DULL);
}

static void
fill(unsigned char *buf, uint64_t off, size_t len)
{
	for (size_t i = 0; i < len; i += 8) {
		uint64_t v = pattern(off + i);
		memcpy(buf + i, &v, 8);
	}
}

static void
make_file(const char *path, size_t size)
{
	unsigned char *buf;
	int fd;

	if ((buf = malloc(MB)) == NULL)
		err(1, "malloc");
	(void)unlink(path);
	if ((fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0644)) == -1)
		err(1, "open %s", path);
	for (size_t off = 0; off < size; off += MB) {
		fill(buf, off, MB);
		if (pwrite(fd, buf, MB, off) != MB)
			err(1, "pwrite");
	}
	if (fsync(fd) == -1)
		err(1, "fsync");
	close(fd);
	free(buf);
}

static double
now(void)
{
	struct timeval tv;

	gettimeofday(&tv, NULL);
	return (tv.tv_sec + tv.tv_usec / 1e6);
}

/* Best MB/s over reps sequential reads of the whole file. */
static double
read_rate(int fd, size_t size, size_t bs, int reps, unsigned char *buf)
{
	double best = 0;

	for (int r = 0; r < reps; r++) {
		double t0 = now(), dt;

		for (size_t off = 0; off < size; off += bs) {
			size_t n = size - off < bs ? size - off : bs;

			if (pread(fd, buf, n, off) != (ssize_t)n)
				err(1, "pread");
		}
		dt = now() - t0;
		if (size / dt / MB > best)
			best = size / dt / MB;
	}
	return (best);
}

/* Count the resident and the modified pages of a mapping. */
static void
residency(const unsigned char *map, size_t size, size_t *res, size_t *mod)
{
	size_t npg = size / pagesz;
	char *vec;

	if ((vec = malloc(npg)) == NULL)
		err(1, "malloc");
	if (mincore(map, size, vec) == -1)
		err(1, "mincore");
	*res = *mod = 0;
	for (size_t i = 0; i < npg; i++) {
		*res += (vec[i] & MINCORE_INCORE) != 0;
		*mod += (vec[i] & (MINCORE_MODIFIED |
		    MINCORE_MODIFIED_OTHER)) != 0;
	}
	free(vec);
}

static void
touch(int fd, size_t size, size_t stride)
{
	volatile unsigned char *p;
	unsigned sum = 0;
	size_t res, mod;

	p = mmap(NULL, size, PROT_READ, MAP_SHARED, fd, 0);
	if (p == MAP_FAILED)
		err(1, "mmap");
	for (size_t off = 0; off < size; off += stride)
		sum += p[off];
	residency((const unsigned char *)p, size, &res, &mod);
	printf("touch stride=%zu: %zu resident pages\n", stride, res);
	munmap((void *)p, size);
	(void)sum;
}

static int
perf(const char *path, size_t size, size_t bs, int reps)
{
	unsigned char *buf;
	int fd;

	make_file(path, size);
	if ((buf = malloc(bs)) == NULL)
		err(1, "malloc");
	if ((fd = open(path, O_RDONLY)) == -1)
		err(1, "open");
	(void)read_rate(fd, size, bs, 1, buf);	/* load the ARC */
	printf("perf size=%zuMiB bs=%zuKiB nomap        %8.0f MB/s\n",
	    size / MB, bs / 1024, read_rate(fd, size, bs, reps, buf));
	touch(fd, size, size);
	printf("perf size=%zuMiB bs=%zuKiB page0        %8.0f MB/s\n",
	    size / MB, bs / 1024, read_rate(fd, size, bs, reps, buf));
	touch(fd, size, MB);
	printf("perf size=%zuMiB bs=%zuKiB 1page/MiB    %8.0f MB/s\n",
	    size / MB, bs / 1024, read_rate(fd, size, bs, reps, buf));
	touch(fd, size, pagesz);
	printf("perf size=%zuMiB bs=%zuKiB allpages     %8.0f MB/s\n",
	    size / MB, bs / 1024, read_rate(fd, size, bs, reps, buf));
	close(fd);
	free(buf);
	return (0);
}

/*
 * One state only, for profiling: write the file, load the ARC, touch page 0
 * if asked, then wait 3 s (to start a profiler) and read it reps times.
 */
static int
phase(const char *path, size_t size, size_t bs, int reps, int page0)
{
	unsigned char *buf;
	int fd;

	make_file(path, size);
	if ((buf = malloc(bs)) == NULL)
		err(1, "malloc");
	if ((fd = open(path, O_RDONLY)) == -1)
		err(1, "open");
	(void)read_rate(fd, size, bs, 1, buf);
	if (page0)
		touch(fd, size, size);
	sleep(3);
	printf("phase %s bs=%zuKiB %8.0f MB/s\n", page0 ? "page0" : "nomap",
	    bs / 1024, read_rate(fd, size, bs, reps, buf));
	close(fd);
	free(buf);
	return (0);
}

/* Compare pread() of the whole file, in bs pieces from start, to exp. */
static size_t
check(int fd, size_t size, const unsigned char *exp, size_t bs, size_t start)
{
	unsigned char *buf;
	size_t bad = 0;

	if ((buf = malloc(bs)) == NULL)
		err(1, "malloc");
	for (size_t off = start; off < size; off += bs) {
		size_t n = size - off < bs ? size - off : bs;

		if (pread(fd, buf, n, off) != (ssize_t)n)
			err(1, "pread");
		for (size_t i = 0; i < n; i++)
			bad += buf[i] != exp[off + i];
	}
	free(buf);
	return (bad);
}

enum layout { DENSE, SPARSE, PERMIB };
static const char *layout_name[] = { "dense", "sparse", "permib" };

/* Returns the bad byte count, or SIZE_MAX if the layout is not reached. */
static size_t
verify_layout(const char *path, size_t size, enum layout lay)
{
	static const size_t bss[] = { 4096, 4097, 65536 + 123, MB,
	    3 * MB + 7 };
	static const size_t starts[] = { 0, 1, 4095 };
	const size_t pgmb = MB / pagesz;
	unsigned char *exp, *map;
	size_t bad, total = 0, ndirty = 0, res, mod, res2, mod2;
	int fd;

	make_file(path, size);
	if ((exp = malloc(size)) == NULL)
		err(1, "malloc");
	fill(exp, 0, size);
	if ((fd = open(path, O_RDWR)) == -1)
		err(1, "open");
	map = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (map == MAP_FAILED)
		err(1, "mmap");
	if (lay != DENSE && madvise(map, size, MADV_RANDOM) == -1)
		err(1, "madvise");
	for (size_t i = 0;; i++) {
		size_t pg = lay == PERMIB ? i * pgmb + (i * 37) % pgmb :
		    3 + 7 * i;
		size_t o = pg * pagesz + (pg * 61) % (pagesz - 16);

		if (pg * pagesz >= size)
			break;
		memset(map + o, 0xa5 ^ (int)(pg & 0xff), 16);
		memset(exp + o, 0xa5 ^ (int)(pg & 0xff), 16);
		ndirty++;
	}
	residency(map, size, &res, &mod);
	printf("verify %s dirtied=%zu resident=%zu modified=%zu of %zu pages\n",
	    layout_name[lay], ndirty, res, mod, size / pagesz);
	if (lay != DENSE && res != ndirty) {
		printf("verify %s layout not reached\n", layout_name[lay]);
		total = SIZE_MAX;
		goto out;
	}
	for (int pass = 0; pass < 2; pass++) {
		if (pass == 1) {
			residency(map, size, &res2, &mod2);
			printf("verify %s after mapped pass resident=%zu "
			    "modified=%zu\n", layout_name[lay], res2, mod2);
			if (lay != DENSE && res2 != res) {
				printf("verify %s layout changed\n",
				    layout_name[lay]);
				total = SIZE_MAX;
				goto out;
			}
			munmap(map, size);
			map = NULL;
		}
		for (size_t b = 0; b < nitems(bss); b++)
			for (size_t s = 0; s < nitems(starts); s++) {
				bad = check(fd, size, exp, bss[b], starts[s]);
				total += bad;
				printf("verify %s %s bs=%zu start=%zu bad=%zu\n",
				    layout_name[lay],
				    pass ? "unmapped" : "mapped", bss[b],
				    starts[s], bad);
			}
	}
out:
	if (map != NULL)
		munmap(map, size);
	close(fd);
	free(exp);
	return (total);
}

static int
verify(const char *path, size_t size)
{
	size_t bad;
	int failed = 0;

	for (int lay = DENSE; lay <= PERMIB; lay++) {
		bad = verify_layout(path, size, lay);
		if (bad == SIZE_MAX) {
			failed = 1;
			continue;
		}
		printf("verify %s total bad bytes %zu\n", layout_name[lay], bad);
		failed |= bad != 0;
	}
	printf("verify %s\n", failed ? "FAILED" : "passed");
	return (failed);
}

int
main(int argc, char **argv)
{
	setvbuf(stdout, NULL, _IOLBF, 0);
	pagesz = sysconf(_SC_PAGESIZE);
	if (argc == 6 && strcmp(argv[1], "perf") == 0)
		return (perf(argv[2], (size_t)atol(argv[3]) * MB,
		    (size_t)atol(argv[4]) * 1024, atoi(argv[5])));
	if (argc == 4 && strcmp(argv[1], "verify") == 0)
		return (verify(argv[2], (size_t)atol(argv[3]) * MB));
	if (argc == 7 && strcmp(argv[1], "phase") == 0)
		return (phase(argv[2], (size_t)atol(argv[3]) * MB,
		    (size_t)atol(argv[4]) * 1024, atoi(argv[5]),
		    strcmp(argv[6], "page0") == 0));
	fprintf(stderr, "usage: %s perf file size_mb bs_kb reps\n"
	    "       %s verify file size_mb\n"
	    "       %s phase file size_mb bs_kb reps nomap|page0\n",
	    argv[0], argv[0], argv[0]);
	return (2);
}
