/*
 * wmr_probe.c — Sonde du Lenovo Explorer (WMR) sur macOS.
 *
 * Basé sur le driver WMR de Monado (gitlab.freedesktop.org/monado/monado,
 * src/xrt/drivers/wmr) : protocole HID "HoloLens Sensors" (IMU + config),
 * périphérique compagnon "QHMD", et interface caméra USB3 Cypress.
 *
 * Compile:
 *   clang -O2 -I/opt/homebrew/include/hidapi -I/opt/homebrew/include/libusb-1.0 \
 *         wmr_probe.c -L/opt/homebrew/lib -lhidapi -lusb-1.0 -o wmr_probe
 */
#include <hidapi.h>
#include <libusb.h>

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "wmr_config_key.h" /* clé XOR 1024 octets (Monado wmr_config_key.h) */

#define MS_HOLOLENS_VID 0x045e
#define HOLOLENS_SENSORS_PID 0x0659
#define LENOVO_VID 0x17ef
#define QHMD_PID 0xb801 /* Lenovo Explorer "QHMD" */

#define WMR_FEATURE_BUFFER_SIZE 497
#define NS_PER_TICK 100

static uint16_t rd16(const uint8_t **p) { uint16_t v = (*p)[0] | ((*p)[1] << 8); *p += 2; return v; }
static int16_t rd16s(const uint8_t **p) { return (int16_t)rd16(p); }
static uint32_t rd32(const uint8_t **p) { uint32_t v = (*p)[0] | ((*p)[1] << 8) | ((*p)[2] << 16) | ((uint32_t)(*p)[3] << 24); *p += 4; return v; }
static uint64_t rd64(const uint8_t **p) { uint64_t v = 0; for (int i = 0; i < 8; i++) v |= (uint64_t)(*p)[i] << (8 * i); *p += 8; return v; }

static void print_hid_devices(void)
{
    printf("=== Périphériques HID (hidapi) ===\n");
    struct hid_device_info *devs = hid_enumerate(0, 0);
    for (struct hid_device_info *d = devs; d; d = d->next) {
        printf("  VID=%04x PID=%04x usage_page=%04x usage=%04x product='%ls' serial='%ls' path=%s\n",
               d->vendor_id, d->product_id, d->usage_page, d->usage,
               d->product_string ? d->product_string : L"?",
               d->serial_number ? d->serial_number : L"?",
               d->path ? d->path : "?");
    }
    hid_free_enumeration(devs);
}

/* ---- IMU via HoloLens Sensors ---- */
static int probe_imu(void)
{
    hid_device *holo = hid_open(MS_HOLOLENS_VID, HOLOLENS_SENSORS_PID, NULL);
    if (!holo) { printf("[IMU] Impossible d'ouvrir 045e:0659\n"); return -1; }
    printf("[IMU] 045e:0659 ouvert. Activation IMU (write 0x02 0x07)...\n");

    uint8_t on[64] = {0x02, 0x07};
    int r = hid_write(holo, on, sizeof(on));
    printf("[IMU] hid_write -> %d\n", r);
    if (r <= 0) { hid_close(holo); return -1; }

    hid_set_nonblocking(holo, 1);
    int packets = 0, sensor_packets = 0;
    double last_gyro[3] = {0}, last_accel[3] = {0};
    uint64_t last_ts = 0;
    for (int iter = 0; iter < 2000 && packets < 40; iter++) { /* ~2s max */
        uint8_t buf[WMR_FEATURE_BUFFER_SIZE + 8];
        int n = hid_read_timeout(holo, buf, sizeof(buf), 100);
        if (n <= 0) continue;
        packets++;
        const uint8_t *p = buf;
        /* hidapi macOS peut préfixer l'ID de rapport ; le packet capteur a id 0x01 */
        if (buf[0] == 0x01 && n >= 345) p += 1;
        else { if (packets <= 8) printf("[IMU] paquet id=%02x size=%d\n", buf[0], n); continue; }
        sensor_packets++;
        p += 0; /* id déjà consommé */
        p += 8; /* temperature[4] */
        uint64_t gts[4];
        for (int i = 0; i < 4; i++) gts[i] = rd64(&p);
        int16_t gyro[3][32];
        for (int i = 0; i < 3; i++) for (int j = 0; j < 32; j++) gyro[i][j] = rd16s(&p);
        p += 32; /* accel_timestamp[4] */
        int32_t accel[3][4];
        for (int i = 0; i < 3; i++) for (int j = 0; j < 4; j++) { accel[i][j] = (int32_t)rd32(&p); }
        /* décodage comme Monado : moyenne des 8 échantillons du groupe 3 (dernier) */
        for (int ax = 0; ax < 3; ax++) {
            int sum = 0; for (int j = 0; j < 8; j++) sum += gyro[ax][8 * 3 + j];
            last_gyro[ax] = sum * 0.001 * 0.125;
            last_accel[ax] = accel[ax][3] * 0.001;
        }
        last_ts = gts[3];
    }
    printf("[IMU] paquets lus=%d, paquets capteurs=%d\n", packets, sensor_packets);
    if (sensor_packets > 0)
        printf("[IMU] dernier échantillon: gyro=(%.4f %.4f %.4f) accel=(%.4f %.4f %.4f) ts=%llu (x100ns)\n",
               last_gyro[0], last_gyro[1], last_gyro[2], last_accel[0], last_accel[1], last_accel[2],
               (unsigned long long)last_ts);
    hid_close(holo);
    return sensor_packets > 0 ? 0 : -1;
}

/* ---- Config JSON via canal CONTROL du HoloLens Sensors ---- */
static int config_cmd_sync(hid_device *holo, uint8_t type, uint8_t *buf, int len)
{
    uint8_t cmd[64] = {0x02, type};
    if (hid_write(holo, cmd, sizeof(cmd)) <= 0) return -1;
    for (int tries = 0; tries < 50; tries++) {
        int n = hid_read_timeout(holo, buf, len, 200);
        if (n < 1) return -1;
        if (buf[0] == 0x02 || (n > 1 && buf[1] == 0x02)) return n;
    }
    return -1;
}

static int read_config_part(hid_device *holo, uint8_t type, uint8_t *data, int len)
{
    uint8_t buf[64] = {0};
    int size = config_cmd_sync(holo, 0x0b, buf, sizeof(buf));
    if (size != 33 || (buf[0] != 0x02 && buf[1] != 0x02)) return -1;
    size = config_cmd_sync(holo, type, buf, sizeof(buf));
    if (size != 33 || (buf[0] != 0x02 && buf[1] != 0x02)) return -1;
    int off = 0;
    while (1) {
        size = config_cmd_sync(holo, 0x08, buf, sizeof(buf));
        if (size != 33) return -1;
        const uint8_t *b = (buf[0] == 0x02) ? buf : buf + 1;
        if (b[1] != 0x01 && b[1] != 0x02) return -1;
        if (b[1] != 0x01) break;
        if (off + b[2] > len) return -1;
        memcpy(data + off, b + 3, b[2]);
        off += b[2];
    }
    return off;
}

static int probe_config(void)
{
    hid_device *holo = hid_open(MS_HOLOLENS_VID, HOLOLENS_SENSORS_PID, NULL);
    if (!holo) { printf("[CFG] 045e:0659 non ouvert\n"); return -1; }
    hid_set_nonblocking(holo, 1);

    uint8_t meta[84] = {0};
    int size = read_config_part(holo, 0x06, meta, sizeof(meta));
    printf("[CFG] meta (0x06) -> %d octets\n", size);
    if (size < 2) { hid_close(holo); return -1; }
    int data_size = meta[0] | (meta[1] << 8);
    printf("[CFG] taille du datastore: %d octets\n", data_size);
    if (data_size <= 0 || data_size > 1 << 20) { hid_close(holo); return -1; }
    uint8_t *data = calloc(1, data_size + 1);
    size = read_config_part(holo, 0x04, data, data_size);
    printf("[CFG] data (0x04) -> %d octets\n", size);
    if (size < (int)(4 + 0x40 + 0x40 + 0x40) ) { free(data); hid_close(holo); return -1; }

    /* header wmr_config_header (packed) */
    const uint8_t *h = data;
    uint32_t json_start = rd32(&h), json_size = rd32(&h);
    char manufacturer[0x41] = {0}, device[0x41] = {0}, serial[0x41] = {0}, name[0x41] = {0};
    memcpy(manufacturer, h, 0x40); h += 0x40;
    memcpy(device, h, 0x40); h += 0x40;
    memcpy(serial, h, 0x40); h += 0x40;
    printf("[CFG] manufacturer='%s' device='%s' serial='%s' json_start=%u json_size=%u\n",
           manufacturer, device, serial, json_start, json_size);
    memcpy(name, h + 0x26 + 0xd5, 0x40);
    printf("[CFG] name='%s'\n", name);

    if (json_start < (uint32_t)size && json_start + json_size <= (uint32_t)size && json_size > 2) {
        uint8_t *j = data + json_start + 2;
        for (uint32_t i = 0; i < json_size - 2; i++) j[i] ^= wmr_config_key[i % sizeof(wmr_config_key)];
        j[json_size - 2] = 0;
        printf("[CFG] JSON config (%u octets) -> wmr_config.json\n", json_size - 2);
        FILE *f = fopen("wmr_config.json", "w");
        if (f) { fwrite(j, 1, json_size - 2, f); fclose(f); }
        printf("---- début JSON ----\n%.600s\n--------------------\n", (char *)j);
    }
    free(data);
    hid_close(holo);
    return 0;
}

/* ---- Caméras via USB3 Cypress 04b4:6504 ---- */
static int probe_cameras(void)
{
    libusb_context *ctx = NULL;
    if (libusb_init(&ctx) < 0) { printf("[CAM] libusb_init KO\n"); return -1; }
    libusb_set_option(ctx, LIBUSB_OPTION_LOG_LEVEL, LIBUSB_LOG_LEVEL_WARNING);
    /* Monado réclame l'interface 3 du périphérique HoloLens Sensors (045e:0659) */
    libusb_device_handle *dev = libusb_open_device_with_vid_pid(ctx, MS_HOLOLENS_VID, HOLOLENS_SENSORS_PID);
    if (!dev) { printf("[CAM] 045e:0659 non trouvé\n"); libusb_exit(ctx); return -1; }
    printf("[CAM] 045e:0659 ouvert (iface caméra = 3)\n");

    libusb_device *d = libusb_get_device(dev);
    struct libusb_config_descriptor *cfg;
    if (libusb_get_active_config_descriptor(d, &cfg) == 0) {
        for (int i = 0; i < cfg->bNumInterfaces; i++) {
            const struct libusb_interface *itf = &cfg->interface[i];
            for (int a = 0; a < itf->num_altsetting; a++) {
                const struct libusb_interface_descriptor *ad = &itf->altsetting[a];
                printf("[CAM] iface %d alt %d class=%02x subclass=%02x proto=%02x, %d endpoints:",
                       ad->bInterfaceNumber, ad->bAlternateSetting, ad->bInterfaceClass,
                       ad->bInterfaceSubClass, ad->bInterfaceProtocol, ad->bNumEndpoints);
                for (int e = 0; e < ad->bNumEndpoints; e++)
                    printf(" %02x(%s)", ad->endpoint[e].bEndpointAddress,
                           (ad->endpoint[e].bmAttributes & 0x3) == LIBUSB_TRANSFER_TYPE_BULK ? "bulk" : "other");
                printf("\n");
            }
        }
        libusb_free_config_descriptor(cfg);
    }

    int r = libusb_claim_interface(dev, 3);
    printf("[CAM] claim interface 3 -> %d (%s)\n", r, libusb_error_name(r));
    if (r < 0) { libusb_close(dev); libusb_exit(ctx); return -1; }

    /* OFF -> clear halt -> ON (réinit propre de la caméra) */
    int transferred = 0;
    struct __attribute__((packed)) { uint32_t magic, len, cmd; } off0 = {0x2B6F6C44, 12, 0x82};
    libusb_bulk_transfer(dev, 0x05, (uint8_t *)&off0, sizeof(off0), &transferred, 1000);
    libusb_clear_halt(dev, 0x85);
    libusb_clear_halt(dev, 0x05);
    usleep(100000);
    struct __attribute__((packed)) { uint32_t magic, len, cmd; } on_cmd = {
        .magic = 0x2B6F6C44, /* "Dlo+" little-endian */
        .len = sizeof(on_cmd),
        .cmd = 0x81, /* WMR_CAMERA_CMD_ON */
    };
    r = libusb_bulk_transfer(dev, 0x05, (uint8_t *)&on_cmd, sizeof(on_cmd), &transferred, 1000);
    printf("[CAM] CMD_ON bulk OUT -> %d (%s), transferred=%d\n", r, libusb_error_name(r), transferred);

    /* lecture de quelques frames sur EP 0x85 IN */
    size_t xfer_size = 700000;
    uint8_t *buf = malloc(xfer_size);
    int frames = 0;
    for (int i = 0; i < 5 && frames < 3; i++) {
        int actual = 0;
        r = libusb_bulk_transfer(dev, 0x85, buf, xfer_size, &actual, 3000);
        if (r == 0 || r == LIBUSB_ERROR_TIMEOUT) {
            if (actual > 32) {
                frames++;
                uint32_t magic; memcpy(&magic, buf, 4);
                uint64_t ts; memcpy(&ts, buf + 4, 8);
                printf("[CAM] frame %d: %d octets, magic='%c%c%c%c' ts=%llu\n", frames, actual,
                       buf[0], buf[1], buf[2], buf[3], (unsigned long long)ts);
                if (frames == 1) {
                    FILE *f = fopen("wmr_cam_frame0.raw", "wb");
                    if (f) { fwrite(buf, 1, actual, f); fclose(f); }
                    printf("[CAM] frame complète (%d octets) -> wmr_cam_frame0.raw\n", actual);
                }
            } else if (r == 0) printf("[CAM] transfert court: %d octets\n", actual);
        } else {
            printf("[CAM] bulk IN -> %d (%s)\n", r, libusb_error_name(r));
            break;
        }
    }
    printf("[CAM] frames reçues: %d\n", frames);

    /* CMD_OFF */
    struct __attribute__((packed)) { uint32_t magic, len, cmd; } off_cmd = {
        .magic = 0x2B6F6C44, .len = sizeof(off_cmd), .cmd = 0x82,
    };
    r = libusb_bulk_transfer(dev, 0x05, (uint8_t *)&off_cmd, sizeof(off_cmd), &transferred, 1000);
    printf("[CAM] CMD_OFF -> %d (%s)\n", r, libusb_error_name(r));

    free(buf);
    libusb_release_interface(dev, 3);
    libusb_close(dev);
    libusb_exit(ctx);
    return frames > 0 ? 0 : -1;
}

/* ---- Périphérique compagnon QHMD ---- */
static void probe_qhmd(void)
{
    hid_device *q = hid_open(LENOVO_VID, QHMD_PID, NULL);
    if (!q) { printf("[QHMD] 17ef:b841 non ouvert\n"); return; }
    struct hid_device_info *info = hid_get_device_info(q);
    printf("[QHMD] ouvert: product='%ls' serial='%ls'\n",
           info->product_string ? info->product_string : L"?",
           info->serial_number ? info->serial_number : L"?");
    free(info); /* alloué par hidapi (malloc) */
    /* essaie quelques feature reports connus (activation générique WMR) */
    for (uint8_t rid = 1; rid <= 0x20; rid += 0x0f) {
        uint8_t buf[64] = {rid};
        int r = hid_get_feature_report(q, buf, sizeof(buf));
        if (r > 0) printf("[QHMD] feature report 0x%02x -> %d octets: %02x %02x %02x %02x\n", rid, r,
                          buf[0], buf[1], buf[2], buf[3]);
    }
    hid_close(q);
}

int main(int argc, char **argv)
{
    const char *what = argc > 1 ? argv[1] : "all";
    hid_init();
    print_hid_devices();
    if (!strcmp(what, "all") || !strcmp(what, "imu"))    probe_imu();
    if (!strcmp(what, "all") || !strcmp(what, "config")) probe_config();
    if (!strcmp(what, "all") || !strcmp(what, "qhmd"))   probe_qhmd();
    if (!strcmp(what, "all") || !strcmp(what, "cam"))    probe_cameras();
    hid_exit();
    return 0;
}
