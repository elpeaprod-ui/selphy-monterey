/* selphy-raster: makes the borderless Postcard raster of the Canon SELPHY CP1500 (1248 x 1872 dots)
 * from a JPEG or PNG, colour-corrected with the colour core of mik12358/selphyC1500print (MIT).
 * Layout constants follow its BorderlessRaster.swift and PrintRaster.swift.
 *
 * usage: selphy-raster view  photo profile|- screen.jpg proof.jpg intent correct
 *        selphy-raster print photo profile|- out.jpg fill|fit posx posy quarterturns margin intent correct
 * posx, posy (0..1) choose the crop in the picture as seen upright; margin is in dots (300 dpi).
 */
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define STB_IMAGE_IMPLEMENTATION
#define STBI_ONLY_JPEG
#define STBI_ONLY_PNG
#include "stb_image.h"
#define STB_IMAGE_WRITE_IMPLEMENTATION
#include "stb_image_write.h"

#include "lcms2.h"
#include "selphy_color_core.h"

enum { RASTER_W = 1248, RASTER_H = 1872, PAPER_W = 1181, PAPER_H = 1748, LEFT = 29, TOP = 54 };

static void die(const char *message) { fprintf(stderr, "%s\n", message); exit(1); }
static void *need(size_t size) { void *p = malloc(size ? size : 1); if (!p) die("Memoire insuffisante."); return p; }

static uint8_t *read_file(const char *path, size_t *size) {
    FILE *f = fopen(path, "rb");
    if (!f) die("Impossible d'ouvrir le fichier.");
    fseek(f, 0, SEEK_END);
    long length = ftell(f);
    if (length <= 0 || length > 500L * 1000 * 1000) die("Fichier vide ou trop gros.");
    rewind(f);
    uint8_t *data = need((size_t)length);
    if (fread(data, 1, (size_t)length, f) != (size_t)length) die("Lecture incomplete.");
    fclose(f);
    *size = (size_t)length;
    return data;
}

static uint32_t be32(const uint8_t *p) { return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3]; }

/* Orientation (1..8) from a TIFF/EXIF block; 1 when absent. */
static int tiff_orientation(const uint8_t *t, size_t n) {
    if (n < 14) return 1;
    int le = t[0] == 'I';
#define U16(o) (le ? (unsigned)(t[o] | t[(o) + 1] << 8) : (unsigned)(t[o] << 8 | t[(o) + 1]))
#define U32(o) (le ? (uint32_t)(U16(o) | (uint32_t)U16((o) + 2) << 16) : (uint32_t)((uint32_t)U16(o) << 16 | U16((o) + 2)))
    size_t ifd = U32(4);
    if (ifd + 2 > n) return 1;
    unsigned count = U16(ifd);
    for (unsigned i = 0; i < count; i++) {
        size_t e = ifd + 2 + 12 * (size_t)i;
        if (e + 12 > n) break;
        if (U16(e) == 0x0112) { unsigned v = U16(e + 8); return v >= 1 && v <= 8 ? (int)v : 1; }
    }
    return 1;
#undef U16
#undef U32
}

/* The embedded ICC profile (malloc'd, or NULL) and the EXIF orientation of a JPEG or PNG. */
static uint8_t *metadata(const uint8_t *d, size_t n, size_t *icc_size, int *orientation) {
    uint8_t *icc = NULL;
    *icc_size = 0;
    *orientation = 1;
    if (n > 4 && d[0] == 0xFF && d[1] == 0xD8) {
        const uint8_t *part[256] = {0};
        size_t part_size[256] = {0}, i = 2;
        while (i + 4 <= n && d[i] == 0xFF) {
            int marker = d[i + 1];
            if (marker == 0xFF) { i++; continue; }
            if (marker == 0xDA) break;
            size_t length = (size_t)d[i + 2] << 8 | d[i + 3];
            if (length < 2 || i + 2 + length > n) break;
            const uint8_t *body = d + i + 4;
            size_t body_size = length - 2;
            if (marker == 0xE1 && body_size > 6 && !memcmp(body, "Exif\0\0", 6))
                *orientation = tiff_orientation(body + 6, body_size - 6);
            if (marker == 0xE2 && body_size > 14 && !memcmp(body, "ICC_PROFILE\0", 12)) {
                part[body[12]] = body + 14;
                part_size[body[12]] = body_size - 14;
            }
            i += 2 + length;
        }
        size_t total = 0;
        for (int k = 1; k < 256 && part[k]; k++) total += part_size[k];
        if (total) {
            icc = need(total);
            for (int k = 1; k < 256 && part[k]; k++) { memcpy(icc + *icc_size, part[k], part_size[k]); *icc_size += part_size[k]; }
        }
    } else if (n > 8 && !memcmp(d, "\x89PNG\r\n\x1a\n", 8)) {
        for (size_t i = 8; i + 12 <= n;) {
            size_t length = be32(d + i);
            if (length > n - i - 12) break;
            const uint8_t *type = d + i + 4, *body = d + i + 8;
            if (!memcmp(type, "eXIf", 4)) *orientation = tiff_orientation(body, length);
            if (!memcmp(type, "iCCP", 4) && !icc) {
                size_t name = 0;
                while (name < length && body[name]) name++;
                if (name + 2 < length) {
                    int out = 0;
                    char *plain = stbi_zlib_decode_malloc((const char *)body + name + 2, (int)(length - name - 2), &out);
                    if (plain && out > 0) { icc = (uint8_t *)plain; *icc_size = (size_t)out; }
                }
            }
            i += 12 + length;
        }
    }
    return icc;
}

/* Where pixel (x, y) of the upright picture comes from in the stored one, per EXIF orientation. */
static size_t stored_index(int o, int x, int y, int w, int h) {
    int sx = x, sy = y;
    switch (o) {
        case 2: sx = w - 1 - x; break;
        case 3: sx = w - 1 - x; sy = h - 1 - y; break;
        case 4: sy = h - 1 - y; break;
        case 5: sx = y; sy = x; break;
        case 6: sx = y; sy = h - 1 - x; break;
        case 7: sx = w - 1 - y; sy = h - 1 - x; break;
        case 8: sx = w - 1 - y; sy = x; break;
    }
    return ((size_t)sy * (size_t)w + (size_t)sx) * 3;
}

static uint8_t *upright(const uint8_t *rgb, int w, int h, int o, int *out_w, int *out_h) {
    *out_w = o >= 5 ? h : w;
    *out_h = o >= 5 ? w : h;
    uint8_t *out = need((size_t)w * h * 3);
    for (int y = 0; y < *out_h; y++)
        for (int x = 0; x < *out_w; x++)
            memcpy(out + ((size_t)y * *out_w + x) * 3, rgb + stored_index(o, x, y, w, h), 3);
    return out;
}

/* A quarter turn counter-clockwise: the top of the picture goes to the left edge. */
static uint8_t *turned(const uint8_t *rgb, int w, int h) {
    uint8_t *out = need((size_t)w * h * 3);
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++)
            memcpy(out + ((size_t)(w - 1 - x) * h + y) * 3, rgb + ((size_t)y * w + x) * 3, 3);
    return out;
}

static float linear_of(int v) { float c = v / 255.0f; return c <= 0.04045f ? c / 12.92f : powf((c + 0.055f) / 1.055f, 2.4f); }
static uint8_t srgb_of(float l) {
    float c = l < 0 ? 0 : l > 1 ? 1 : l;
    c = c <= 0.0031308f ? c * 12.92f : 1.055f * powf(c, 1 / 2.4f) - 0.055f;
    return (uint8_t)lroundf(c * 255);
}

static double lanczos(double x) {
    if (x == 0) return 1;
    if (x <= -3 || x >= 3) return 0;
    double p = 3.14159265358979323846 * x;
    return 3 * sin(p) * sin(p / 3) / (p * p);
}

/* One-dimensional Lanczos-3 pass over `lines` lines of float RGB. */
static void pass(const float *in, float *out, int from, int to, int lines, size_t in_step, size_t in_line, size_t out_step, size_t out_line) {
    double ratio = (double)from / to, support = ratio > 1 ? ratio : 1;
    int taps = (int)ceil(3 * support) * 2 + 2;
    float *weight = need(sizeof(float) * taps);
    for (int i = 0; i < to; i++) {
        double centre = (i + 0.5) * ratio - 0.5, sum = 0;
        int first = (int)floor(centre - 3 * support) + 1, count = 0;
        for (int s = first; s <= centre + 3 * support && count < taps; s++, count++) {
            weight[count] = (float)lanczos((s - centre) / support);
            sum += weight[count];
        }
        for (int line = 0; line < lines; line++) {
            float acc[3] = {0, 0, 0};
            for (int k = 0; k < count; k++) {
                int s = first + k;
                s = s < 0 ? 0 : s >= from ? from - 1 : s;
                const float *p = in + (size_t)line * in_line + (size_t)s * in_step;
                for (int c = 0; c < 3; c++) acc[c] += weight[k] * p[c];
            }
            float *q = out + (size_t)line * out_line + (size_t)i * out_step;
            for (int c = 0; c < 3; c++) q[c] = (float)(acc[c] / sum);
        }
    }
    free(weight);
}

static uint8_t *resampled(const uint8_t *rgb, int w, int h, int nw, int nh) {
    uint8_t *out = need((size_t)nw * nh * 3);
    if (w == nw && h == nh) { memcpy(out, rgb, (size_t)w * h * 3); return out; }
    float table[256];
    for (int v = 0; v < 256; v++) table[v] = linear_of(v);
    float *src = need(sizeof(float) * 3 * (size_t)w * h), *mid = need(sizeof(float) * 3 * (size_t)nw * h),
          *dst = need(sizeof(float) * 3 * (size_t)nw * nh);
    for (size_t i = 0; i < (size_t)w * h * 3; i++) src[i] = table[rgb[i]];
    pass(src, mid, w, nw, h, 3, 3 * (size_t)w, 3, 3 * (size_t)nw);
    pass(mid, dst, h, nh, nw, 3 * (size_t)nw, 3, 3 * (size_t)nw, 3);
    for (size_t i = 0; i < (size_t)nw * nh * 3; i++) out[i] = srgb_of(dst[i]);
    free(src); free(mid); free(dst);
    return out;
}

/* The print raster. The picture is seen upright; a landscape one is turned to lie on the portrait paper. */
static uint8_t *sheet(const uint8_t *rgb, int w, int h, int fill, double posx, double posy, int margin) {
    int turn = w > h;
    uint8_t *source = NULL;
    if (turn) {
        source = turned(rgb, w, h); rgb = source;
        int t = w; w = h; h = t;
        double x = posx; posx = posy; posy = 1 - x;
    }
    int aw = PAPER_W - 2 * margin, ah = PAPER_H - 2 * margin;
    double sx = (double)aw / w, sy = (double)ah / h, scale = fill ? (sx > sy ? sx : sy) : (sx < sy ? sx : sy);
    int pw = (int)lround(w * scale), ph = (int)lround(h * scale);
    if (fill) { if (pw < aw) pw = aw; if (ph < ah) ph = ah; }
    else { if (pw > aw) pw = aw; if (ph > ah) ph = ah; if (pw < 1) pw = 1; if (ph < 1) ph = 1; }
    if ((double)pw * ph > 60e6) die("Photo aux proportions trop extremes : recadre-la d'abord.");
    int px = margin + (int)lround((aw - pw) * posx), py = margin + (int)lround((ah - ph) * posy);
    uint8_t *placed = resampled(rgb, w, h, pw, ph), *out = need((size_t)RASTER_W * RASTER_H * 3);
    memset(out, 255, (size_t)RASTER_W * RASTER_H * 3);
    /* With a white margin the picture stays inside it; without, it may run on past the paper. */
    int cx0 = margin ? LEFT + margin : 0, cx1 = margin ? LEFT + margin + aw : RASTER_W;
    int cy0 = margin ? TOP + margin : 0, cy1 = margin ? TOP + margin + ah : RASTER_H;
    int x0 = RASTER_W, x1 = 0, y0 = RASTER_H, y1 = 0;
    for (int y = 0; y < ph; y++) {
        int ty = y + py + TOP;
        if (ty < cy0 || ty >= cy1) continue;
        if (ty < y0) y0 = ty;
        if (ty + 1 > y1) y1 = ty + 1;
        for (int x = 0; x < pw; x++) {
            int tx = x + px + LEFT;
            if (tx < cx0 || tx >= cx1) continue;
            if (tx < x0) x0 = tx;
            if (tx + 1 > x1) x1 = tx + 1;
            memcpy(out + ((size_t)ty * RASTER_W + tx) * 3, placed + ((size_t)y * pw + x) * 3, 3);
        }
    }
    if (!margin && x1 > x0 && y1 > y0) {
        /* Where the picture reaches an edge of the paper, its last dots go on to the edge of the raster. */
        for (int y = y0; y < y1; y++) {
            uint8_t *row = out + (size_t)y * RASTER_W * 3;
            if (px <= 0) for (int x = 0; x < x0; x++) memcpy(row + x * 3, row + x0 * 3, 3);
            if (px + pw >= PAPER_W) for (int x = x1; x < RASTER_W; x++) memcpy(row + x * 3, row + (x1 - 1) * 3, 3);
        }
        size_t line = (size_t)RASTER_W * 3;
        if (py <= 0) for (int y = 0; y < y0; y++) memcpy(out + y * line, out + y0 * line, line);
        if (py + ph >= PAPER_H) for (int y = y1; y < RASTER_H; y++) memcpy(out + y * line, out + (y1 - 1) * line, line);
    }
    free(placed);
    free(source);
    return out;
}

struct buffer { uint8_t *data; size_t size, room; };
static void append(void *context, void *data, int size) {
    struct buffer *b = context;
    if (b->size + size > b->room) {
        b->room = (b->size + size) * 2;
        b->data = realloc(b->data, b->room);
        if (!b->data) die("Memoire insuffisante.");
    }
    memcpy(b->data + b->size, data, size);
    b->size += size;
}

/* Baseline JPEG, 300 dpi, no profile; 4:4:4 above quality 90. */
static void save_jpeg(const char *path, const uint8_t *rgb, int w, int h, int quality) {
    struct buffer b = {0};
    if (!stbi_write_jpg_to_func(append, &b, w, h, 3, rgb, quality) || b.size < 20 || memcmp(b.data + 6, "JFIF", 4))
        die("Ecriture du JPEG impossible.");
    static const uint8_t dpi300[5] = {1, 0x01, 0x2C, 0x01, 0x2C};
    memcpy(b.data + 13, dpi300, 5);
    FILE *f = fopen(path, "wb");
    if (!f || fwrite(b.data, 1, b.size, f) != b.size || fclose(f)) die("Ecriture du fichier impossible.");
    free(b.data);
}

struct photo { uint16_t *rgb; int w, h, orientation; uint8_t *icc; size_t icc_size; };

static struct photo load(const char *path) {
    struct photo p = {0};
    size_t size;
    uint8_t *file = read_file(path, &size);
    p.icc = metadata(file, size, &p.icc_size, &p.orientation);
    int channels;
    if (!stbi_info_from_memory(file, (int)size, &p.w, &p.h, &channels)) die("Image illisible (JPEG ou PNG attendu).");
    if ((double)p.w * p.h > 60e6) die("Photo trop grande (60 megapixels maximum).");
    uint16_t *in = stbi_load_16_from_memory(file, (int)size, &p.w, &p.h, &channels, 4);
    if (!in) die("Image illisible (JPEG ou PNG attendu).");
    size_t count = (size_t)p.w * p.h;
    p.rgb = need(count * 6);
    for (size_t i = 0; i < count; i++) {
        uint32_t a = in[i * 4 + 3];
        for (int c = 0; c < 3; c++) p.rgb[i * 3 + c] = (uint16_t)(((uint64_t)in[i * 4 + c] * a + 65535ull * (65535 - a) + 32767) / 65535);
    }
    stbi_image_free(in);
    free(file);
    return p;
}

/* The photo's own colours as 8-bit sRGB. A profile that is not RGB is ignored. */
static uint8_t *to_srgb(struct photo *p, size_t count) {
    uint8_t *out = need(count * 3);
    cmsHPROFILE source = p->icc ? cmsOpenProfileFromMem(p->icc, (cmsUInt32Number)p->icc_size) : NULL;
    if (source && cmsGetColorSpace(source) != cmsSigRgbData) { cmsCloseProfile(source); source = NULL; }
    if (!source) { free(p->icc); p->icc = NULL; p->icc_size = 0; source = cmsCreate_sRGBProfile(); }
    cmsHPROFILE screen = cmsCreate_sRGBProfile();
    cmsHTRANSFORM t = cmsCreateTransform(source, TYPE_RGB_16, screen, TYPE_RGB_8, INTENT_RELATIVE_COLORIMETRIC, 0);
    if (t) cmsDoTransform(t, p->rgb, out, (cmsUInt32Number)count);
    else for (size_t i = 0; i < count * 3; i++) out[i] = (uint8_t)(p->rgb[i] >> 8);
    return out;
}

/* The values to send to the printer: corrected through its profile, or the plain sRGB ones. */
static uint8_t *device_values(struct photo *p, size_t count, const uint8_t *printer, size_t printer_size, int intent, int correct) {
    if (!correct) return to_srgb(p, count);
    selphy_options options = {(selphy_intent)intent, 0, 0};
    selphy_transform *transform = NULL;
    selphy_status status = selphy_transform_create(p->icc, p->icc_size, printer, printer_size, &options, &transform);
    if (status == SELPHY_ERR_SOURCE_PROFILE || status == SELPHY_ERR_SOURCE_UNSUPPORTED)
        status = selphy_transform_create(NULL, 0, printer, printer_size, &options, &transform);
    if (status != SELPHY_OK) die("Profil ICC inutilisable : verifie que c'est bien celui de la CP1500.");
    uint16_t *out = need(count * 6);
    uint8_t *eight = need(count * 3);
    selphy_transform_apply_rgb16(transform, p->rgb, out, count);
    for (size_t i = 0; i < count * 3; i++) eight[i] = (uint8_t)(((uint32_t)out[i] * 255 + 32767) / 65535);
    free(out);
    selphy_transform_free(transform);
    return eight;
}

/* Box reduction by a whole factor, so that the screen pictures are made quickly. */
static void shrink(struct photo *p, int longest) {
    int big = p->w > p->h ? p->w : p->h, f = (big + longest - 1) / longest;
    if (f <= 1 || p->w < f || p->h < f) return;
    int w = p->w / f, h = p->h / f;
    uint16_t *out = need((size_t)w * h * 6);
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++)
            for (int c = 0; c < 3; c++) {
                uint64_t sum = 0;
                for (int j = 0; j < f; j++)
                    for (int i = 0; i < f; i++) sum += p->rgb[(((size_t)(y * f + j)) * p->w + x * f + i) * 3 + c];
                out[((size_t)y * w + x) * 3 + c] = (uint16_t)(sum / ((uint64_t)f * f));
            }
    free(p->rgb);
    p->rgb = out; p->w = w; p->h = h;
}

static double unit(const char *text) { double v = atof(text); return v < 0 ? 0 : v > 1 ? 1 : v; }

int main(int argc, char **argv) {
    int view = argc == 8 && !strcmp(argv[1], "view");
    int print = argc == 12 && !strcmp(argv[1], "print");
    if (!view && !print) die("usage: selphy-raster view|print ...");
    int correct = atoi(argv[argc - 1]) != 0, intent = atoi(argv[argc - 2]);
    if (intent < 0 || intent > 2) intent = 0;
    uint8_t *printer = NULL;
    size_t printer_size = 0;
    if (strcmp(argv[3], "-")) printer = read_file(argv[3], &printer_size);
    else correct = 0;
    struct photo p = load(argv[2]);

    if (view) {
        int full_w = p.orientation >= 5 ? p.h : p.w, full_h = p.orientation >= 5 ? p.w : p.h;
        shrink(&p, 1400);
        size_t count = (size_t)p.w * p.h;
        uint8_t *screen = to_srgb(&p, count);
        int w, h;
        uint8_t *up = upright(screen, p.w, p.h, p.orientation, &w, &h);
        save_jpeg(argv[4], up, w, h, 90);
        if (printer) {
            uint8_t *device = device_values(&p, count, printer, printer_size, intent, correct);
            selphy_preview_options options = {0, 1};
            selphy_preview *proof = NULL;
            if (selphy_preview_create(printer, printer_size, NULL, 0, &options, &proof) != SELPHY_OK)
                die("Profil ICC inutilisable : verifie que c'est bien celui de la CP1500.");
            uint8_t *seen = need(count * 3);
            selphy_preview_apply_rgb8(proof, device, seen, count, NULL);
            uint8_t *up_seen = upright(seen, p.w, p.h, p.orientation, &w, &h);
            save_jpeg(argv[5], up_seen, w, h, 90);
        }
        printf("%d %d\n", full_w, full_h);
        return 0;
    }

    int fill = !strcmp(argv[5], "fill"), turns = atoi(argv[8]) & 3, margin = atoi(argv[9]);
    if (margin < 0 || margin > 200) margin = 0;
    size_t count = (size_t)p.w * p.h;
    uint8_t *device = device_values(&p, count, printer, printer_size, intent, correct);
    free(p.rgb);
    int w, h;
    uint8_t *up = upright(device, p.w, p.h, p.orientation, &w, &h);
    free(device);
    for (int i = 0; i < turns; i++) {
        uint8_t *next = upright(up, w, h, 6, &w, &h); /* orientation 6 is a quarter turn clockwise */
        free(up);
        up = next;
    }
    uint8_t *raster = sheet(up, w, h, fill, unit(argv[6]), unit(argv[7]), margin);
    save_jpeg(argv[4], raster, RASTER_W, RASTER_H, 100);
    return 0;
}
