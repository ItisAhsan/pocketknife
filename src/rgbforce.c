// rgbforce — force RGB pixel encoding on macOS (Apple Silicon) by injecting a
// patched EDID into the Display CoProcessor at runtime.
//
// Fixes the pink/magenta tint that appears when macOS negotiates YCbCr over
// HDMI and the monitor decodes it as RGB.
//
// SPDX-License-Identifier: MIT

#include <ApplicationServices/ApplicationServices.h>
#include <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define VERSION    "0.1.0"
#define MAX_RULES  32
#define MAX_DISP   16

typedef CFTypeRef IOAVServiceRef;
typedef IOAVServiceRef (*CreateFn)(CFAllocatorRef, io_service_t);
typedef IOReturn (*CopyEDIDFn)(IOAVServiceRef, CFDataRef *);
typedef IOReturn (*SetVirtFn)(IOAVServiceRef, uint32_t, CFDataRef);
typedef void     (*DetectFn)(void);

static CreateFn   av_create;
static CopyEDIDFn av_copy_edid;
static SetVirtFn  av_set_virtual;
static DetectFn   sls_detect;

struct rule { unsigned vendor, product; char serial[16]; };
struct disp {
    IOAVServiceRef av;
    io_service_t   svc;
    uint8_t        edid[256];
    long           len;
    unsigned       vendor, product;
    char           serial[16], name[16], location[32];
};

static struct rule g_rules[MAX_RULES];
static int    g_nrules = 0;
static int    g_quiet = 0;
static double g_suppress_until = 0.0;

static double now_s(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec / 1e9;
}

/* ---------- private symbols ---------- */

static int load_symbols(void) {
    void *iok = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
    void *sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
    if (!iok) { fprintf(stderr, "rgbforce: cannot open IOKit\n"); return 0; }
    av_create      = (CreateFn)  dlsym(iok, "IOAVServiceCreateWithService");
    av_copy_edid   = (CopyEDIDFn)dlsym(iok, "IOAVServiceCopyEDID");
    av_set_virtual = (SetVirtFn) dlsym(iok, "IOAVServiceSetVirtualEDIDMode");
    sls_detect     = sky ? (DetectFn)dlsym(sky, "SLSDetectDisplays") : NULL;
    if (!av_create || !av_copy_edid || !av_set_virtual) {
        fprintf(stderr, "rgbforce: required private symbols missing — unsupported macOS version\n");
        return 0;
    }
    return 1;
}

/* ---------- EDID helpers ---------- */

static void edid_fix_checksum(uint8_t *block) {
    unsigned s = 0;
    for (int i = 0; i < 127; i++) s += block[i];
    block[127] = (uint8_t)((256 - (s % 256)) % 256);
}

// Pull an ASCII descriptor (0xFF = serial, 0xFC = model name) out of the base block.
static void edid_descriptor(const uint8_t *e, uint8_t tag, char *out, size_t n) {
    out[0] = '\0';
    for (int off = 54; off <= 108; off += 18) {
        if (e[off] || e[off+1] || e[off+2] || e[off+3] != tag) continue;
        size_t k = 0;
        for (int i = 5; i < 18 && k < n - 1; i++) {
            if (e[off+i] == 0x0A) break;
            out[k++] = (char)e[off+i];
        }
        while (k && out[k-1] == ' ') k--;   // trim trailing pad
        out[k] = '\0';
        return;
    }
}

static int edid_encoding(const uint8_t *e) { return (e[24] >> 3) & 0x03; }

static const char *encoding_name(int enc) {
    static const char *n[] = { "RGB 4:4:4 only",
                               "RGB + YCbCr 4:4:4",
                               "RGB + YCbCr 4:2:2",
                               "RGB + YCbCr 4:4:4 + 4:2:2" };
    return n[enc & 3];
}

// Clear every YCbCr capability bit, then repair both checksums.
static void edid_strip_ycbcr(uint8_t *e, long len) {
    e[24] &= (uint8_t)~0x18;                       // base: colour encoding -> RGB only
    if (len >= 132 && e[128] == 0x02) e[131] &= (uint8_t)~0x30;  // CTA: drop 4:4:4 and 4:2:2
    edid_fix_checksum(e);
    if (len >= 256) edid_fix_checksum(e + 128);
}

/* ---------- display discovery ---------- */

static int scan_displays(struct disp *out, int max) {
    io_iterator_t it;
    if (IOServiceGetMatchingServices(kIOMainPortDefault,
            IOServiceMatching("DCPAVServiceProxy"), &it) != KERN_SUCCESS)
        return 0;

    int n = 0;
    io_service_t svc;
    while ((svc = IOIteratorNext(it)) && n < max) {
        char loc[32] = "Unknown";
        CFStringRef l = IORegistryEntrySearchCFProperty(svc, kIOServicePlane,
                            CFSTR("Location"), kCFAllocatorDefault, kIORegistryIterateRecursively);
        if (l) { CFStringGetCString(l, loc, sizeof loc, kCFStringEncodingUTF8); CFRelease(l); }

        if (!strcmp(loc, "Embedded")) { IOObjectRelease(svc); continue; }  // never touch built-in

        IOAVServiceRef av = av_create(kCFAllocatorDefault, svc);
        if (!av) { IOObjectRelease(svc); continue; }

        CFDataRef edid = NULL;
        if (av_copy_edid(av, &edid) != kIOReturnSuccess || !edid) {
            CFRelease(av); IOObjectRelease(svc); continue;
        }

        struct disp *d = &out[n];
        memset(d, 0, sizeof *d);
        d->len = CFDataGetLength(edid);
        if (d->len > (long)sizeof d->edid) d->len = sizeof d->edid;
        memcpy(d->edid, CFDataGetBytePtr(edid), d->len);
        CFRelease(edid);

        d->av = av; d->svc = svc;
        d->vendor  = (unsigned)((d->edid[8] << 8) | d->edid[9]);
        d->product = (unsigned)(d->edid[10] | (d->edid[11] << 8));
        edid_descriptor(d->edid, 0xFF, d->serial, sizeof d->serial);
        edid_descriptor(d->edid, 0xFC, d->name,   sizeof d->name);
        if (!d->name[0]) snprintf(d->name, sizeof d->name, "Display");
        snprintf(d->location, sizeof d->location, "%s", loc);
        n++;
    }
    IOObjectRelease(it);
    return n;
}

static void free_displays(struct disp *d, int n) {
    for (int i = 0; i < n; i++) { if (d[i].av) CFRelease(d[i].av); IOObjectRelease(d[i].svc); }
}

/* ---------- config ---------- */

static const char *config_path(void) {
    static char p[512];
    const char *home = getenv("HOME");
    snprintf(p, sizeof p, "%s/.config/rgbforce/displays.conf", home ? home : ".");
    return p;
}

// Format, one rule per line:   vendor:product:serial     ("*" serial = any unit)
static int load_config(void) {
    FILE *f = fopen(config_path(), "r");
    if (!f) return 0;
    char line[256];
    while (fgets(line, sizeof line, f) && g_nrules < MAX_RULES) {
        char *h = strchr(line, '#'); if (h) *h = '\0';
        unsigned v, p; char s[16];
        if (sscanf(line, " %u : %u : %15s", &v, &p, s) == 3) {
            g_rules[g_nrules].vendor = v;
            g_rules[g_nrules].product = p;
            snprintf(g_rules[g_nrules].serial, sizeof g_rules[g_nrules].serial, "%s", s);
            g_nrules++;
        }
    }
    fclose(f);
    return g_nrules;
}

static int matches_rule(const struct disp *d) {
    for (int i = 0; i < g_nrules; i++) {
        if (g_rules[i].vendor != d->vendor || g_rules[i].product != d->product) continue;
        if (!strcmp(g_rules[i].serial, "*") || !strcmp(g_rules[i].serial, d->serial)) return 1;
    }
    return 0;
}

/* ---------- actions ---------- */

static int apply_to(struct disp *d) {
    if (edid_encoding(d->edid) == 0) {
        if (!g_quiet) printf("  %s: already RGB-only, nothing to do\n", d->name);
        return 1;
    }
    uint8_t patched[256];
    memcpy(patched, d->edid, d->len);
    edid_strip_ycbcr(patched, d->len);

    CFDataRef data = CFDataCreate(kCFAllocatorDefault, patched, d->len);
    IOReturn r = av_set_virtual(d->av, 1, data);
    CFRelease(data);

    if (r != kIOReturnSuccess) {
        fprintf(stderr, "  %s: injection failed (0x%x)\n", d->name, r);
        return 0;
    }
    if (!g_quiet) printf("  %s [%u:%u:%s]: RGB forced\n", d->name, d->vendor, d->product, d->serial);
    return 1;
}

static int cmd_apply(int all) {
    struct disp d[MAX_DISP];
    int n = scan_displays(d, MAX_DISP), done = 0;
    if (!n) { printf("No external displays found.\n"); return 1; }

    if (!all && !g_nrules) {
        fprintf(stderr, "No config at %s and --all not given.\n"
                        "Run 'rgbforce list' to see displays, then add a rule.\n", config_path());
        free_displays(d, n);
        return 1;
    }
    for (int i = 0; i < n; i++)
        if (all || matches_rule(&d[i])) done += apply_to(&d[i]);

    if (done && sls_detect) {
        g_suppress_until = now_s() + 5.0;     // ignore the reconfig storm we are about to cause
        sls_detect();
    }
    if (!done && !g_quiet) printf("No display matched a rule.\n");
    free_displays(d, n);
    return done ? 0 : 1;
}

static int cmd_reset(void) {
    struct disp d[MAX_DISP];
    int n = scan_displays(d, MAX_DISP);
    for (int i = 0; i < n; i++) {
        IOReturn r = av_set_virtual(d[i].av, 0, NULL);
        printf("  %s: override cleared%s\n", d[i].name, r == kIOReturnSuccess ? "" : " (failed)");
    }
    if (n && sls_detect) { g_suppress_until = now_s() + 5.0; sls_detect(); }
    free_displays(d, n);
    return 0;
}

static int cmd_list(void) {
    struct disp d[MAX_DISP];
    int n = scan_displays(d, MAX_DISP);
    if (!n) { printf("No external displays found.\n"); return 1; }
    load_config();
    printf("%-18s %-8s %-8s %-14s %-26s %s\n",
           "NAME", "VENDOR", "PRODUCT", "SERIAL", "ADVERTISES", "RULE");
    for (int i = 0; i < n; i++)
        printf("%-18s %-8u %-8u %-14s %-26s %s\n",
               d[i].name, d[i].vendor, d[i].product,
               d[i].serial[0] ? d[i].serial : "-",
               encoding_name(edid_encoding(d[i].edid)),
               matches_rule(&d[i]) ? "yes" : "no");
    printf("\nconfig: %s\n", config_path());
    printf("add a rule as:  vendor:product:serial\n");
    free_displays(d, n);
    return 0;
}

/* ---------- watch mode ---------- */

static void reapply_timer(CFRunLoopTimerRef t, void *info) {
    (void)t; (void)info;
    printf("[rgbforce] display change — reapplying\n");
    fflush(stdout);
    cmd_apply(0);
}

static void on_reconfig(CGDirectDisplayID id, CGDisplayChangeSummaryFlags flags, void *ctx) {
    (void)id; (void)ctx;
    if (!(flags & (kCGDisplayAddFlag | kCGDisplaySetModeFlag | kCGDisplayDesktopShapeChangedFlag)))
        return;
    if (now_s() < g_suppress_until) return;      // our own re-detect, ignore
    CFRunLoopTimerRef t = CFRunLoopTimerCreate(kCFAllocatorDefault,
        CFAbsoluteTimeGetCurrent() + 1.5, 0, 0, 0, reapply_timer, NULL);
    CFRunLoopAddTimer(CFRunLoopGetCurrent(), t, kCFRunLoopCommonModes);
    CFRelease(t);
}

static int cmd_watch(void) {
    if (!load_config()) {
        fprintf(stderr, "watch: no rules in %s — refusing to run.\n", config_path());
        return 1;
    }
    printf("[rgbforce] watching, %d rule(s)\n", g_nrules);
    cmd_apply(0);
    CGDisplayRegisterReconfigurationCallback(on_reconfig, NULL);
    CFRunLoopRun();
    return 0;
}

/* ---------- main ---------- */

static void usage(void) {
    printf("rgbforce %s — force RGB pixel encoding on Apple Silicon Macs\n\n"
           "usage: rgbforce <command> [--quiet]\n\n"
           "  list          show external displays and what each advertises\n"
           "  apply         force RGB on displays matching the config\n"
           "  apply --all   force RGB on every external display\n"
           "  reset         clear all overrides\n"
           "  watch         apply, then reapply on hotplug (for a LaunchAgent)\n\n"
           "config: ~/.config/rgbforce/displays.conf   (vendor:product:serial per line)\n"
           "The override is volatile: unplug or reboot clears it.\n", VERSION);
}

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IOLBF, 0);   // line-buffered: LaunchAgent logs stay readable
    for (int i = 1; i < argc; i++) if (!strcmp(argv[i], "--quiet")) g_quiet = 1;
    if (argc < 2) { usage(); return 1; }
    if (!load_symbols()) return 2;

    const char *cmd = argv[1];
    int all = 0;
    for (int i = 2; i < argc; i++) if (!strcmp(argv[i], "--all")) all = 1;

    if (!strcmp(cmd, "list"))  return cmd_list();
    if (!strcmp(cmd, "apply")) { if (!all) load_config(); return cmd_apply(all); }
    if (!strcmp(cmd, "reset")) return cmd_reset();
    if (!strcmp(cmd, "watch")) return cmd_watch();
    usage();
    return 1;
}
