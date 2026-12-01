/* dlby-stamp: copies stdin to stdout, each line prefixed with the wall-clock
 * time it was read, "<sec>.<usec> ". Never deployed.
 *
 *   dlby-super 2>&1 | dlby-stamp > soak.log
 *
 * tools/soakcheck.sh uses it so a soak log run outside systemd has the same
 * shape as `journalctl -o short-unix` (tools/soak-check.py reads both). The
 * fault markers use the same clock (CLOCK_REALTIME).
 *
 * Exit: 0 at EOF, 70 on a read, write or clock error.
 */
#include <errno.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <sysexits.h>
#include <time.h>
#include <unistd.h>

/* All of buf, or -1 with errno. */
static int write_all(const char *buf, size_t n)
{
	ssize_t w;

	while (n > 0) {
		w = write(STDOUT_FILENO, buf, n);
		if (w < 0) {
			if (errno == EINTR)
				continue;
			return -1;
		}
		buf += w;
		n -= (size_t)w;
	}
	return 0;
}

int main(void)
{
	char in[4096], stamp[32];
	struct timespec ts;
	bool at_line_start = true;
	ssize_t n, i, from;
	int len;

	for (;;) {
		n = read(STDIN_FILENO, in, sizeof(in));
		if (n == 0)
			return EX_OK;
		if (n < 0) {
			if (errno == EINTR)
				continue;
			fprintf(stderr, "dlby-stamp: read_failed err=%s\n", strerror(errno));
			return EX_SOFTWARE;
		}
		for (from = 0, i = 0; i < n; i++) {
			if (at_line_start) {
				if (clock_gettime(CLOCK_REALTIME, &ts) < 0) {
					fprintf(stderr, "dlby-stamp: clock_failed err=%s\n", strerror(errno));
					return EX_SOFTWARE;
				}
				len = snprintf(stamp, sizeof(stamp), "%lld.%06ld ", (long long)ts.tv_sec,
					       ts.tv_nsec / 1000);
				if (len < 0 || (size_t)len >= sizeof(stamp) ||
				    write_all(stamp, (size_t)len) < 0)
					goto write_fail;
				at_line_start = false;
			}
			if (in[i] == '\n') {
				if (write_all(in + from, (size_t)(i + 1 - from)) < 0)
					goto write_fail;
				from = i + 1;
				at_line_start = true;
			}
		}
		if (from < n && write_all(in + from, (size_t)(n - from)) < 0)
			goto write_fail;
	}

write_fail:
	fprintf(stderr, "dlby-stamp: write_failed err=%s\n", strerror(errno));
	return EX_SOFTWARE;
}
