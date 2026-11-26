/* test_combo.c — A) libusb caméras seules ; B) hidapi IMU + libusb caméras en parallèle. */
#include <libusb.h>
#include <hidapi.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int cam_test(const char *tag)
{
    static libusb_context *ctx;
    if (!ctx) libusb_init(&ctx);
    libusb_device_handle *dev = libusb_open_device_with_vid_pid(ctx, 0x045e, 0x0659);
    if (!dev) { printf("[%s] open KO\n", tag); return 1; }
    int r = libusb_claim_interface(dev, 3);
    printf("[%s] claim 3 -> %d\n", tag, r);
    if (r < 0) return 1;
    struct __attribute__((packed)) { uint32_t magic, len, cmd; } on = {0x2B6F6C44, 12, 0x81};
    int t = 0;
    r = libusb_bulk_transfer(dev, 0x05, (uint8_t *)&on, sizeof(on), &t, 1000);
    uint8_t *fbuf = malloc(700000);
    int ok = 0;
    for (int i = 0; i < 3; i++) {
        int actual = 0;
        r = libusb_bulk_transfer(dev, 0x85, fbuf, 700000, &actual, 2000);
        printf("[%s] frame r=%d actual=%d magic=%.4s\n", tag, r, actual, r == 0 ? (char *)fbuf : "????");
        if (r == 0 && actual > 1000) ok++;
    }
    printf("[%s] frames OK: %d\n", tag, ok);
    libusb_release_interface(dev, 3);
    libusb_close(dev);
    free(fbuf);
    return ok > 0 ? 0 : 1;
}

int main(int argc, char **argv)
{
    if (argc > 1 && !strcmp(argv[1], "A")) return cam_test("A-libusb-seul");

    /* B : hidapi d'abord */
    hid_init();
    hid_device *h = hid_open(0x045e, 0x0659, NULL);
    printf("[B] hid open %s\n", h ? "OK" : "KO");
    uint8_t on[64] = {0x02, 0x07};
    int w = hid_write(h, on, 64);
    printf("[B] hid_write IMU on -> %d\n", w);
    hid_set_nonblocking(h, 1);
    uint8_t buf[512];
    int n = hid_read_timeout(h, buf, sizeof(buf), 500);
    printf("[B] hid_read -> %d (id=%02x)\n", n, n > 0 ? buf[0] : 0);

    int rc = cam_test("B-avec-hidapi");
    n = hid_read_timeout(h, buf, sizeof(buf), 500);
    printf("[B] hid_read après cam -> %d (id=%02x)\n", n, n > 0 ? buf[0] : 0);
    hid_close(h);
    hid_exit();
    return rc;
}
