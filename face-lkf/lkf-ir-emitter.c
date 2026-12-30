/*
 * lkf-ir-emitter: switch the IR illuminator of the X1 Fold's IR camera (SunplusIT 174f:118e,
 * USB interface 02) on or off. The emitter is off by default; Microsoft's UVC face-auth
 * extension unit (ID 7, GUID 0f3f95dc-2632-4c4e-92c9-a04782f43bc8, selector 6, 9 bytes) turns
 * it on: byte 0 = entry count, byte 1 = streaming interface, byte 2 = mode bitmask, 0x01 =
 * normal (emitter off), 0x02 = alternate-frame illumination (lit/unlit frames alternate).
 * Only byte 2 is changed. The setting survives USB autosuspend, not a re-enumeration/reboot.
 *
 *   lkf-ir-emitter [--on | --off | --status] [device]    (default --on, by-path of the IR node)
 *
 * --status prints on, off or "other <hex>". Exit 0 = success, 1 = failure (stderr + syslog).
 * Works as root and as the user that has the node (uaccess ACL).
 * Build: cc -O2 -Wall -Wextra -o lkf-ir-emitter lkf-ir-emitter.c
 */
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/usb/video.h>
#include <linux/uvcvideo.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <syslog.h>
#include <unistd.h>

#define DEFAULT_DEV "/dev/v4l/by-path/pci-0000:00:14.0-usb-0:2.1:1.2-video-index0"
#define XU_UNIT 7
#define XU_SEL 6
#define XU_LEN 9
#define MODE_OFF 0x01
#define MODE_ALT 0x02

static int fail(const char *fmt, ...)
{
	char msg[256];
	va_list ap;

	va_start(ap, fmt);
	vsnprintf(msg, sizeof(msg), fmt, ap);
	va_end(ap);
	fprintf(stderr, "lkf-ir-emitter: %s\n", msg);
	syslog(LOG_ERR, "%s", msg);
	return 1;
}

/* Read the first line of a sysfs attribute into buf, stripping the newline. */
static int read_attr(const char *path, char *buf, size_t len)
{
	FILE *f = fopen(path, "r");

	buf[0] = 0;
	if (!f)
		return -1;
	if (!fgets(buf, len, f)) {
		fclose(f);
		buf[0] = 0;
		return -1;
	}
	fclose(f);
	buf[strcspn(buf, "\n")] = 0;
	return 0;
}

/* Is this video node the IR camera: USB 174f:118e, interface 02? */
static int check_device(const char *real)
{
	char path[PATH_MAX], buf[64];
	const char *name = strrchr(real, '/');

	if (!name || strncmp(name + 1, "video", 5))
		return fail("%s is not a /dev/videoN node", real);
	name++;
	snprintf(path, sizeof(path), "/sys/class/video4linux/%s/device/bInterfaceNumber", name);
	if (read_attr(path, buf, sizeof(buf)) || strcmp(buf, "02"))
		return fail("%s is not USB interface 02 (got '%s')", real, buf);
	snprintf(path, sizeof(path), "/sys/class/video4linux/%s/device/../idVendor", name);
	if (read_attr(path, buf, sizeof(buf)) || strcmp(buf, "174f"))
		return fail("%s: USB vendor is not 174f (got '%s')", real, buf);
	snprintf(path, sizeof(path), "/sys/class/video4linux/%s/device/../idProduct", name);
	if (read_attr(path, buf, sizeof(buf)) || strcmp(buf, "118e"))
		return fail("%s: USB product is not 118e (got '%s')", real, buf);
	return 0;
}

static int xu(int fd, __u8 query, void *data, __u16 size)
{
	struct uvc_xu_control_query q = {
		.unit = XU_UNIT, .selector = XU_SEL, .query = query, .size = size, .data = data,
	};

	return ioctl(fd, UVCIOC_CTRL_QUERY, &q);
}

int main(int argc, char **argv)
{
	const char *mode = "--on", *dev = DEFAULT_DEV;
	char real[PATH_MAX];
	__u8 cur[XU_LEN], max[XU_LEN], len[2], want;
	int fd, i;

	openlog("lkf-ir-emitter", LOG_PID, LOG_DAEMON);
	for (i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "--on") || !strcmp(argv[i], "--off") || !strcmp(argv[i], "--status"))
			mode = argv[i];
		else if (argv[i][0] != '-')
			dev = argv[i];
		else {
			fprintf(stderr, "usage: lkf-ir-emitter [--on | --off | --status] [device]\n");
			return 1;
		}
	}

	if (!realpath(dev, real))
		return fail("%s: %s", dev, strerror(errno));
	if (check_device(real))
		return 1;
	fd = open(real, O_RDWR);
	if (fd < 0)
		return fail("open %s: %s", real, strerror(errno));

	memset(len, 0, sizeof(len));
	if (xu(fd, UVC_GET_LEN, len, 2) < 0)
		return fail("GET_LEN: %s", strerror(errno));
	if ((len[0] | len[1] << 8) != XU_LEN)
		return fail("control length is %u, expected %u", len[0] | len[1] << 8, XU_LEN);
	if (xu(fd, UVC_GET_MAX, max, XU_LEN) < 0)
		return fail("GET_MAX: %s", strerror(errno));
	if (!(max[2] & MODE_ALT))
		return fail("camera does not offer alternate-frame illumination (max mode 0x%02x)", max[2]);
	if (xu(fd, UVC_GET_CUR, cur, XU_LEN) < 0)
		return fail("GET_CUR: %s", strerror(errno));

	if (!strcmp(mode, "--status")) {
		if (cur[2] == MODE_ALT) {
			puts("on");
		} else if (cur[2] == MODE_OFF) {
			puts("off");
		} else {
			printf("other");
			for (i = 0; i < XU_LEN; i++)
				printf(" %02x", cur[i]);
			putchar('\n');
		}
		return 0;
	}

	want = !strcmp(mode, "--on") ? MODE_ALT : MODE_OFF;
	if (cur[2] != want) {
		cur[2] = want;
		if (xu(fd, UVC_SET_CUR, cur, XU_LEN) < 0)
			return fail("SET_CUR: %s", strerror(errno));
		if (xu(fd, UVC_GET_CUR, cur, XU_LEN) < 0)
			return fail("GET_CUR after set: %s", strerror(errno));
		if (cur[2] != want)
			return fail("mode is 0x%02x after setting 0x%02x", cur[2], want);
	}
	close(fd);
	return 0;
}
