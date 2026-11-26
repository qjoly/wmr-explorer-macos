/* test_libusb_hid.c — checks that we can talk to the IMU (iface 2 HID) and the cameras (iface 3)
 * of 045e:0659 in pure libusb: SET_REPORT via control transfer + interrupt IN EP 0x84. */
#include <libusb.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <stdlib.h>

int main(void)
{
    libusb_context *ctx;
    libusb_init(&ctx);
    libusb_set_option(ctx, LIBUSB_OPTION_LOG_LEVEL, LIBUSB_LOG_LEVEL_WARNING);
    libusb_device_handle *dev = libusb_open_device_with_vid_pid(ctx, 0x045e, 0x0659);
    if (!dev) { printf("open failed\n"); return 1; }

    int r = libusb_claim_interface(dev, 2);
    printf("claim iface 2 -> %d (%s)\n", r, libusb_error_name(r));
    r = libusb_claim_interface(dev, 3);
    printf("claim iface 3 -> %d (%s)\n", r, libusb_error_name(r));
    if (r < 0) return 1;

    /* SET_REPORT output, report ID 0x02 = {0x02, 0x07} (IMU on) */
    uint8_t report[64] = {0x02, 0x07};
    r = libusb_control_transfer(dev, 0x21, 0x09, (0x02 << 8) | 0x02, 2, report, sizeof(report), 1000);
    printf("SET_REPORT -> %d (%s)\n", r, r < 0 ? libusb_error_name(r) : "ok");

    /* interrupt read EP 0x84 */
    uint8_t buf[1024];
    int n_ok = 0;
    for (int i = 0; i < 50; i++) {
        int actual = 0;
        r = libusb_interrupt_transfer(dev, 0x84, buf, sizeof(buf), &actual, 500);
        if (r == 0 && actual > 300) {
            if (n_ok < 5) printf("report id=%02x size=%d ts=%02x%02x\n", buf[0], actual, buf[10], buf[11]);
            n_ok++;
        } else if (r != LIBUSB_ERROR_TIMEOUT) {
            printf("interrupt err %d (%s)\n", r, libusb_error_name(r));
            break;
        }
    }
    printf("reports received: %d\n", n_ok);

    /* camera ON */
    struct __attribute__((packed)) { uint32_t magic, len, cmd; } on = {0x2B6F6C44, 12, 0x81};
    int t = 0;
    r = libusb_bulk_transfer(dev, 0x05, (uint8_t *)&on, sizeof(on), &t, 1000);
    printf("cam ON -> %d (%s)\n", r, r < 0 ? libusb_error_name(r) : "ok");
    uint8_t *fbuf = malloc(700000);
    for (int i = 0; i < 3; i++) {
        int actual = 0;
        r = libusb_bulk_transfer(dev, 0x85, fbuf, 700000, &actual, 2000);
        printf("cam frame -> r=%d actual=%d magic=%.4s\n", r, actual, fbuf);
        if (r != 0) break;
    }
    libusb_release_interface(dev, 2);
    libusb_release_interface(dev, 3);
    libusb_close(dev);
    libusb_exit(ctx);
    return 0;
}
