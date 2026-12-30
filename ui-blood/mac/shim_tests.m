// The shim, judged on Blood's real Mac host and real Metal, with no window shown. From this folder, with
// BLOOD at pkg/ui of the Blood checkout:
//
//   xcrun clang -std=c23 -fobjc-arc -Wall -Wextra -Werror -I$BLOOD/mac shim_tests.m shell_shim.m text_pane.m ../lib/libravine_client.a \
//     $BLOOD/mac/{shell,metal,a11y}_mac.m -Wl,-framework,{Cocoa,Metal,QuartzCore,CoreText,ImageIO,Carbon} \
//     -Wl,-framework,{UniformTypeIdentifiers,CoreVideo,IOSurface,Network,WebKit} -o "$OUT/shim_tests"
//   "$OUT/shim_tests" ../resources/Fonts [materials.png [test_name]]
//
// It answers 0 when every check holds, and names each one that does not. secret_field.m and
// preview_window.m are included, so that what they keep to themselves can be checked. A whole run ends by
// emptying this program's preferences and removing its web data.
#define __STDC_WANT_LIB_EXT1__ 1
#include "secret_field.m"
#include "preview_window.m"
#include "../ui_clips.h"
#include "ui_abi.h"
#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <math.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <stdatomic.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int g_checks, g_failed;
#define CHECK(...) (g_checks++, (__VA_ARGS__) ? (void)0 : (g_failed++, (void)printf("  FAILED %s:%d: %s\n", __func__, __LINE__, #__VA_ARGS__)))

// A sanitizer reserves far more memory than can be searched.
#if defined(__has_feature)
#  define RV_MAC_ASAN __has_feature(address_sanitizer)
#  define RV_MAC_TSAN __has_feature(thread_sanitizer)
#else
#  define RV_MAC_ASAN 0
#  define RV_MAC_TSAN 0
#endif
#if RV_MAC_ASAN || RV_MAC_TSAN || defined(__SANITIZE_ADDRESS__) || defined(__SANITIZE_THREAD__)
enum { SANITIZED = 1 };
#else
enum { SANITIZED = 0 };
#endif

static uint64_t g_host;
static NSWindow *window(void) { return (__bridge NSWindow *)blood_mac_nswindow(g_host); }

// How much later than it is the shim takes the time to be, or the one time it is for as long as that is not 0. This
// program's own clock_gettime_nsec_np is linked before the system's, so hours can pass for a recipe while a test goes on.
static _Atomic uint64_t g_ahead_ms, g_held_ns;
uint64_t clock_gettime_nsec_np(clockid_t clock) {
    static uint64_t (*real)(clockid_t);
    static dispatch_once_t once;
    dispatch_once(&once, ^{ real = (uint64_t (*)(clockid_t))dlsym(RTLD_NEXT, "clock_gettime_nsec_np"); });
    if (clock != CLOCK_UPTIME_RAW) return real(clock);
    uint64_t held = g_held_ns;
    return held ?: real(clock) + g_ahead_ms * 1000000;
}

// Runs Blood's own event loop until `done` holds, for `seconds` at most.
static bool wait_up_to(double seconds, bool (^done)(void)) {
    HostEvent events[64];
    for (NSDate *start = NSDate.now; -start.timeIntervalSinceNow < seconds;) {
        if (done()) return true;
        blood_ui_poll(g_host, 10, events, 64);
    }
    return false;
}

static bool wait_for(bool (^done)(void)) { return wait_up_to(5, done); }

static bool next_is(uint32_t kind, uint64_t arg) {
    uint64_t got = 0;
    uint32_t event = ravine_mac_poll_event(&got);
    if (event != kind || got != arg) printf("  event %u %llu, wanted %u %llu\n", event, got, kind, arg);
    return event == kind && got == arg;
}

static void drain(void) { for (uint64_t arg; ravine_mac_poll_event(&arg) != RAVINE_MAC_NONE;) {} }

void *objc_autoreleasePoolPush(void);
void objc_autoreleasePoolPop(void *pool);

// Whether `call` leaves an object in its caller's autorelease pool. Each push marks the pool's next place, so two
// marks are side by side when nothing was left between them, but at the end of a page.
static bool leaves_objects(void (^call)(void)) {
    void **first = objc_autoreleasePoolPush(), **next = objc_autoreleasePoolPush();
    while (next != first + 1) {
        first = next;
        next = objc_autoreleasePoolPush();
    }
    objc_autoreleasePoolPop(next);
    call();
    next = objc_autoreleasePoolPush();
    objc_autoreleasePoolPop(first);
    return next != first + 1;
}

#define LEAVES_NOTHING(...) do { \
    bool leaves = leaves_objects(^{ __VA_ARGS__; }); \
    if (leaves) printf("  objects left by %s\n", #__VA_ARGS__); \
    CHECK(!leaves); \
} while (0)

// The fonts this package holds itself in ui-blood/resources/Fonts.
static const char *own_fonts(void) {
    return [@(__FILE__).stringByDeletingLastPathComponent stringByAppendingPathComponent:@"../resources/Fonts"].UTF8String;
}

// The face Core Text finds for a family at a weight, asked as Blood's family_desc asks. The caller releases it.
static CTFontRef copy_face(NSString *family, double weight) {
    NSDictionary *traits = @{(id)kCTFontWeightTrait: @(weight)};
    CTFontDescriptorRef asked = CTFontDescriptorCreateWithAttributes(
        (__bridge CFDictionaryRef)@{(id)kCTFontFamilyNameAttribute: family, (id)kCTFontTraitsAttribute: traits});
    CTFontDescriptorRef found = CTFontDescriptorCreateMatchingFontDescriptor(asked, (__bridge CFSetRef)[NSSet setWithObject:(id)kCTFontFamilyNameAttribute]);
    CFRelease(asked);
    if (!found) return NULL;
    CTFontRef face = CTFontCreateWithFontDescriptor(found, 13, NULL);
    CFRelease(found);
    return face;
}

static bool face_is(NSString *family, double asked, NSString *name, double weight) {
    CTFontRef face = copy_face(family, asked);
    if (!face) return false;
    NSString *got = CFBridgingRelease(CTFontCopyPostScriptName(face));
    double at = [((NSDictionary *)CFBridgingRelease(CTFontCopyTraits(face)))[(id)kCTFontWeightTrait] doubleValue];
    CFRelease(face);
    bool same = [got isEqualToString:name] && fabs(at - weight) < 0.001;
    if (!same) printf("  %s at %.2f is %s at %.3f\n", family.UTF8String, asked, got.UTF8String, at);
    return same;
}

static void test_fonts(const char *dir) {
    uint32_t files = ravine_mac_register_fonts((const uint8_t *)dir, strlen(dir));
    CHECK(files >= 4 && ravine_mac_register_fonts((const uint8_t *)dir, strlen(dir)) == files);
    CHECK(ravine_mac_register_fonts(NULL, 0) == 0);
    // All four IBM Plex font files now live directly in ui-blood/resources/Fonts (no app/ fallback).
    const char *own = own_fonts();
    uint32_t own_files = ravine_mac_register_fonts((const uint8_t *)own, strlen(own));
    CHECK(own_files >= 4 && ravine_mac_register_fonts((const uint8_t *)own, strlen(own)) == own_files);
    // By family and weight, as Blood asks: never the Thin face a variable font has first.
    NSArray *faces = @[@"IBMPlexSans-Regular", @"IBMPlexSans-Medium", @"IBMPlexSans-SemiBold"];
    NSArray *weights = @[@(NSFontWeightRegular), @(NSFontWeightMedium), @(NSFontWeightSemibold)];
    for (NSUInteger i = 0; i < faces.count; i++) {
        NSDictionary *traits = @{NSFontWeightTrait: weights[i]};
        NSFontDescriptor *asked = [NSFontDescriptor fontDescriptorWithFontAttributes:@{NSFontFamilyAttribute: @"IBM Plex Sans", NSFontTraitsAttribute: traits}];
        CHECK([[NSFont fontWithDescriptor:asked size:13].fontName isEqualToString:faces[i]]);
    }
    CHECK([rv_font(@"IBMPlexMono-Regular", 12).familyName isEqualToString:@"IBM Plex Mono"]);

    CTFontRef italic = CTFontCreateWithName(CFSTR("IBMPlexMono-Italic"), 12, NULL);
    CHECK([(NSString *)CFBridgingRelease(CTFontCopyPostScriptName(italic)) isEqualToString:@"IBMPlexMono-Italic"]);
    CHECK((CTFontGetSymbolicTraits(italic) & kCTFontTraitItalic) != 0);
    CFRelease(italic);
    CHECK(face_is(@"IBM Plex Mono", 0, @"IBMPlexMono-Regular", 0));
    // Blood's weights 0 to 3, each a face of its own in the one variable file.
    CHECK(face_is(@"IBM Plex Sans", 0, @"IBMPlexSans-Regular", 0) && face_is(@"IBM Plex Sans", 0.23, @"IBMPlexSans-Medium", 0.2));
    CHECK(face_is(@"IBM Plex Sans", 0.3, @"IBMPlexSans-SemiBold", 0.3) && face_is(@"IBM Plex Sans", 0.4, @"IBMPlexSans-Bold", 0.4));
}

static QuadInst quad(float x, float y, float w, float h, uint32_t kind, float radius, float edge, float fill, float ring) {
    _Float16 r = (_Float16)radius, f = (_Float16)fill, k = (_Float16)ring;
    return (QuadInst){.rect = {x, y, w, h}, .kind = kind, .radii = {r, r, r, r}, .border = {(_Float16)edge}, .fill = {f, f, f, 1}, .second_ink = {k, k, k, k}};
}

static void test_materials(const char *png) {
    enum { W = 200, H = 60 };
    static uint8_t px[H * 2][W * 2][4];
    uint64_t host = blood_ui_open(W, H, (const uint8_t *)"m", 1, UI_WINDOW_STANDARD | UI_WINDOW_HEADLESS_DAEMON);
    CHECK(ravine_mac_register_materials(host) == 1);
    CHECK(!rv_materials_used_metallib());
    CHECK(ravine_mac_register_materials(0) == 0);
    QuadInst quads[] = {
        quad(0, 0, W, H, 0, 0, 0, 0, 0),
        quad(10, 10, 50, 30, UI_QUAD_MATERIAL_BASE + 1, 6, 0.5f, 0.05f, 0),
        quad(70, 10, 50, 30, UI_QUAD_MATERIAL_BASE + 2, 6, 0.9f, 0.5f, 0.3f),
        quad(130, 10, 50, 40, UI_QUAD_MATERIAL_BASE + 3, 32, 32, 1, 0),
    };
    blood_ui_present_frame(host, quads, 4, 0, 0, 0, 0, 0, 0, (const uint8_t *)"", 0, 0, 0, 0, 0, 0, 0, 2 | UI_PRESENT_OFFSCREEN, 0);
    CHECK(blood_ui_read_pixels(host, &px[0][0][0], sizeof px) == sizeof px);
#define AT(x, y) px[(int)((y) * 2)][(int)((x) * 2)][1]
    CHECK(AT(35, 11.5) > AT(35, 13) + 60);                         // the light along the top of rv_raised, inside its ring
    CHECK(AT(35, 13) > AT(35, 37) && AT(10, 10) == 0);             // its face darkens toward the foot, and a round corner
    CHECK(AT(95, 11.5) < AT(95, 25) && AT(95, 10) != AT(95, 25));  // the shadow in rv_recess, and its ring
    int lines = 0;
    for (int y = 17 * 2; y < 50 * 2; y++) lines += px[y][155 * 2][1] > 160 && px[y - 1][155 * 2][1] <= 160;
    CHECK(lines == 7 && AT(155, 14) == 0);                         // the crest of rv_ridge over six contours, and nothing above
    if (png) {
        CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef context = CGBitmapContextCreate(px, W * 2, H * 2, 8, W * 8, space, (uint32_t)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
        CGImageRef image = CGBitmapContextCreateImage(context);
        NSData *data = [[[NSBitmapImageRep alloc] initWithCGImage:image] representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        CHECK([data writeToFile:@(png) atomically:YES]);
        CGImageRelease(image);
        CGContextRelease(context);
        CGColorSpaceRelease(space);
    }
    blood_ui_close(host);
}

static NSString *run_tool_stdout(NSString *launch_path, NSArray<NSString *> *args) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:launch_path];
    task.arguments = args;
    NSPipe *out = [NSPipe pipe];
    task.standardOutput = out;
    task.standardError = [NSPipe pipe];
    if (![task launchAndReturnError:nil]) return nil;
    NSData *data = [out.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    if (task.terminationStatus != 0) return nil;
    return [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static bool run_tool_ok(NSString *launch_path, NSArray<NSString *> *args) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:launch_path];
    task.arguments = args;
    task.standardOutput = [NSPipe pipe];
    task.standardError = [NSPipe pipe];
    if (![task launchAndReturnError:nil]) return false;
    [task waitUntilExit];
    return task.terminationStatus == 0;
}

static void test_materials_metallib(void) {
    NSString *metal_src = [[@(__FILE__) stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"materials.metal"];
    CHECK([NSFileManager.defaultManager isReadableFileAtPath:metal_src]);
    NSString *metal_bin = run_tool_stdout(@"/usr/bin/xcrun", @[@"--find", @"metal"]);
    NSString *metallib_bin = run_tool_stdout(@"/usr/bin/xcrun", @[@"--find", @"metallib"]);
    NSString *sdk = run_tool_stdout(@"/usr/bin/xcrun", @[@"--sdk", @"macosx", @"--show-sdk-path"]);
    CHECK(metal_bin.length > 0 && metallib_bin.length > 0 && sdk.length > 0);
    if (metal_bin.length == 0 || metallib_bin.length == 0 || sdk.length == 0) return;

    char tmp_tmpl[] = "/tmp/ravine-shim-metallib.XXXXXX";
    char *tmp_c = mkdtemp(tmp_tmpl);
    CHECK(tmp_c != NULL);
    if (!tmp_c) return;
    NSString *tmp_dir = @(tmp_c);
    NSString *air_path = [tmp_dir stringByAppendingPathComponent:@"ravine_materials.air"];
    NSString *lib_path = [tmp_dir stringByAppendingPathComponent:@"ravine_materials.metallib"];

    CHECK(run_tool_ok(metal_bin, @[
        @"-isysroot", sdk, @"-std=metal3.2", @"-mmacosx-version-min=15.0",
        @"-fmetal-math-mode=safe", @"-Wall", @"-Werror", @"-c", metal_src, @"-o", air_path
    ]));
    CHECK(run_tool_ok(metallib_bin, @[air_path, @"-o", lib_path]));
    NSData *lib_data NS_VALID_UNTIL_END_OF_SCOPE = [NSData dataWithContentsOfFile:lib_path];
    [NSFileManager.defaultManager removeItemAtPath:tmp_dir error:nil];

    CHECK(lib_data.length > 16 && memcmp(lib_data.bytes, "MTLB", 4) == 0);
    if (lib_data.length <= 16) return;

    enum { W = 200, H = 60 };
    static uint8_t px_ml[H * 2][W * 2][4];
    static uint8_t px_msl[H * 2][W * 2][4];
    // Dark and light, round and sharp, see-through and barely there, and ridges flat, steep and on a surface.
    QuadInst quads[] = {
        quad(0, 0, W, H, 0, 0, 0, 0.2f, 0),
        quad(4, 4, 40, 24, UI_QUAD_MATERIAL_BASE + 1, 6, 0.5f, 0.05f, 0.3f),
        quad(4.3f, 32.1f, 40.4f, 24, UI_QUAD_MATERIAL_BASE + 1, 0, 0.001f, 1, 0.8f),
        quad(50, 4, 40, 24, UI_QUAD_MATERIAL_BASE + 2, 6, 0.9f, 0.5f, 0.3f),
        quad(50.3f, 32.1f, 40.4f, 24, UI_QUAD_MATERIAL_BASE + 2, 0, 0.15f, 0.8f, 0.6f),
        quad(94, 4, 1.4f, 1.4f, UI_QUAD_MATERIAL_BASE + 1, 6, 0.5f, 0.5f, 0.3f),
        quad(94, 32, 1.4f, 1.4f, UI_QUAD_MATERIAL_BASE + 2, 6, 0.5f, 0.5f, 0.3f),
        quad(100, 10, 40, 40, UI_QUAD_MATERIAL_BASE + 3, 32, 32, 1, 0),
        quad(145, 10, 20, 40, UI_QUAD_MATERIAL_BASE + 3, 4, 34, 0.7f, 0.1f),
        quad(170, 10, 20, 12, UI_QUAD_MATERIAL_BASE + 3, 3, 12, 0.7f, 0),
    };
    enum { QUADS = sizeof quads / sizeof *quads };
    quads[2].fill[0] = quads[2].fill[1] = quads[2].fill[2] = quads[2].fill[3] = (_Float16)0.6f;

    // Host 1: precompiled .metallib via blood_mac_register_material_metallib (0 runtime LLVM compiles).
    uint64_t h_ml = blood_ui_open(W, H, (const uint8_t *)"ml", 2, UI_WINDOW_STANDARD | UI_WINDOW_HEADLESS_DAEMON);
    CHECK(h_ml != 0);
    // Reject host 0, empty data, and raw MSL source text (proving no runtime MSL/LLVM fallback inside metallib API).
    const char *raw_msl = "fragment void rv_raised() {}";
    CHECK(rv_register_materials_metallib(0, lib_data.bytes, lib_data.length) == 0);
    CHECK(rv_register_materials_metallib(h_ml, NULL, 0) == 0);
    CHECK(rv_register_materials_metallib(h_ml, (const uint8_t *)raw_msl, strlen(raw_msl)) == 0);
    CHECK(rv_register_materials_metallib(h_ml, lib_data.bytes, lib_data.length) == 1);
    CHECK(rv_materials_used_metallib());
    blood_ui_present_frame(h_ml, quads, QUADS, 0, 0, 0, 0, 0, 0, (const uint8_t *)"", 0, 0, 0, 0, 0, 0, 0, 2 | UI_PRESENT_OFFSCREEN, 0);
    CHECK(blood_ui_read_pixels(h_ml, &px_ml[0][0][0], sizeof px_ml) == sizeof px_ml);
    blood_ui_close(h_ml);

    // Host 2: runtime MSL fallback; rendered pixels must match .metallib byte-for-byte.
    uint64_t h_msl = blood_ui_open(W, H, (const uint8_t *)"msl", 3, UI_WINDOW_STANDARD | UI_WINDOW_HEADLESS_DAEMON);
    CHECK(h_msl != 0);
    CHECK(rv_register_materials_msl(h_msl) == 1);
    CHECK(!rv_materials_used_metallib());
    blood_ui_present_frame(h_msl, quads, QUADS, 0, 0, 0, 0, 0, 0, (const uint8_t *)"", 0, 0, 0, 0, 0, 0, 0, 2 | UI_PRESENT_OFFSCREEN, 0);
    CHECK(blood_ui_read_pixels(h_msl, &px_msl[0][0][0], sizeof px_msl) == sizeof px_msl);
    blood_ui_close(h_msl);

    CHECK(memcmp(px_ml, px_msl, sizeof px_ml) == 0);
    // Each quad has drawn something, so none is alike in both for being in neither.
    for (int i = 1; i < QUADS; i++) {
        int x0 = (int)(quads[i].rect[0] * 2), y0 = (int)(quads[i].rect[1] * 2), drawn = 0;
        for (int y = y0; y < y0 + quads[i].rect[3] * 2; y++) for (int x = x0; x < x0 + quads[i].rect[2] * 2; x++) {
            drawn += memcmp(px_ml[y][x], px_ml[0][0], 4) != 0;
        }
        CHECK(drawn > 0);
    }
}

// What a frame drew, blue green red alpha, at two pixels a point.
enum { SHOT_W = 200, SHOT_H = 60, RAISED = UI_QUAD_MATERIAL_BASE + 1, RECESS, RIDGE };
typedef struct { uint8_t at[SHOT_H * 2][SHOT_W * 2][4]; } Shot;

static uint64_t open_canvas(void) {
    uint64_t host = blood_ui_open(SHOT_W, SHOT_H, (const uint8_t *)"m", 1, UI_WINDOW_STANDARD | UI_WINDOW_HEADLESS_DAEMON);
    CHECK(ravine_mac_register_materials(host) == 1);
    return host;
}

// Draws `quads` over an opaque ground of the linear grey `ground`.
static void shoot(uint64_t host, Shot *shot, float ground, const QuadInst *quads, size_t count, const ClipRect *clips, size_t clip_count) {
    QuadInst all[8] = {quad(0, 0, SHOT_W, SHOT_H, 0, 0, 0, ground, 0)};
    for (size_t i = 0; i < count; i++) all[i + 1] = quads[i];
    blood_ui_present_frame(host, all, count + 1, 0, 0, 0, 0, 0, 0, (const uint8_t *)"", 0, 0, 0, 0, 0, clips, clip_count, 2 | UI_PRESENT_OFFSCREEN, 0);
    CHECK(blood_ui_read_pixels(host, &shot->at[0][0][0], sizeof *shot) == sizeof *shot);
}

// How far apart the two shots are, at the pixel where they differ most.
static int apart(const Shot *a, const Shot *b) {
    int most = 0;
    for (size_t i = 0; i < sizeof *a; i++) most = MAX(most, abs((&a->at[0][0][0])[i] - (&b->at[0][0][0])[i]));
    return most;
}

static float linear(float level) {
    float e = level / 255.0f;
    return e <= 0.04045f ? e / 12.92f : powf((e + 0.055f) / 1.055f, 2.4f);
}

static int level(float light) {
    return (int)lroundf(255 * (light <= 0.0031308f ? light * 12.92f : 1.055f * powf(light, 1 / 2.4f) - 0.055f));
}

// How far the pixel's centre is from the edge of a rounded rect, in points: below zero inside.
static float from_edge(ClipRect c, int x, int y) {
    float r = c.radii[0], hw = c.rect[2] / 2, hh = c.rect[3] / 2;
    float dx = fabsf(x / 2.0f + 0.25f - c.rect[0] - hw) - hw + r, dy = fabsf(y / 2.0f + 0.25f - c.rect[1] - hh) - hh + r;
    return hypotf(fmaxf(dx, 0), fmaxf(dy, 0)) + fminf(fmaxf(dx, dy), 0) - r;
}

static void test_material_clips(void) {
    static Shot bare, whole, shot;
    uint64_t host = open_canvas();
    shoot(host, &bare, 0.2f, NULL, 0, NULL, 0);
    QuadInst quads[] = {quad(10, 10, 50, 30, RAISED, 6, 0.5f, 0.05f, 0.3f), quad(10, 10, 50, 30, RECESS, 6, 0.9f, 0.5f, 0.3f), quad(10, 10, 50, 30, RIDGE, 28, 20, 1, 0)};
    // The left and right halves, a band across the middle that stops at pixel centres, and no area at all.
    float boxes[][4] = {{0, 0, 30, 60}, {30, 0, 170, 60}, {0, 15.25f, 200, 10}, {30, 0, 0, 60}, {0, 20, 200, 0}};
    ClipRect clips[] = {{.rect = {0, 0, 200, 60}}, {.rect = {20, 13, 30, 25}, .radii = {12, 12, 12, 12}}};
    for (int m = 0; m < 3; m++) {
        shoot(host, &whole, 0.2f, &quads[m], 1, NULL, 0);
        CHECK(apart(&whole, &bare) > 60);
        for (int b = 0; b < 5; b++) {
            QuadInst q = quads[m];
            memcpy(&q.clip, boxes[b], sizeof boxes[b]);
            shoot(host, &shot, 0.2f, &q, 1, NULL, 0);
            int bled = 0, lost = 0;
            for (int y = 0; y < SHOT_H * 2; y++) for (int x = 0; x < SHOT_W * 2; x++) {
                float px = x / 2.0f + 0.25f - boxes[b][0], py = y / 2.0f + 0.25f - boxes[b][1];
                bool in = px >= 0 && px < boxes[b][2] && py >= 0 && py < boxes[b][3];
                if (memcmp(shot.at[y][x], in ? whole.at[y][x] : bare.at[y][x], 4)) *(in ? &lost : &bled) += 1;
            }
            CHECK(bled == 0);
            CHECK(lost == 0);
        }
        QuadInst q = quads[m];
        q.flags = UI_FLAG_CLIP_INDEX | 1u << 16;
        shoot(host, &shot, 0.2f, &q, 1, clips, 2);
        int bled = 0, lost = 0, soft = 0;
        for (int y = 0; y < SHOT_H * 2; y++) for (int x = 0; x < SHOT_W * 2; x++) {
            float d = from_edge(clips[1], x, y);
            bool is_bare = !memcmp(shot.at[y][x], bare.at[y][x], 4), is_whole = !memcmp(shot.at[y][x], whole.at[y][x], 4);
            if (d > 0.26f) bled += !is_bare;
            else if (d < -0.26f) lost += !is_whole;
            else soft += !is_bare && !is_whole;
        }
        CHECK(bled == 0);
        CHECK(lost == 0);
        CHECK(soft >= 8);
        // A slot past the end of the clip table hides the quad, as does one the frame has no clip for.
        for (uint32_t slot = 2; slot <= 16384; slot += 16382) {
            q.flags = UI_FLAG_CLIP_INDEX | slot << 16;
            shoot(host, &shot, 0.2f, &q, 1, clips, 2);
            CHECK(apart(&shot, &bare) == 0);
        }
    }
    blood_ui_close(host);
}

// A surface on its way out takes its light and its shadow with it.
static void test_material_fades(void) {
    static Shot bare, shot;
    uint64_t host = open_canvas();
    shoot(host, &bare, 0.2f, NULL, 0, NULL, 0);
    for (uint32_t kind = RAISED; kind <= RECESS; kind++) {
        for (int i = 0; i < 2; i++) {
            float a = i * 0.05f;
            QuadInst q = quad(10, 10, 50, 30, kind, 6, 0.9f, kind == RAISED ? 0 : a, 0);
            q.fill[3] = (_Float16)a;
            shoot(host, &shot, 0.2f, &q, 1, NULL, 0);
            float least = 1, most = 0;
            for (int y = 0; y < SHOT_H * 2; y++) for (int x = 0; x < SHOT_W * 2; x++) {
                least = fminf(least, linear(shot.at[y][x][1]));
                most = fmaxf(most, linear(shot.at[y][x][1]));
            }
            CHECK(least >= 0.2f * (1 - a) - 0.003f);
            CHECK(most <= 0.2f * (1 - a) + a + 0.003f);
            CHECK((apart(&shot, &bare) == 0) == (a == 0));
        }
    }
    blood_ui_close(host);
}

// With neither light nor shadow, both surfaces are Blood's own quad with a border of one point.
static void test_material_edges(void) {
    static Shot blood, ours;
    uint64_t host = open_canvas();
    for (uint32_t kind = RAISED; kind <= RECESS; kind++) {
        for (int sharp = 0; sharp < 2; sharp++) {
            // The sharp ones share an edge that runs through pixel centres.
            float r = sharp ? 0 : 9, x = sharp ? 10.25f : 10.1f;
            QuadInst quads[] = {quad(x, 10.25f, 50, 30, 0, r, 1, 0.4f, 0.3f), quad(x + 50, 10.25f, 50.4f, 30.2f, 0, r, 1, 0.4f, 0.3f)};
            for (int i = 0; i < 2; i++) quads[i].fill[3] = (_Float16)0.6f;
            shoot(host, &blood, 0, quads, 2, NULL, 0);
            for (int i = 0; i < 2; i++) quads[i].kind = kind, quads[i].border[0] = 0;
            shoot(host, &ours, 0, quads, 2, NULL, 0);
            CHECK(apart(&ours, &blood) <= 1);
        }
    }
    blood_ui_close(host);
}

// A plate whose ring is an opaque grey, as the app's are.
static QuadInst plate(float w, float h, uint32_t kind, float radius, float edge, float fill, float ring) {
    QuadInst q = quad(10, 10, w, h, kind, radius, edge, fill, ring);
    q.second_ink[3] = 1;
    return q;
}

// The middle column of a plate 30 points high whose top is at 10, by the pixel, from its ring down.
enum { PLATE_TOP = 20, PLATE_INSIDE = 22, PLATE_FOOT = 77, PLATE_X = 70 };

// A key is lit from above: a line of light one point high under its ring, and a face that darkens toward the foot, on a
// dark key and on a white one, which has no room for more light.
static void test_material_raised(void) {
    static Shot bare, shot, flat;
    static const struct { float fill, lit, foot; } looks[] = {{0.05f, 0.5f, 0.09f}, {0.0185f, 0.0161f, 0.09f}, {1, 0.001f, 0.055f}};
    uint64_t host = open_canvas();
    shoot(host, &bare, 0.2f, NULL, 0, NULL, 0);
    for (int i = 0; i < 3; i++) {
        float fill = looks[i].fill, top = level(fill);
        QuadInst q = plate(50, 30, RAISED, 6, looks[i].lit, fill, 0.6f);
        shoot(host, &shot, 0.2f, &q, 1, NULL, 0);
#define ROW(y) shot.at[y][PLATE_X][1]
        CHECK(abs(ROW(PLATE_TOP) - level(0.6f)) <= 1 && abs(ROW(PLATE_TOP + 1) - level(0.6f)) <= 1);
        CHECK(abs(ROW(PLATE_FOOT + 1) - level(0.6f)) <= 1 && abs(ROW(PLATE_FOOT + 2) - level(0.6f)) <= 1);
        for (int y = PLATE_INSIDE; y <= PLATE_INSIDE + 1; y++) {
            CHECK(abs(ROW(y) - level(fill + (1 - fill) * looks[i].lit)) <= 2);
            if (i < 2) CHECK(ROW(y) >= ROW(PLATE_INSIDE + 2) + 12);
        }
        int rises = 0;
        for (int y = PLATE_INSIDE + 3; y <= PLATE_FOOT; y++) rises += ROW(y) > ROW(y - 1);
        CHECK(rises == 0);
        CHECK(fabsf(ROW(PLATE_INSIDE + 2) - top) <= 1.5f);
        CHECK(fabsf(ROW(PLATE_FOOT) - top * (1 - looks[i].foot * 28.75f / 30)) <= 1.5f && ROW(PLATE_FOOT) < ROW(PLATE_INSIDE + 2));
#undef ROW
        CHECK(!memcmp(shot.at[20][20], bare.at[20][20], 4) && !memcmp(shot.at[79][119], bare.at[79][119], 4));
        // The light follows the ring around a corner, and has left it where the side is straight.
        int side = shot.at[50][22][1], corner = 0;
        for (int x = 22; x < 32; x++) corner = MAX(corner, shot.at[25][x][1]);
        if (i == 0) CHECK(corner > side + 20);
        // Half as opaque, the light and the darker foot are half as strong over what lies under them.
        QuadInst half = q;
        for (int c = 0; c < 4; c++) half.fill[c] *= (_Float16)0.5f, half.second_ink[c] *= (_Float16)0.5f;
        shoot(host, &flat, 0.2f, &half, 1, NULL, 0);
        for (int y = PLATE_INSIDE; y <= PLATE_FOOT; y += 11) {
            CHECK(abs(flat.at[y][PLATE_X][1] - level(0.5f * linear(shot.at[y][PLATE_X][1]) + 0.1f)) <= 1);
        }
    }
    blood_ui_close(host);
}

// The shadow in a recess begins where its ring ends: that of an edge one point below the ring's, two points soft, which
// is a normal curve of one point.
static void test_material_recess(void) {
    static Shot shot;
    uint64_t host = open_canvas();
    for (int i = 0; i < 2; i++) {
        float fill = i ? 0.83f : 0.5f, strength = i ? 0.15f : 0.9f;
        QuadInst q = plate(50, 30, RECESS, 6, strength, fill, 0.3f);
        shoot(host, &shot, 0.2f, &q, 1, NULL, 0);
#define ROW(y) shot.at[y][PLATE_X][1]
        CHECK(abs(ROW(PLATE_TOP) - level(0.3f)) <= 1 && abs(ROW(PLATE_TOP + 1) - level(0.3f)) <= 1);
        for (int y = PLATE_INSIDE; y < 50; y++) {
            float dim = 0.5f * (1 + erff((12 - y / 2.0f - 0.25f) / sqrtf(2)));
            CHECK(abs(ROW(y) - level(fill * (1 - strength * dim))) <= 1);
            CHECK(ROW(y) >= ROW(y - 1) || y == PLATE_INSIDE);
        }
        CHECK(ROW(PLATE_INSIDE) < ROW(50) - (i ? 10 : 60) && abs(ROW(50) - level(fill)) <= 1);
        CHECK(ROW(PLATE_FOOT) > ROW(PLATE_INSIDE) && ROW(PLATE_FOOT) <= ROW(50));
#undef ROW
    }
    blood_ui_close(host);
}

// A plate too small for its ring, its light or its shadow, or with a radius of nearly nothing, draws only colors
// between its own, and nothing beside itself.
static void test_material_small_plates(void) {
    static const float sizes[] = {0.4f, 1, 1.4f, 2, 3.2f, 20}, radii[] = {0, 0.005f, 0.5f, 1, 6};
    static Shot bare, shot;
    uint64_t host = open_canvas();
    shoot(host, &bare, 0.2f, NULL, 0, NULL, 0);
    int strange = 0, beside = 0, empty = 0;
    for (uint32_t kind = RAISED; kind <= RECESS; kind++) for (int w = 0; w < 6; w++) for (int h = 0; h < 6; h++) for (int r = 0; r < 5; r++) {
        QuadInst q = plate(sizes[w], sizes[h], kind, radii[r], 0.4f, 0.5f, 0.3f);
        shoot(host, &shot, 0.2f, &q, 1, NULL, 0);
        bool drawn = false;
        for (int y = 0; y < SHOT_H * 2; y++) for (int x = 0; x < SHOT_W * 2; x++) {
            int got = shot.at[y][x][1];
            bool in = x >= 20 && x < 20 + ceilf(sizes[w] * 2) && y >= 20 && y < 20 + ceilf(sizes[h] * 2);
            strange += got < level(0.2f) - 1 || got > level(0.7f) + 1;
            beside += !in && memcmp(shot.at[y][x], bare.at[y][x], 4);
            drawn = drawn || memcmp(shot.at[y][x], bare.at[y][x], 4);
        }
        empty += !drawn && sizes[w] >= 1 && sizes[h] >= 1;
        QuadInst clear = q;
        clear.fill = clear.second_ink = (blood_f16x4){0, 0, 0, 0};
        shoot(host, &shot, 0.2f, &clear, 1, NULL, 0);
        strange += apart(&shot, &bare) != 0;
    }
    CHECK(strange == 0);
    CHECK(beside == 0);
    CHECK(empty == 0);
    blood_ui_close(host);
}

// The ink of a quad for an sRGB color, given in levels, at an opacity.
static blood_f16x4 ink_of(const float rgb[3], float alpha) {
    return (blood_f16x4){(_Float16)(linear(rgb[0]) * alpha), (_Float16)(linear(rgb[1]) * alpha), (_Float16)(linear(rgb[2]) * alpha), (_Float16)alpha};
}

// How strong rv_ridge draws the `k`th contour, and the fill under a crest `h` high in a quad `tall` high.
static float contour(int k) { return 0.32f + 0.056f * (8 - k); }
static float body(float h, float tall) { return 0.05f + 0.19f * h / tall; }
static float over(float a, float b) { return a + b * (1 - a); }

// Given the surface it stands on, rv_ridge blends in sRGB as Core Graphics does: the levels are those of a
// running computer's lane, its ink at 0.94, and each part of the ridge moves them by its share of the way to the ink.
static void test_material_ridge_on_surface(void) {
    static Shot bare, shot;
    static const struct { float surface[3], ink[3]; } looks[] = {
        {{0x12, 0x14, 0x18}, {0xa1, 0xa8, 0xb5}}, {{0xf5, 0xf5, 0xf3}, {0x52, 0x59, 0x65}},
    };
    uint64_t host = open_canvas();
    for (int i = 0; i < 2; i++) {
        float ink[3];
        for (int c = 0; c < 3; c++) ink[c] = looks[i].surface[c] + 0.94f * (looks[i].ink[c] - looks[i].surface[c]);
        QuadInst ground = quad(0, 0, SHOT_W, SHOT_H, 0, 0, 0, 0, 0);
        ground.fill = ink_of(looks[i].surface, 1);
        shoot(host, &bare, 0, &ground, 1, NULL, 0);
        // Flat ridges 32 points high, each placed so that a pixel's centre is in the middle of a part: the fill between
        // two contours, the second contour, the crest, and the soft edge above the crest, where a third of it shows.
        const struct { float x, y; int row; float share; } at[] = {
            {10, 10.25f, 72, body(32, 40)}, {10, 10.25f, 80, over(contour(2), body(32, 40))},
            {10, 10.25f, 36, over(0.96f, body(32, 40) / 2)}, {70, 10.79333f, 36, 0.32f},
        };
        for (int fades = 0; fades < 2; fades++) {
            float alpha = fades ? 0.5f : 1;
            QuadInst quads[3] = {ground};
            for (int k = 0; k < 2; k++) {
                quads[k + 1] = quad(at[k * 3].x, at[k * 3].y, 50, 40, RIDGE, 32, 32, 0, 0);
                quads[k + 1].fill = ink_of(ink, alpha);
                quads[k + 1].second_ink = ink_of(looks[i].surface, alpha);
            }
            shoot(host, &shot, 0, quads, 3, NULL, 0);
            for (int k = 0; k < 4; k++) {
                const uint8_t *got = shot.at[at[k].row][(int)at[k].x * 2 + 50];
                int off = 0;
                for (int c = 0; c < 3; c++) {
                    float want = linear(looks[i].surface[c] + at[k].share * (ink[c] - looks[i].surface[c]));
                    off = MAX(off, abs(got[2 - c] - level(want * alpha + linear(looks[i].surface[c]) * (1 - alpha))));
                }
                if (off > 1) printf("  look %d, part %d at %.1f: #%02x%02x%02x\n", i, k, (double)alpha, got[2], got[1], got[0]);
                CHECK(off <= 1);
            }
            // Above the crest the ground stays as it was.
            CHECK(!memcmp(shot.at[30], bare.at[30], sizeof bare.at[30]));
        }
    }
    blood_ui_close(host);
}

// The lines of a flat ridge `h` high in a quad 40 high, its crest not counted, and the light of its white ink, a point of
// its height, below the crest.
static int ridge_weight(uint64_t host, float h, float *mean) {
    static Shot shot;
    QuadInst q = quad(10, 10, 50, 40, RIDGE, h, h, 1, 0);
    shoot(host, &shot, 0, &q, 1, NULL, 0);
    int lines = 0, first = (int)ceilf((50 - h + 0.75f) * 2);
    *mean = 0;
    for (int y = first; y < 100; y++) {
        *mean += linear(shot.at[y][70][1]) / (100 - first);
        lines += y + 2 < 100 && shot.at[y][70][1] > shot.at[y - 2][70][1] + 20 && shot.at[y][70][1] > shot.at[y + 2][70][1] + 20
            && shot.at[y][70][1] > shot.at[y - 1][70][1];
    }
    return lines;
}

static void test_material_ridge(void) {
    static Shot bare, shot, whole;
    uint64_t host = open_canvas();
    shoot(host, &bare, 0, NULL, 0, NULL, 0);
    // Each contour of this flat ridge runs through pixel centres, so its middle has its full opacity, over the fill's.
    // They lie 5 points apart, an eighth of the quad. Blood blends in linear light.
    QuadInst flat = quad(10, 10.25f, 50, 40, RIDGE, 32, 32, 1, 0);
    shoot(host, &shot, 0, &flat, 1, NULL, 0);
    int lines[7] = {0};
    for (int k = 1; k <= 6; k++) {
        lines[k] = shot.at[(50 - 5 * k) * 2][70][1];
        CHECK(abs(lines[k] - level(over(contour(k), body(32, 40)))) <= 1);
        CHECK(k == 1 || lines[k] < lines[k - 1]);
        CHECK(abs(shot.at[(50 - 5 * k + 2) * 2][70][1] - level(body(32, 40))) <= 1);
    }
    int crest = shot.at[(50 - 32) * 2][70][1];
    CHECK(abs(crest - level(over(0.96f, body(32, 40) / 2))) <= 1 && crest > lines[1] + 20);
    for (int y = 0; y < 35; y++) CHECK(!memcmp(shot.at[y][70], bare.at[y][70], 4));

    // The busier, the heavier: a higher crest has more contours under it, and more ink for each point of its height.
    static const float heights[] = {6, 14, 23, 33};
    static const int under[] = {0, 2, 4, 6};
    float was = 0, weight;
    for (int i = 0; i < 4; i++) {
        CHECK(ridge_weight(host, heights[i], &weight) == under[i]);
        CHECK(weight > was + 0.02f);
        was = weight;
    }

    // On a slope the crest is as strong and as wide as on the flat, nothing lies above it, and no contour touches it.
    static const struct { float w, h0, h1; } slopes[] = {{50, 8, 33}, {10, 4, 34}, {10, 34, 4}};
    for (int i = 0; i < 3; i++) {
        QuadInst q = quad(10, 10, slopes[i].w, 40, RIDGE, slopes[i].h0, slopes[i].h1, 1, 0);
        shoot(host, &shot, 0, &q, 1, NULL, 0);
        float m = (slopes[i].h1 - slopes[i].h0) / slopes[i].w, tilt = sqrtf(1 + m * m);
        int faint = 0, above = 0, touching = 0;
        for (int x = 20; x < 20 + slopes[i].w * 2; x++) {
            float h = slopes[i].h0 + m * (x / 2.0f + 0.25f - 10);
            int most = 0;
            for (int y = 0; y < 100; y++) {
                float up = 50 - y / 2.0f - 0.25f, deep = (h - up) / tilt;
                int got = shot.at[y][x][1];
                most = MAX(most, got);
                above += deep < -0.72f && got != 0;
                touching += deep > 0.72f && deep <= 0.8f && got > level(body(h, 40)) + 1;
            }
            faint += most < level(0.9f);
        }
        CHECK(faint == 0);
        CHECK(above == 0);
        CHECK(touching == 0);
    }

    // Nothing is drawn beside or above its rect, and nothing at all when it has no width.
    QuadInst tall = quad(10, 20, 50, 20, RIDGE, 20.5f, 20.5f, 1, 0), none = quad(30, 10, 0, 40, RIDGE, 32, 32, 1, 0);
    shoot(host, &shot, 0, &tall, 1, NULL, 0);
    int outside = 0;
    for (int y = 0; y < SHOT_H * 2; y++) for (int x = 0; x < SHOT_W * 2; x++) {
        if (x < 20 || x >= 120 || y < 40 || y >= 82) outside += memcmp(shot.at[y][x], bare.at[y][x], 4) != 0;
    }
    CHECK(outside == 0);
    shoot(host, &shot, 0, &none, 1, NULL, 0);
    CHECK(apart(&shot, &bare) == 0);

    // Two columns on one slope are the same picture as one column twice as wide, wherever their shared
    // edge falls: through a pixel's centre, where one draws it and the other must not, or beside it.
    int worst = 0;
    for (int i = 0; i < 40; i++) {
        float x = 10.25f + (i % 2 ? i * 0.5f : i * 0.37f), w = 21.5f;
        QuadInst pair[] = {quad(x, 10, w, 40, RIDGE, 8, 18, 1, 0), quad(x + w, 10, w, 40, RIDGE, 18, 28, 1, 0)};
        for (int j = 0; j < 2; j++) for (int c = 0; c < 4; c++) pair[j].fill[c] = (_Float16)0.5f;
        QuadInst one = pair[0];
        one.rect[2] = 2 * w;
        one.border[0] = 28;
        shoot(host, &shot, 0, pair, 2, NULL, 0);
        shoot(host, &whole, 0, &one, 1, NULL, 0);
        worst = MAX(worst, apart(&shot, &whole));
    }
    CHECK(worst <= 1);
    blood_ui_close(host);
}

static NSMenu *menu(NSString *title) {
    for (NSMenuItem *item in NSApp.mainMenu.itemArray) if ([item.submenu.title isEqualToString:title]) return item.submenu;
    return nil;
}

// Presses the key at `code` of the keyboard, whatever its layout prints there.
static bool press(CGKeyCode code, CGEventFlags flags) {
    CGEventRef key = CGEventCreateKeyboardEvent(NULL, code, true);
    CGEventSetFlags(key, flags);
    bool taken = [NSApp.mainMenu performKeyEquivalent:[NSEvent eventWithCGEvent:key]];
    CFRelease(key);
    return taken;
}

static void test_menus(NSMenu *edit, NSInteger edit_items) {
    CHECK(menu(@"Edit") == edit && [edit itemAtIndex:0].action == @selector(undo:) && edit.numberOfItems == edit_items + 5);
    NSInteger paste_at = [edit indexOfItemWithTitle:@"Paste"];
    NSInteger del_at = [edit indexOfItemWithTitle:@"Delete"];
    NSInteger sel_at = [edit indexOfItemWithTitle:@"Select All"];
    CHECK(paste_at >= 0 && del_at == paste_at + 1 && sel_at == del_at + 1);
    CHECK([edit itemAtIndex:del_at].action == @selector(delete:) && [edit itemAtIndex:del_at].target == nil);

    NSMutableArray *titles = [NSMutableArray new];
    for (NSMenuItem *item in NSApp.mainMenu.itemArray) [titles addObject:item.submenu.title];
    [titles removeObjectAtIndex:0];
    CHECK([titles isEqual:@[@"File", @"Edit", @"View", @"Go", @"Window"]]);
    CHECK([menu(@"View") indexOfItemWithTitle:@"Enter Full Screen"] > 0);
    CHECK([edit itemWithTitle:@"Find Previous"].keyEquivalentModifierMask == (NSEventModifierFlagCommand | NSEventModifierFlagShift));

    NSMenu *app = [NSApp.mainMenu itemAtIndex:0].submenu;
    NSMenuItem *about = [app itemAtIndex:0];
    CHECK([about.title isEqualToString:@"About Ravine"] && about.action == @selector(orderFrontStandardAboutPanel:) && about.target == nil);
    NSMenuItem *services = [app itemWithTitle:@"Services"];
    CHECK(services != nil && services.submenu != nil && NSApp.servicesMenu == services.submenu);
    CHECK([app itemWithTitle:@"Settings…"].tag == RAVINE_MAC_SETTINGS);

    NSMenu *win = menu(@"Window");
    CHECK(win != nil);
    NSMenuItem *front = [win itemWithTitle:@"Bring All to Front"];
    CHECK(front != nil && front.action == @selector(arrangeInFront:) && front.target == nil);
    NSInteger ravine_at = [win indexOfItemWithTitle:@"Ravine"];
    CHECK(ravine_at >= 0 && [win itemAtIndex:ravine_at].tag == RAVINE_MAC_REOPEN);
    drain();
    [win performActionForItemAtIndex:ravine_at];
    CHECK(next_is(RAVINE_MAC_REOPEN, 0));

    uint64_t ids[9] = {70, 71, 72, 73, 74, 75, 76, 77, 78};
    const char *names = "a\nb\nc\nd\ne\nf\ng\nh\ni";
    ravine_mac_set_menus(ids, 9, (const uint8_t *)names, strlen(names), RAVINE_MAC_CAN_INSPECT);
    drain();
    CHECK(press(kVK_ANSI_5, kCGEventFlagMaskCommand) && next_is(RAVINE_MAC_SECRETS, 0)); // unshifted on AZERTY too
    CHECK(press(kVK_ANSI_1, kCGEventFlagMaskCommand) && next_is(RAVINE_MAC_OVERVIEW, 0));
    CHECK(press(kVK_ANSI_4, kCGEventFlagMaskCommand) && next_is(RAVINE_MAC_COMPUTER, 72));
    CHECK(press(kVK_ANSI_6, kCGEventFlagMaskCommand) && next_is(RAVINE_MAC_COMPUTER, 73));
    CHECK(press(kVK_ANSI_9, kCGEventFlagMaskCommand) && next_is(RAVINE_MAC_COMPUTER, 76));
    CHECK(press(kVK_ANSI_K, kCGEventFlagMaskCommand) && next_is(RAVINE_MAC_JUMP_TO, 0));
    CHECK(press(kVK_ANSI_N, kCGEventFlagMaskCommand) && next_is(RAVINE_MAC_NEW_COMPUTER, 0));
    CHECK(press(kVK_ANSI_I, kCGEventFlagMaskCommand) && next_is(RAVINE_MAC_INSPECTOR, 0));
    press(kVK_ANSI_R, kCGEventFlagMaskCommand); // nothing to reconnect
    CHECK(next_is(RAVINE_MAC_NONE, 0));
    // A mark that combines with the character before it joins no line break: each name keeps its own item.
    const char *marked = "atlas\n\u0301foo";
    ravine_mac_set_menus(ids, 2, (const uint8_t *)marked, strlen(marked), 0);
    NSMenuItem *one = [menu(@"Go") itemAtIndex:2], *two = [menu(@"Go") itemAtIndex:3];
    CHECK([one.title isEqualToString:@"atlas"] && [one.representedObject isEqual:@70]);
    CHECK([two.title isEqualToString:@"\u0301foo"] && [two.representedObject isEqual:@71]);
    ravine_mac_set_menus(ids, 0, NULL, 0, RAVINE_MAC_CAN_RECONNECT | RAVINE_MAC_QUIT_STOPS);
    CHECK(menu(@"Go").numberOfItems == 5);
    ravine_mac_set_menus(NULL, 2, (const uint8_t *)names, strlen(names), RAVINE_MAC_CAN_RECONNECT | RAVINE_MAC_QUIT_STOPS);
    ravine_mac_set_menus(ids, 2, NULL, 0, RAVINE_MAC_CAN_RECONNECT | RAVINE_MAC_QUIT_STOPS);
    CHECK(menu(@"Go").numberOfItems == 5);
    CHECK(press(kVK_ANSI_R, kCGEventFlagMaskCommand) && next_is(RAVINE_MAC_RECONNECT, 0));
    [app update];
    CHECK([app indexOfItemWithTitle:@"Quit and Keep Running"] == app.numberOfItems - 1);
}

static void test_power_and_activation(void) {
    CHECK(RAVINE_MAC_WILL_SLEEP == 11 && RAVINE_MAC_DID_WAKE == 12 && RAVINE_MAC_BECAME_ACTIVE == 13);
    drain();
    NSNotificationCenter *workspace = NSWorkspace.sharedWorkspace.notificationCenter;
    [workspace postNotificationName:NSWorkspaceWillSleepNotification object:NSWorkspace.sharedWorkspace];
    [workspace postNotificationName:NSWorkspaceDidWakeNotification object:NSWorkspace.sharedWorkspace];
    [NSNotificationCenter.defaultCenter postNotificationName:NSApplicationDidBecomeActiveNotification object:NSApp];
    [NSNotificationCenter.defaultCenter postNotificationName:NSApplicationDidBecomeActiveNotification object:[NSObject new]];
    CHECK(next_is(RAVINE_MAC_WILL_SLEEP, 0));
    CHECK(next_is(RAVINE_MAC_DID_WAKE, 0));
    CHECK(next_is(RAVINE_MAC_BECAME_ACTIVE, 0));
    CHECK(next_is(RAVINE_MAC_NONE, 0));

    // Consecutive duplicates of lifecycle events coalesce into one.
    [workspace postNotificationName:NSWorkspaceDidWakeNotification object:NSWorkspace.sharedWorkspace];
    [workspace postNotificationName:NSWorkspaceDidWakeNotification object:NSWorkspace.sharedWorkspace];
    [NSNotificationCenter.defaultCenter postNotificationName:NSApplicationDidBecomeActiveNotification object:NSApp];
    [NSNotificationCenter.defaultCenter postNotificationName:NSApplicationDidBecomeActiveNotification object:NSApp];
    CHECK(next_is(RAVINE_MAC_DID_WAKE, 0));
    CHECK(next_is(RAVINE_MAC_BECAME_ACTIVE, 0));
    CHECK(next_is(RAVINE_MAC_NONE, 0));

    // When the queue is full of ordinary events, DID_WAKE evicts the oldest ordinary event and still arrives.
    for (uint32_t i = 0; i < 256; i++) rv_push(RAVINE_MAC_PANE_KEY, i);
    [workspace postNotificationName:NSWorkspaceDidWakeNotification object:NSWorkspace.sharedWorkspace];
    CHECK(next_is(RAVINE_MAC_PANE_KEY, 1));
    bool keys_ok = true;
    for (uint32_t i = 2; i < 256; i++) keys_ok = keys_ok && next_is(RAVINE_MAC_PANE_KEY, i);
    CHECK(keys_ok && next_is(RAVINE_MAC_DID_WAKE, 0) && next_is(RAVINE_MAC_NONE, 0));

    // Even when the queue is full of lifecycle events, a new lifecycle event evicts the oldest lifecycle
    // event so the latest DID_WAKE always lands, and critical events can still evict them too.
    for (uint32_t i = 0; i < 256; i++) rv_push(i % 2 ? RAVINE_MAC_WILL_SLEEP : RAVINE_MAC_DID_WAKE, 0);
    CHECK(rv_push(RAVINE_MAC_BECAME_ACTIVE, 0));
    // Oldest lifecycle event (index 0: DID_WAKE) was evicted, leaving WILL_SLEEP at front and BECAME_ACTIVE at tail.
    CHECK(next_is(RAVINE_MAC_WILL_SLEEP, 0));
    uint32_t last_kind = RAVINE_MAC_NONE;
    for (uint64_t a = 0, k = 0; (k = ravine_mac_poll_event(&a)) != RAVINE_MAC_NONE;) last_kind = k;
    CHECK(last_kind == RAVINE_MAC_BECAME_ACTIVE);

    for (uint32_t i = 0; i < 256; i++) rv_push(i % 2 ? RAVINE_MAC_WILL_SLEEP : RAVINE_MAC_DID_WAKE, 0);
    CHECK(rv_push(RAVINE_MAC_RECIPE_DONE, 1));
    drain();

    // Critical events prefer evicting ordinary events before older lifecycle events.
    CHECK(rv_push(RAVINE_MAC_WILL_SLEEP, 0));
    for (uint32_t i = 1; i < 256; i++) rv_push(RAVINE_MAC_PANE_KEY, i);
    CHECK(rv_push(RAVINE_MAC_RECIPE_DONE, 1));
    CHECK(next_is(RAVINE_MAC_WILL_SLEEP, 0));
    CHECK(next_is(RAVINE_MAC_PANE_KEY, 2)); // PANE_KEY 1 evicted, not WILL_SLEEP
    drain();
}

// Events reach Blood's loop through the pipe it watches: one byte for any number of them.
static void test_wake(int wake_r) {
    const uint32_t WAKE = 99;
    drain();
    char byte[8];
    while (read(wake_r, byte, sizeof byte) > 0) {}
    uint64_t watch = blood_ui_watch_fd(g_host, wake_r, WAKE);
    for (uint32_t i = 0; i < 3; i++) rv_push(RAVINE_MAC_PANE_KEY, i);
    __block bool woken = false;
    HostEvent events[64];
    for (int i = 0; i < 100 && !woken; i++) {
        uint64_t n = blood_ui_poll(g_host, 10, events, 64);
        for (uint64_t k = 0; k < n; k++) woken = woken || events[k].kind == WAKE;
    }
    CHECK(woken && read(wake_r, byte, sizeof byte) == 1);
    for (uint32_t i = 0; i < 3; i++) CHECK(next_is(RAVINE_MAC_PANE_KEY, i));
    CHECK(next_is(RAVINE_MAC_NONE, 0));
    blood_ui_unwatch_fd(watch);
    for (uint32_t i = 0; i < 1000; i++) rv_push(RAVINE_MAC_PANE_KEY, i); // more than it holds: the oldest stay
    CHECK(next_is(RAVINE_MAC_PANE_KEY, 0));
    drain();
    CHECK(ravine_mac_poll_event(NULL) == RAVINE_MAC_NONE && rv_text(NULL, 4).length == 0);
    int closed = dup(wake_r);
    close(closed);
    CHECK(ravine_mac_install_menus(closed) == 0); // and the pipe it had still wakes
    while (read(wake_r, byte, sizeof byte) > 0) {}
    rv_push(RAVINE_MAC_PANE_KEY, 0);
    CHECK(read(wake_r, byte, sizeof byte) == 1);
    drain();

    ravine_mac_set_appearance(RAVINE_MAC_LOOK_DARK);
    ravine_mac_set_appearance(RAVINE_MAC_LOOK_LIGHT);
    ravine_mac_set_appearance(RAVINE_MAC_LOOK_DARK);
    uint64_t look = 0;
    CHECK(ravine_mac_poll_event(&look) == RAVINE_MAC_APPEARANCE && (look & RAVINE_MAC_DARK) && look >> 8 == RAVINE_MAC_LOOK_DARK);
    CHECK(next_is(RAVINE_MAC_NONE, 0));
}

// The other half of test_quit, in a process of its own: asks `pid` to quit as the login window does, or
// clicks its Dock icon, and exits 1 when the answer is no. It never has macOS ask the person for leave.
static int ask(pid_t pid, AEEventID what) {
    NSAppleEventDescriptor *event = [NSAppleEventDescriptor appleEventWithEventClass:kCoreEventClass eventID:what
        targetDescriptor:[NSAppleEventDescriptor descriptorWithProcessIdentifier:pid] returnID:kAutoGenerateReturnID transactionID:kAnyTransactionID];
    [event setAttributeDescriptor:[NSAppleEventDescriptor descriptorWithEnumCode:kAEReallyLogOut] forKeyword:kAEQuitReason];
    NSAppleEventDescriptor *answer = [event sendEventWithOptions:NSAppleEventSendWaitForReply | kAEDoNotPromptForUserConsent timeout:4 error:nil];
    return !answer ? 2 : [answer paramDescriptorForKeyword:keyErrorNumber].int32Value == userCanceledErr;
}

static NSTask *start_asking(AEEventID what) {
    NSArray *arguments = @[@"--ask", @(getpid()).stringValue, @(what).stringValue];
    return [NSTask launchedTaskWithExecutableURL:NSBundle.mainBundle.executableURL arguments:arguments error:nil terminationHandler:nil];
}

// Has a process ask this one to quit, and returns once RavineShim has handled it, with no event read.
static NSTask *asked_to_quit(void) {
    static bool handled;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SEL quit = @selector(quit:reply:);
        Method method = class_getInstanceMethod(NSClassFromString(@"RavineShim"), quit);
        void (*handle)(id, SEL, id, id) = (void (*)(id, SEL, id, id))method_getImplementation(method);
        method_setImplementation(method, imp_implementationWithBlock(^(id self, id event, id reply) {
            handle(self, quit, event, reply);
            handled = true;
        }));
    });
    handled = false;
    NSTask *asking = start_asking(kAEQuitApplication);
    CHECK(wait_for(^bool { return handled; }));
    return asking;
}

// A queue that nobody reads still hears of the quit, in the place of its oldest key. Full of events that
// must all arrive, it has no place, and the quit is answered no at once.
static void test_quit_when_full(void) {
    drain();
    for (uint32_t i = 0; i < 256; i++) rv_push(i == 0 ? RAVINE_MAC_PREVIEW_CLOSED : RAVINE_MAC_PANE_KEY, i);
    NSTask *asking = asked_to_quit();
    CHECK(asking.running && next_is(RAVINE_MAC_PREVIEW_CLOSED, 0));
    bool in_order = true;
    for (uint32_t i = 2; i < 256; i++) in_order = in_order && next_is(RAVINE_MAC_PANE_KEY, i);
    CHECK(in_order && next_is(RAVINE_MAC_QUIT, 1) && next_is(RAVINE_MAC_NONE, 0));
    CHECK(ravine_mac_answer_quit(true) == 1);
    CHECK(wait_for(^bool { return !asking.running; }) && asking.terminationStatus == 0);

    for (uint32_t i = 0; i < 256; i++) rv_push(RAVINE_MAC_PREVIEW_CLOSED, i);
    NSTask *refused = asked_to_quit();
    CHECK(wait_for(^bool { return !refused.running; }) && refused.terminationStatus == 1);
    CHECK(ravine_mac_answer_quit(true) == 0 && next_is(RAVINE_MAC_PREVIEW_CLOSED, 0));
    drain();
}

static void test_quit(void) {
    drain();
    for (int quit = 0; quit < 2; quit++) {
        NSTask *asking = start_asking(kAEQuitApplication);
        __block uint64_t arg = 0;
        CHECK(wait_for(^bool { return ravine_mac_poll_event(&arg) == RAVINE_MAC_QUIT; }) && arg == 1);
        CHECK(!wait_up_to(0.2, ^bool { return !asking.running; })); // the answer waits for Ravine's
        CHECK(ravine_mac_answer_quit(quit) == 1 && ravine_mac_answer_quit(quit) == 0);
        CHECK(wait_for(^bool { return !asking.running; }) && asking.terminationStatus == !quit);
    }
    NSTask *clicking = start_asking(kAEReopenApplication);
    CHECK(wait_for(^bool { uint64_t arg; return ravine_mac_poll_event(&arg) == RAVINE_MAC_REOPEN; }));
    CHECK(wait_for(^bool { return !clicking.running; }) && clicking.terminationStatus == 0);
    test_quit_when_full();
}

static void test_window(void) {
    CHECK(ravine_mac_configure_main_window(g_host) == 1 && ravine_mac_configure_main_window(0) == 0);
    [window() layoutIfNeeded];
    NSView *close = [window() standardWindowButton:NSWindowCloseButton];
    CGFloat top = NSHeight(window().frame), center = NSMidY([close convertRect:close.bounds toView:nil]);
    CHECK(top - NSHeight(window().contentLayoutRect) == 40 && fabs(top - center - 20) <= 0.5);
    CHECK([window().frameAutosaveName isEqualToString:@"ravine.main"]);
    // Full screen that fails leaves the toolbar where it was.
    [NSNotificationCenter.defaultCenter postNotificationName:NSWindowWillEnterFullScreenNotification object:window()];
    CHECK(!window().toolbar.visible);
    [NSNotificationCenter.defaultCenter postNotificationName:@UI_MAC_WINDOW_DID_FAIL_TO_ENTER_FULLSCREEN_NOTIFICATION object:window()];
    CHECK(window().toolbar.visible);
    // AppKit lets no click through from the first notice to the one that ends it.
    [NSNotificationCenter.defaultCenter postNotificationName:NSWindowDidExitFullScreenNotification object:window()];
}

// How often a text is in the memory this process holds. `masked` is the text with each byte turned over,
// so that the search does not find itself. A text that runs over the end of a page can be missed.
static int copies_in_memory(const uint8_t *masked, size_t len, size_t stride) {
    int found = 0;
    mach_vm_address_t at = 0;
    mach_vm_size_t size = 0;
    vm_region_basic_info_data_64_t info;
    for (;; at += size) {
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object;
        if (mach_vm_region(mach_task_self(), &at, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &count, &object)) return found;
        // Reading a page that was only reserved would make it real, and gigabytes are reserved.
        for (mach_vm_address_t page = at; (info.protection & 3) == 3 && size < 1u << 30 && page < at + size; page += vm_page_size) {
            int state = 0, shared = 0;
            if (mach_vm_page_query(mach_task_self(), page, &state, &shared) || !(state & VM_PAGE_QUERY_PAGE_PRESENT)) continue;
            for (const uint8_t *p = (const uint8_t *)page; p + len * stride <= (const uint8_t *)page + vm_page_size; p++) {
                size_t i = 0;
                while (i < len && p[i * stride] == (uint8_t)~masked[i]) i++;
                found += i == len;
            }
        }
    }
}

static void type(const uint8_t *masked, size_t len) {
    uint8_t clear[64];
    for (size_t i = 0; i < len; i++) clear[i] = (uint8_t)~masked[i];
    NSString *text = rv_text(clear, len);
    memset_s(clear, sizeof clear, 0, sizeof clear);
    [(NSTextView *)field_of(g_host).currentEditor insertText:text replacementRange:NSMakeRange(NSNotFound, 0)];
    wipe_text(text);
}

struct form { const uint8_t *bytes; size_t len, stride; };

// Types a secret, gives the keyboard back, then takes it: the editor it was typed in belongs to no field by
// then. `text` is the secret in UTF-8 and `forms` are the ways a string can hold it, each turned over.
static void check_nothing_left(const uint8_t *text, size_t len, const struct form *forms, size_t count) {
    uint8_t out[64];
    uint64_t taken = 0;
    @autoreleasepool {
        ravine_mac_secret_focus(g_host);
        type(text, len);
        ravine_mac_secret_resign(g_host);
        CHECK(!field_of(g_host).currentEditor && ravine_mac_secret_take(g_host, out, sizeof out, &taken) == 1 && taken == len);
        bool same = true;
        for (size_t i = 0; i < len; i++) same = same && out[i] == (uint8_t)~text[i];
        CHECK(same);
        memset_s(out, sizeof out, 0, sizeof out);
    }
    for (size_t i = 0; i < count; i++) CHECK(SANITIZED || copies_in_memory(forms[i].bytes, forms[i].len, forms[i].stride) == 0);
}

static void test_secret_let_go(void) {
    uint8_t plain[20];
    for (size_t i = 0; i < sizeof plain; i++) plain[i] = (uint8_t)~("abcdefghijklmnopqrstuvwxyz234567"[arc4random_uniform(32)]);
    check_nothing_left(plain, sizeof plain, (struct form[]){{plain, sizeof plain, 1}, {plain, sizeof plain, 2}}, 2);

    // Every character fits in eight bits and none is ASCII alone: é is E9 in Latin-1 and in the low byte of
    // UTF-16, and 8E in Mac Roman; £ is A3 in all three.
    uint8_t utf8[40], latin[20], roman[20];
    size_t len = 0;
    for (size_t i = 0; i < sizeof latin; i++) {
        bool pound = arc4random_uniform(2);
        latin[i] = (uint8_t)~(pound ? 0xa3 : 0xe9);
        roman[i] = (uint8_t)~(pound ? 0xa3 : 0x8e);
        utf8[len++] = (uint8_t)~(pound ? 0xc2 : 0xc3);
        utf8[len++] = (uint8_t)~(pound ? 0xa3 : 0xa9);
    }
    check_nothing_left(utf8, len, (struct form[]){{utf8, len, 1}, {latin, sizeof latin, 1}, {latin, sizeof latin, 2}, {roman, sizeof roman, 1}}, 4);
}

static void test_secret(void) {
    ravine_mac_secret_show(g_host, 500, 60, 200, 28, true);
    RavineSecretField *field = field_of(g_host);
    NSRect frame = field.frame;
    NSView *root = window().contentView;
    CGFloat top = NSHeight(root.bounds) - NSMaxY(frame);
    CHECK(field.superview == root && top + field.firstBaselineOffsetFromTop == 79 && NSHeight(frame) == field.intrinsicContentSize.height);
    CHECK(NSMinX(frame) + CELL_MARGIN == 500 && NSWidth(frame) - 2 * CELL_MARGIN == 200);
    NSRect was = window().frame;
    [window() setFrame:NSInsetRect(was, -50, -30) display:NO];
    CHECK(NSMinX(field.frame) == NSMinX(frame) + 100 && NSHeight(root.bounds) - NSMaxY(field.frame) == top);
    [window() setFrame:was display:NO];

    drain();
    ravine_mac_secret_focus(g_host);
    CHECK(field.currentEditor && next_is(RAVINE_MAC_SECRET_FOCUS, 1));
    NSTextView *editor = (NSTextView *)field.currentEditor;
    CHECK(!editor.allowsUndo && !editor.richText && !editor.continuousSpellCheckingEnabled && !editor.automaticSpellingCorrectionEnabled);
    CHECK(!editor.automaticTextCompletionEnabled && !editor.automaticTextReplacementEnabled);

    uint8_t masked[40], out[64];
    uint64_t len = 0;
    for (size_t i = 0; i < sizeof masked; i++) masked[i] = (uint8_t)~("abcdefghijklmnopqrstuvwxyz234567"[arc4random_uniform(32)]);
    // Typed, let go of, taken up again and typed on: the text has been in the field and in its editor.
    @autoreleasepool {
        type(masked, 20);
        CHECK(SANITIZED || copies_in_memory(masked, 20, 1) + copies_in_memory(masked, 20, 2) > 0); // the search finds what is there
        ravine_mac_secret_resign(g_host);
        CHECK(!field.currentEditor && [window().firstResponder isKindOfClass:NSClassFromString(@"UiMetalView")]);
        ravine_mac_secret_focus(g_host);
        editor = (NSTextView *)field.currentEditor;
        editor.selectedRange = NSMakeRange(editor.textStorage.length, 0);
        type(masked + 20, 20);
        CHECK(!editor.undoManager.canUndo);
        CHECK(ravine_mac_secret_take(g_host, out, sizeof out, &len) == 1 && len == 40);
        bool same = true;
        for (size_t i = 0; i < 40; i++) same = same && out[i] == (uint8_t)~masked[i];
        CHECK(same && editor.string.length == 0 && field.stringValue.length == 0);
        memset_s(out, sizeof out, 0, sizeof out);
    }
    CHECK(SANITIZED || (copies_in_memory(masked, 20, 1) == 0 && copies_in_memory(masked, 20, 2) == 0));
    CHECK(ravine_mac_secret_take(g_host, out, sizeof out, &len) == 0 && len == 0);

    // Taken once the keyboard is elsewhere: the cell's own string is overwritten, whoever else holds it.
    type(masked, 40);
    ravine_mac_secret_resign(g_host);
    NSString *held = [field.cell objectValue];
    CHECK(held.length == 40 && ravine_mac_secret_take(g_host, out, sizeof out, &len) == 1 && len == 40);
    for (NSUInteger i = 0; i < 40; i++) CHECK([held characterAtIndex:i] == 0);
    memset_s(out, sizeof out, 0, sizeof out);
    test_secret_let_go();
    NSString *constant = @"a constant cannot be written", *wide = @"é constant";
    wipe_text(constant);
    wipe_text(wide);
    wipe_text((id)@5);
    CHECK([constant characterAtIndex:0] == 'a' && [wide characterAtIndex:0] == 0xe9);
    ravine_mac_secret_focus(g_host);
    editor = (NSTextView *)field.currentEditor;

    // Too long for the caller: nothing is handed over, and the field is emptied all the same.
    drain();
    type(masked, 40);
    CHECK(ravine_mac_secret_take(g_host, out, 10, &len) == 0 && len == 0 && out[0] == 0 && editor.string.length == 0);

    [editor insertText:@"line\n" replacementRange:NSMakeRange(NSNotFound, 0)];
    CHECK([editor.string isEqualToString:@"line"] && next_is(RAVINE_MAC_NONE, 0));
    [editor insertText:@"two\nlines" replacementRange:NSMakeRange(NSNotFound, 0)];
    CHECK([editor.string isEqualToString:@"line"] && next_is(RAVINE_MAC_SECRET_LINES, 0));
    [editor doCommandBySelector:@selector(insertNewline:)];
    [editor doCommandBySelector:@selector(cancelOperation:)];
    CHECK(next_is(RAVINE_MAC_SECRET_KEY, 13) && next_is(RAVINE_MAC_SECRET_KEY, 27) && field.currentEditor);
    [editor doCommandBySelector:@selector(insertTab:)];
    CHECK(!field.currentEditor && next_is(RAVINE_MAC_SECRET_FOCUS, 0) && next_is(RAVINE_MAC_SECRET_KEY, 9));

    // Programmatic and AX value writes strip a single trailing line ending and reject multi-line values.
    field.stringValue = @"prog-secret\r\n";
    CHECK(next_is(RAVINE_MAC_NONE, 0));
    CHECK(ravine_mac_secret_take(g_host, out, sizeof out, &len) == 1 && len == 11 && memcmp(out, "prog-secret", 11) == 0);
    memset_s(out, sizeof out, 0, sizeof out);
    field.stringValue = @"bad\nmulti";
    CHECK(next_is(RAVINE_MAC_SECRET_LINES, 0));
    CHECK(ravine_mac_secret_take(g_host, out, sizeof out, &len) == 0 && len == 0);
    [field setAccessibilityValue:@"ax-secret\n"];
    CHECK(next_is(RAVINE_MAC_NONE, 0));
    CHECK(ravine_mac_secret_take(g_host, out, sizeof out, &len) == 1 && len == 9 && memcmp(out, "ax-secret", 9) == 0);
    memset_s(out, sizeof out, 0, sizeof out);
    [field setAccessibilityValue:@"ax\nmulti"];
    CHECK(next_is(RAVINE_MAC_SECRET_LINES, 0));
    CHECK(ravine_mac_secret_take(g_host, out, sizeof out, &len) == 0 && len == 0);

    ravine_mac_secret_hide(g_host);
    CHECK(!field_of(g_host) && field.stringValue.length == 0);
    ravine_mac_secret_hide(g_host);
    CHECK(ravine_mac_secret_take(g_host, out, sizeof out, &len) == 0);
    CHECK(ravine_mac_secret_take(g_host, NULL, 0, NULL) == 0);
}

static uint32_t srgb_hex(NSColor *color) {
    NSColor *c = [color colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    if (!c) return 0xffffffffu;
    uint32_t r = (uint32_t)lround(c.redComponent * 255.0);
    uint32_t g = (uint32_t)lround(c.greenComponent * 255.0);
    uint32_t b = (uint32_t)lround(c.blueComponent * 255.0);
    return (r << 16) | (g << 8) | b;
}

static uint32_t shown_hex(NSView *view, NSColor *color) {
    __block uint32_t hex = 0;
    [view.effectiveAppearance performAsCurrentDrawingAppearance:^{ hex = srgb_hex(color); }];
    return hex;
}

// Where the ink of a picture at two pixels a point lies, in pixels, how far its strongest pixel is from the ground, and
// how much there is.
typedef struct { int left, top, right, bottom, most; long sum; } Ink;
static Ink ink_in(int w, int h, int (^away)(int x, int y)) {
    Ink ink = {w, h, 0, 0, 0, 0};
    for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
        int d = away(x, y);
        ink.sum += d;
        ink.most = MAX(ink.most, d);
        if (d > 24) ink.left = MIN(ink.left, x), ink.right = MAX(ink.right, x), ink.top = MIN(ink.top, y), ink.bottom = MAX(ink.bottom, y);
    }
    return ink;
}

// The words that stand in the empty field are, to the pixel, where Blood sets those of the fields beside it, in the
// same color and as heavy.
static void test_secret_placeholder(void) {
    static Shot shot;
    enum { X = 10, Y = 16, TALL = 28, WIDE = 180, DOWN = 60, FACE = 16 };
    const char *words = "Paste the value";
    bool hc = NSWorkspace.sharedWorkspace.accessibilityDisplayShouldIncreaseContrast;
    uint64_t canvas = open_canvas();
    CHECK(blood_ui_font(canvas, FACE, (const uint8_t *)"IBM Plex Sans", 13, 0) == 1);
    for (int i = 0; i < 6; i++) {
        bool dark = i % 2;
        float part = (float)(i / 2) * 0.25f;
        // Both put a baseline on a pixel of their own window. This one draws at two pixels a point.
        if (part > 0 && window().backingScaleFactor != 2) break;
        uint32_t ink3 = dark ? (hc ? 0xb4bbc8 : 0x848c9b) : (hc ? 0x3f4654 : 0x5c6472);
        int ground = dark ? 0x0c : 0xeb;
        QuadInst well = quad(0, 0, SHOT_W, SHOT_H, 0, 0, 0, linear((float)ground), 0);
        TextRun run = {.rect = {X, Y + part, WIDE, TALL}, .byte_len = (uint32_t)strlen(words), .size_milli = 13 * 16, .face = FACE,
            .align = dark ? UI_RUN_ON_DARK : UI_RUN_ON_LIGHT, .rgba = {ink3 >> 16 & 255, ink3 >> 8 & 255, ink3 & 255, 255}};
        blood_ui_present_frame(canvas, &well, 1, 0, 0, 0, 0, &run, 1, (const uint8_t *)words, strlen(words), 0, 0, 0, 0, 0, 0, 2 | UI_PRESENT_OFFSCREEN, 0);
        CHECK(blood_ui_read_pixels(canvas, &shot.at[0][0][0], sizeof shot) == sizeof shot);
        Ink blood = ink_in(SHOT_W * 2, SHOT_H * 2, ^(int x, int y) { return abs(shot.at[y][x][1] - ground); });

        ravine_mac_secret_show(g_host, X, DOWN + part, WIDE, TALL, dark);
        RavineSecretField *field = field_of(g_host);
        NSDictionary *look = [field.placeholderAttributedString attributesAtIndex:0 effectiveRange:NULL];
        CHECK([field.placeholderAttributedString.string isEqualToString:@(words)] && shown_hex(field, look[NSForegroundColorAttributeName]) == ink3);
        CHECK([[look[NSFontAttributeName] fontName] isEqualToString:@"IBMPlexSans-Regular"] && [look[NSFontAttributeName] pointSize] == 13);
        int w = (int)NSWidth(field.frame) * 2, h = (int)NSHeight(field.frame) * 2;
        NSBitmapImageRep *drawn = [[[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:w pixelsHigh:h bitsPerSample:8
            samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSCalibratedRGBColorSpace bytesPerRow:w * 4 bitsPerPixel:32]
            bitmapImageRepByRetaggingWithColorSpace:NSColorSpace.sRGBColorSpace];
        drawn.size = field.bounds.size;
        [field cacheDisplayInRect:field.bounds toBitmapImageRep:drawn];
        const uint8_t *px = drawn.bitmapData;
        Ink ours = ink_in(w, h, ^(int x, int y) {
            const uint8_t *p = px + (y * w + x) * 4;
            return abs(p[1] + ground * (255 - p[3]) / 255 - ground);
        });
        // From the box's corner in the window to its corner on the canvas.
        CGFloat top = NSHeight(window().contentView.bounds) - NSMaxY(field.frame);
        int across = (int)lround(NSMinX(field.frame) * 2), down = (int)lround((top - DOWN + Y) * 2);
        CHECK(blood.right > blood.left && ours.left + across == blood.left && ours.right + across == blood.right);
        CHECK(ours.top + down == blood.top && ours.bottom + down == blood.bottom);
        CHECK(abs(ours.most - blood.most) <= 2);
        CHECK(labs(ours.sum - blood.sum) * 100 <= blood.sum * 4);
        ravine_mac_secret_hide(g_host);
    }
    blood_ui_close(canvas);
}

// A secret nobody took goes with the window it was typed in, however that closes, and when the app hides.
static void test_secret_window_goes(void) {
    enum { CLOSES, CLOSES_WITHOUT_KEYBOARD, CLOSED_BY_BLOOD, APP_HIDES, WAYS };
    uint64_t main_host = g_host;
    for (int way = 0; way < WAYS; way++) {
        uint8_t masked[20];
        for (size_t i = 0; i < sizeof masked; i++) masked[i] = (uint8_t)~("abcdefghijklmnopqrstuvwxyz234567"[arc4random_uniform(32)]);
        g_host = blood_ui_open(500, 300, (const uint8_t *)"goes", 4, UI_WINDOW_STANDARD | UI_WINDOW_START_HIDDEN);
        @autoreleasepool {
            ravine_mac_secret_show(g_host, 200, 60, 200, 28, true);
            ravine_mac_secret_focus(g_host);
            type(masked, sizeof masked);
            RavineSecretField *field = field_of(g_host);
            NSTextView *editor = (NSTextView *)field.currentEditor;
            CHECK(editor.textStorage.length == sizeof masked);
            if (way == CLOSES_WITHOUT_KEYBOARD) {
                ravine_mac_secret_resign(g_host);
                CHECK([[field.cell objectValue] length] == sizeof masked);
            }
            CHECK(SANITIZED || copies_in_memory(masked, sizeof masked, 1) + copies_in_memory(masked, sizeof masked, 2) > 0);
            if (way == APP_HIDES) [NSNotificationCenter.defaultCenter postNotificationName:NSApplicationWillHideNotification object:NSApp];
            else if (way == CLOSED_BY_BLOOD) blood_ui_close(g_host);
            else [window() close];
            CHECK(editor.textStorage.length == 0 && [[field.cell objectValue] length] == 0);
        }
        int left = SANITIZED ? 0 : copies_in_memory(masked, sizeof masked, 1) + copies_in_memory(masked, sizeof masked, 2);
        if (left) printf("  way %d: %d copies left\n", way, left);
        CHECK(left == 0);
        if (way != CLOSED_BY_BLOOD) blood_ui_close(g_host);
    }
    g_host = main_host;
    drain();
}

static void draw(NSView *view) {
    [view cacheDisplayInRect:view.bounds toBitmapImageRep:[view bitmapImageRepForCachingDisplayInRect:view.bounds]];
}

static uint32_t token_hex(NSTextView *view, NSString *needle) {
    NSRange at = [view.string rangeOfString:needle];
    if (at.location == NSNotFound) return 0xffffffffu;
    NSColor *col = [view.textStorage attribute:NSForegroundColorAttributeName atIndex:at.location effectiveRange:NULL];
    return srgb_hex(col);
}

static void test_pane(void) {
    NSMutableString *log = [NSMutableString new];
    for (int i = 0; i < 400; i++) [log appendFormat:@"{\"line\": %d, \"text\": \"%@\"}\n", i, [@"" stringByPaddingToLength:300 withString:@"wide " startingAtIndex:0]];
    const uint8_t *text = (const uint8_t *)log.UTF8String;
    ravine_mac_text_pane_show(g_host, 440, 100, 340, 400, text, log.length, true, true);
    Class kind = NSClassFromString(@"RavineTextPane");
    NSScrollView *pane = rv_overlay(g_host, kind);
    NSTextView *view = pane.documentView;
    CHECK([view.string isEqualToString:log] && !view.editable && view.selectable && view.usesFindBar);
    CHECK([view.font.familyName isEqualToString:@"IBM Plex Mono"]);
    // Live-resize safety: anchored bottom-right (NSViewMinXMargin | NSViewMaxYMargin), never NSViewHeightSizable.
    CHECK(pane.autoresizingMask == (NSViewMinXMargin | NSViewMaxYMargin));
    NSRect was_win = window().frame;
    CGFloat x_before = NSMinX(pane.frame), y_before = NSMinY(pane.frame), h_before = NSHeight(pane.frame);
    [window() setFrame:NSMakeRect(NSMinX(was_win), NSMinY(was_win), NSWidth(was_win) + 60, NSHeight(was_win) + 120) display:NO];
    CHECK(NSHeight(pane.frame) == h_before && NSMinY(pane.frame) == y_before && NSMinX(pane.frame) == x_before + 60);
    [window() setFrame:was_win display:NO];
    draw(pane);
    CHECK(NSWidth(view.frame) > 1000 && NSHeight(view.frame) > 4000);
    view.selectedRange = NSMakeRange(5, 7);
    ravine_mac_text_pane_show(g_host, 440, 120, 340, 380, text, log.length, true, true);
    CHECK(NSEqualRanges(view.selectedRange, NSMakeRange(5, 7)) && NSHeight(pane.frame) == 380);

    // The same text, wrapped now, is no wider than the pane.
    ravine_mac_text_pane_show(g_host, 440, 100, 340, 400, text, log.length, false, true);
    CHECK(NSWidth(view.frame) <= pane.contentSize.width);

    ravine_mac_text_pane_show(g_host, 440, 100, 340, 400, (const uint8_t *)"cut \xe2\x82", 6, false, false);
    CHECK(rv_overlay(g_host, kind) == pane && [view.string hasPrefix:@"cut "] && view.textContainer.widthTracksTextView);
    draw(pane);
    CHECK(NSWidth(view.frame) <= 340 && [view.font.familyName isEqualToString:@"IBM Plex Sans"]);
    drain();
    [window() makeFirstResponder:view];
    [view performTextFinderAction:[menu(@"Edit") itemWithTitle:@"Find…"]];
    CHECK(pane.findBarVisible);
    // Any part of the find bar gives the keyboard back, not only its text.
    NSView *part = [[NSButton alloc] initWithFrame:NSMakeRect(0, 0, 10, 10)];
    [pane.findBarView addSubview:part];
    method_setImplementation(class_getInstanceMethod(NSButton.class, @selector(acceptsFirstResponder)), imp_implementationWithBlock(^BOOL(id self) { (void)self; return YES; }));
    CHECK([window() makeFirstResponder:part] && window().firstResponder == part);
    ravine_mac_secret_resign(g_host);
    CHECK([window().firstResponder isKindOfClass:NSClassFromString(@"UiMetalView")]);
    [part removeFromSuperview];
    [window() makeFirstResponder:view];
    [view doCommandBySelector:@selector(cancelOperation:)];
    CHECK(next_is(RAVINE_MAC_PANE_KEY, 27) && window().firstResponder != view);
    [window() makeFirstResponder:view];
    ravine_mac_secret_resign(g_host);
    CHECK(window().firstResponder != view);
    ravine_mac_text_pane_hide(g_host);
    ravine_mac_text_pane_hide(g_host);
    CHECK(!rv_overlay(g_host, kind));
    ravine_mac_text_pane_show(0, 440, 100, 340, 400, text, log.length, true, true);
    ravine_mac_text_pane_show(g_host, 440, 100, 340, 400, NULL, 9, true, true);
    CHECK([((NSTextView *)((NSScrollView *)rv_overlay(g_host, kind)).documentView).string isEqualToString:@""]);
    ravine_mac_text_pane_hide(g_host);
}

// The color `color` is in the light or the dark look `view` was put in.
static void test_pane_is_opaque(void) {
    Class kind = NSClassFromString(@"RavineTextPane");
    const uint32_t styles[] = { RAVINE_MAC_PANE_WRAP, RAVINE_MAC_PANE_MONO, RAVINE_MAC_PANE_JSON };
    for (size_t s = 0; s < 3; s++) {
        for (uint32_t dark = 0; dark < 2; dark++) {
            ravine_mac_text_pane_show_styled(g_host, 440, 100, 340, 400, (const uint8_t *)"{}", 2, dark, styles[s]);
            NSScrollView *pane = rv_overlay(g_host, kind);
            NSTextView *view = pane.documentView;
            CHECK(pane.drawsBackground && view.drawsBackground && pane.alphaValue == 1.0);
            CHECK(shown_hex(pane, pane.backgroundColor) == (dark ? 0x0B0C0E : 0xEAEBE8));
            CHECK(shown_hex(view, view.backgroundColor) == (dark ? 0x0B0C0E : 0xEAEBE8));
        }
    }
    ravine_mac_text_pane_hide(g_host);
}

static void test_pane_json_highlight(void) {
    Class kind = NSClassFromString(@"RavineTextPane");
    const char *sample = "{\"key\":\"val\\\"q\",\"num\":-42.5e2,\"ok\":true,\"no\":false,\"nil\":null,\"arr\":[1,2]}";
    size_t slen = strlen(sample);
    bool hc = NSWorkspace.sharedWorkspace.accessibilityDisplayShouldIncreaseContrast;
    uint32_t dark_punct = hc ? 0xB4BBC8 : 0xA1A8B5;
    uint32_t light_punct = hc ? 0x3F4654 : 0x525965;

    // Dark JSON palette (Palette.swift: ink2=A1A8B5/HC B4BBC8, synFn=93C5FD, synStr=86EFAC, synNum=FDBA74, synKw=F9A8D4).
    ravine_mac_text_pane_show_styled(g_host, 440, 100, 340, 400, (const uint8_t *)sample, slen, 1, RAVINE_MAC_PANE_JSON);
    NSScrollView *pane = rv_overlay(g_host, kind);
    NSTextView *view = pane.documentView;
    CHECK(pane != nil && pane.autoresizingMask == (NSViewMinXMargin | NSViewMaxYMargin));
    CHECK(view.richText && [view.font.familyName isEqualToString:@"IBM Plex Mono"]);
    CHECK([view.writablePasteboardTypes isEqual:@[NSPasteboardTypeString]]);
    CHECK(token_hex(view, @"{") == dark_punct);
    CHECK(token_hex(view, @"\"key\"") == 0x93C5FD);
    CHECK(token_hex(view, @"\"val\\\"q\"") == 0x86EFAC);
    CHECK(token_hex(view, @"-42.5e2") == 0xFDBA74);
    CHECK(token_hex(view, @"true") == 0xF9A8D4);
    CHECK(token_hex(view, @"false") == 0xF9A8D4);
    CHECK(token_hex(view, @"null") == 0xF9A8D4);

    // Light JSON palette (ink2=525965/HC 3F4654, synFn=1A46C4, synStr=15603A, synNum=9A3412, synKw=9D174D), preserving selection.
    view.selectedRange = NSMakeRange(2, 3);
    ravine_mac_text_pane_show_styled(g_host, 440, 100, 340, 400, (const uint8_t *)sample, slen, 0, RAVINE_MAC_PANE_JSON);
    CHECK(NSEqualRanges(view.selectedRange, NSMakeRange(2, 3)));
    CHECK(token_hex(view, @"{") == light_punct);
    CHECK(token_hex(view, @"\"key\"") == 0x1A46C4);
    CHECK(token_hex(view, @"\"val\\\"q\"") == 0x15603A);
    CHECK(token_hex(view, @"-42.5e2") == 0x9A3412);
    CHECK(token_hex(view, @"true") == 0x9D174D);
    CHECK(token_hex(view, @"false") == 0x9D174D);
    CHECK(token_hex(view, @"null") == 0x9D174D);

    // UTF-16 surrogate pairs / emoji / ZWJ sequences, escaped backslashes/quotes/unicode, colons inside URLs,
    // and truncated JSON with trailing lone backslash.
    const char *tricky = "{\"🔑\":\"🚀👨\u200d👩\u200d👧\u200d👦\",\"bs\":\"a\\\\b\",\"u\":\"http://a:80\",\"esc\":\"\\u00e9\"}";
    ravine_mac_text_pane_show_styled(g_host, 440, 100, 340, 400, (const uint8_t *)tricky, strlen(tricky), 1, RAVINE_MAC_PANE_JSON);
    CHECK(token_hex(view, @"\"🔑\"") == 0x93C5FD);
    CHECK(token_hex(view, @"\"🚀") == 0x86EFAC);
    CHECK(token_hex(view, @"\"bs\"") == 0x93C5FD);
    CHECK(token_hex(view, @"\"a\\\\b\"") == 0x86EFAC);
    CHECK(token_hex(view, @"\"u\"") == 0x93C5FD);
    CHECK(token_hex(view, @"\"http://a:80\"") == 0x86EFAC);
    CHECK(token_hex(view, @"\"esc\"") == 0x93C5FD);
    CHECK(token_hex(view, @"\"\\u00e9\"") == 0x86EFAC);

    const char *trunc = "{\"a\":\"unterminated\\";
    ravine_mac_text_pane_show_styled(g_host, 440, 100, 340, 400, (const uint8_t *)trunc, strlen(trunc), 1, RAVINE_MAC_PANE_JSON);
    CHECK(view.richText && token_hex(view, @"\"a\"") == 0x93C5FD && token_hex(view, @"\"unterminated") == 0x86EFAC);

    // Switching the same text from JSON to plain mono (style 1) clears EVERY syntax color attribute across textStorage.
    ravine_mac_text_pane_show_styled(g_host, 440, 100, 340, 400, (const uint8_t *)sample, slen, 1, RAVINE_MAC_PANE_JSON);
    CHECK(view.richText && token_hex(view, @"\"key\"") == 0x93C5FD);
    ravine_mac_text_pane_show_styled(g_host, 440, 100, 340, 400, (const uint8_t *)sample, slen, 1, RAVINE_MAC_PANE_MONO);
    CHECK(!view.richText && [view.font.familyName isEqualToString:@"IBM Plex Mono"]);
    __block NSUInteger color_runs = 0;
    [view.textStorage enumerateAttribute:NSForegroundColorAttributeName inRange:NSMakeRange(0, view.textStorage.length) options:0
        usingBlock:^(id val, NSRange range, BOOL *stop) { (void)val, (void)range, (void)stop; color_runs++; }];
    CHECK(color_runs == 1);
    CHECK(token_hex(view, @"\"key\"") != 0x93C5FD && token_hex(view, @"true") != 0xF9A8D4);

    // Exact 16 KiB boundary (16384 bytes) highlights; 16385 bytes falls back cleanly to plain mono.
    NSMutableString *exact = [NSMutableString stringWithString:@"{\"k\":\""];
    while (exact.length < 16384 - 2) [exact appendString:@"a"];
    [exact appendString:@"\"}"];
    CHECK(exact.length == 16384);
    ravine_mac_text_pane_show_styled(g_host, 440, 100, 340, 400, (const uint8_t *)exact.UTF8String, exact.length, 1, RAVINE_MAC_PANE_JSON);
    CHECK(view.richText && token_hex(view, @"\"k\"") == 0x93C5FD && token_hex(view, @"\"aaa") == 0x86EFAC);

    NSMutableString *over = [NSMutableString stringWithString:@"{\"k\":\""];
    while (over.length < 16385 - 2) [over appendString:@"a"];
    [over appendString:@"\"}"];
    CHECK(over.length == 16385);
    ravine_mac_text_pane_show_styled(g_host, 440, 100, 340, 400, (const uint8_t *)over.UTF8String, over.length, 1, RAVINE_MAC_PANE_JSON);
    CHECK(!view.richText && [view.font.familyName isEqualToString:@"IBM Plex Mono"] && view.horizontallyResizable);

    // Real [view copy:nil] into a private pasteboard (never generalPasteboard) writes exact plain text
    // and ZERO RTF/RTFD in all three styles: JSON, MONO, and WRAP.
    {
        NSPasteboard *priv = [NSPasteboard pasteboardWithUniqueName];
        Method gp = class_getClassMethod(NSPasteboard.class, @selector(generalPasteboard));
        IMP orig_gp = method_getImplementation(gp);
        uint32_t styles[3] = { RAVINE_MAC_PANE_JSON, RAVINE_MAC_PANE_MONO, RAVINE_MAC_PANE_WRAP };
        for (int s = 0; s < 3; s++) {
            ravine_mac_text_pane_show_styled(g_host, 440, 100, 340, 400, (const uint8_t *)sample, slen, 1, styles[s]);
            NSRange sel = [view.string rangeOfString:@"\"key\":\"val\\\"q\""];
            CHECK(sel.location != NSNotFound);
            view.selectedRange = sel;
            [priv clearContents];
            method_setImplementation(gp, imp_implementationWithBlock(^NSPasteboard *(id cls) { (void)cls; return priv; }));
            [view copy:nil];
            method_setImplementation(gp, orig_gp);
            NSString *copied = [priv stringForType:NSPasteboardTypeString];
            CHECK([copied isEqualToString:@"\"key\":\"val\\\"q\""]);
            CHECK([priv dataForType:NSPasteboardTypeRTF] == nil && [priv dataForType:NSPasteboardTypeRTFD] == nil);
        }
        [priv releaseGlobally];
    }

    ravine_mac_text_pane_hide(g_host);
}

static NSStatusItem *status_item(void) {
    for (NSWindow *it in NSApp.windows) {
        NSStatusItem *of = [it.className isEqualToString:@"NSStatusBarWindow"] ? [it valueForKey:@"statusItem"] : nil;
        if (of) return of;
    }
    return nil;
}

// Has the menu bar item do what it does, for the event that `type` in `in` is.
static void press_item(NSEventType type, NSWindow *in) {
    NSPoint at = NSMakePoint(NSWidth(in.frame) / 2, NSHeight(in.frame) / 2);
    NSEvent *event = type == NSEventTypeKeyDown
        ? [NSEvent keyEventWithType:type location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:in.windowNumber context:nil
              characters:@" " charactersIgnoringModifiers:@" " isARepeat:NO keyCode:49]
        : [NSEvent mouseEventWithType:type location:at modifierFlags:0 timestamp:0 windowNumber:in.windowNumber context:nil
              eventNumber:0 clickCount:1 pressure:1];
    [NSApp postEvent:event atStart:YES];
    CHECK([NSApp nextEventMatchingMask:NSEventMaskFromType(type) untilDate:nil inMode:NSDefaultRunLoopMode dequeue:YES] != nil);
    CHECK(NSApp.currentEvent.window == in);
    drain();
    NSStatusBarButton *button = status_item().button;
    ((void (*)(id, SEL, id))[button.target methodForSelector:button.action])(button.target, button.action, button);
    CHECK(next_is(RAVINE_MAC_STATUS_ITEM, 0));
}

// The deck's window, as Blood opens it: hidden until it is placed.
static uint64_t open_deck(void) {
    uint64_t host = blood_ui_open(340, 460, (const uint8_t *)"deck", 4, UI_WINDOW_FLOATING_PANEL | UI_WINDOW_START_HIDDEN);
    ((__bridge NSWindow *)blood_mac_nswindow(host)).alphaValue = 0;
    return host;
}

static void test_deck(void) {
    ravine_mac_set_status_item(3, true);
    uint64_t host = open_deck();
    NSWindow *deck = (__bridge NSWindow *)blood_mac_nswindow(host);
    CHECK(ravine_mac_configure_deck(host) == 1 && ravine_mac_configure_deck(0) == 0);
    CHECK(deck.contentView.layer.cornerRadius == 10 && deck.contentView.layer.masksToBounds);
    // Over every app's windows, on every Space and beside a full-screen one, and left out of ⌘`.
    CHECK(deck.level == NSPopUpMenuWindowLevel);
    CHECK(deck.collectionBehavior == (NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorIgnoresCycle));
    blood_ui_close(host);
    NSStatusBarButton *button = status_item().button;
    CHECK([button.title isEqualToString:@"3"] && button.image.template && !button.appearsDisabled);
    NSBitmapImageRep *drawn = [[NSBitmapImageRep alloc] initWithData:button.image.TIFFRepresentation];
    CHECK([drawn colorAtX:drawn.pixelsWide / 4 y:drawn.pixelsHigh / 2].alphaComponent > 0.9);
    CHECK([drawn colorAtX:0 y:0].alphaComponent < 0.1);
    drain();
    [button performClick:nil];
    CHECK(next_is(RAVINE_MAC_STATUS_ITEM, 0));
    ravine_mac_set_status_item(0, false);
    CHECK(button.title.length == 0 && button.appearsDisabled);
}

// The monitors that wait for the button of a mouse to go down: whether each hears of other apps, and what it does.
// AppKit has some of its own, for other events.
enum { ANY_BUTTON = NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskOtherMouseDown };
static NSMutableArray<NSDictionary *> *g_monitors;
static int g_removed_twice;

static void follow_monitors(void) {
    if (g_monitors) return;
    g_monitors = [NSMutableArray new];
    for (NSNumber *global in @[@NO, @YES]) {
        SEL name = global.boolValue ? @selector(addGlobalMonitorForEventsMatchingMask:handler:) : @selector(addLocalMonitorForEventsMatchingMask:handler:);
        Method method = class_getClassMethod(NSEvent.class, name);
        id (*add)(id, SEL, NSEventMask, id) = (id (*)(id, SEL, NSEventMask, id))method_getImplementation(method);
        method_setImplementation(method, imp_implementationWithBlock(^id(id self, NSEventMask mask, id heard) {
            id monitor = add(self, name, mask, heard);
            if (monitor && mask == ANY_BUTTON) [g_monitors addObject:@{@"monitor": monitor, @"global": global, @"heard": heard}];
            return monitor;
        }));
    }
    NSMutableArray *gone = [NSMutableArray new]; // kept, so that none made later has the address of one
    Method method = class_getClassMethod(NSEvent.class, @selector(removeMonitor:));
    void (*drop)(id, SEL, id) = (void (*)(id, SEL, id))method_getImplementation(method);
    method_setImplementation(method, imp_implementationWithBlock(^(id self, id monitor) {
        NSUInteger at = [g_monitors indexOfObjectPassingTest:^BOOL(NSDictionary *one, NSUInteger i, BOOL *stop) {
            (void)i, (void)stop;
            return one[@"monitor"] == monitor;
        }];
        if (at != NSNotFound) {
            [g_monitors removeObjectAtIndex:at];
            [gone addObject:monitor];
        } else if ([gone containsObject:monitor]) {
            g_removed_twice++;
        }
        drop(self, @selector(removeMonitor:), monitor);
    }));
}

static NSEvent *click(NSEventType type, NSWindow *in, NSPoint at) {
    return [NSEvent mouseEventWithType:type location:at modifierFlags:0 timestamp:0 windowNumber:in.windowNumber context:nil eventNumber:0 clickCount:1 pressure:1];
}

// A click on another app at this place of the screen.
static void click_elsewhere(NSPoint at) {
    for (NSDictionary *one in g_monitors.copy) {
        if ([one[@"global"] boolValue]) ((void (^)(NSEvent *))one[@"heard"])(click(NSEventTypeLeftMouseDown, nil, at));
    }
}

// A click on a window of Ravine's own, in that window's points. Says whether it goes on to the window.
static bool own_click(NSEventType type, NSWindow *in, NSPoint at) {
    NSEvent *event = click(type, in, at), *left = nil;
    for (NSDictionary *one in g_monitors.copy) {
        if (![one[@"global"] boolValue]) left = ((NSEvent *(^)(NSEvent *))one[@"heard"])(event);
    }
    return left == event;
}

static NSPoint middle_of(NSRect r) { return NSMakePoint(NSMidX(r), NSMidY(r)); }
static NSPoint beside(NSWindow *deck) { return NSMakePoint(NSMinX(deck.frame) - 20, NSMidY(deck.frame)); }

// Says whether Blood hears that its window was closed: event 10 of ui_host_abi.h.
static bool has_closed(uint64_t host) {
    HostEvent events[64];
    bool closed = false;
    for (int turn = 0; turn < 20 && !closed; turn++) {
        uint64_t n = blood_ui_poll(host, 10, events, 64);
        for (uint64_t i = 0; i < n; i++) closed = closed || events[i].kind == 10;
    }
    return closed;
}

// Two monitors watch for a click outside the deck for as long as it is on screen, and none does once it is not,
// however it goes. Blood is not asked for events while the deck is shown, so that no click of a person is heard.
static void test_deck_outside_click(void) {
    follow_monitors();
    ravine_mac_set_status_item(0, true);
    NSWindow *item = status_item().button.window;
    CHECK(wait_for(^bool { return !NSIsEmptyRect(item.frame); })); // it has no height until it is laid out
    uint64_t host = open_deck();
    NSWindow *deck = (__bridge NSWindow *)blood_mac_nswindow(host);
    ravine_mac_configure_deck(host);
    CHECK(g_monitors.count == 0);
    [deck orderFrontRegardless];
    CHECK(deck.visible && g_monitors.count == 2);
    CHECK([[NSSet setWithArray:[g_monitors valueForKey:@"global"]] isEqual:[NSSet setWithObjects:@NO, @YES, nil]]);
    ravine_mac_configure_deck(host);
    ravine_mac_configure_deck(host);
    CHECK(g_monitors.count == 2);
    [deck orderOut:nil];
    CHECK(g_monitors.count == 0);
    [deck orderFrontRegardless];
    CHECK(g_monitors.count == 2);

    // A click in the deck leaves it, and so does one on the menu bar item, which puts it away itself. The item has a
    // window for each display.
    click_elsewhere(middle_of(deck.frame));
    click_elsewhere(middle_of(item.frame));
    [NSApp sendEvent:click(NSEventTypeLeftMouseDown, nil, middle_of(deck.frame))];
    CHECK(deck.visible && g_monitors.count == 2);
    for (NSWindow *it in NSApp.windows) if ([it isKindOfClass:item.class]) own_click(NSEventTypeLeftMouseDown, it, NSMakePoint(5, 5));
    CHECK(deck.visible && g_monitors.count == 2);
    click_elsewhere(beside(deck));
    CHECK(!deck.visible && g_monitors.count == 0);
    CHECK(has_closed(host)); // Shell.on_close hears of it
    blood_ui_close(host);

    // One in another window of Ravine, given in that window's own points, puts it away too, and goes on to it.
    static const NSEventType buttons[] = {NSEventTypeLeftMouseDown, NSEventTypeRightMouseDown, NSEventTypeOtherMouseDown};
    for (int button = 0; button < 3; button++) {
        host = open_deck();
        deck = (__bridge NSWindow *)blood_mac_nswindow(host);
        ravine_mac_configure_deck(host);
        [deck orderFrontRegardless];
        CHECK(own_click(buttons[button], window(), [window() convertPointFromScreen:middle_of(deck.frame)]) && deck.visible);
        CHECK(own_click(buttons[button], window(), [window() convertPointFromScreen:beside(deck)]) && !deck.visible);
        CHECK(g_monitors.count == 0);
        blood_ui_close(host);
    }

    // Opened and closed again and again: by a click that AppKit hands out, by AppKit itself, by Blood before it ever
    // shows, and by Blood with another in its place.
    for (int turn = 0; turn < 12; turn++) {
        host = open_deck();
        deck = (__bridge NSWindow *)blood_mac_nswindow(host);
        ravine_mac_configure_deck(host);
        if (turn % 4 != 2) [deck orderFrontRegardless];
        CHECK(g_monitors.count == (turn % 4 != 2 ? 2 : 0));
        uint64_t next = 0;
        if (turn % 4 == 0) {
            [NSApp sendEvent:click(NSEventTypeLeftMouseDown, nil, beside(deck))];
            CHECK(!deck.visible);
        }
        if (turn % 4 == 1) [deck close];
        if (turn % 4 == 3) {
            next = open_deck();
            ravine_mac_configure_deck(next);
            CHECK(g_monitors.count == 0);
            [(__bridge NSWindow *)blood_mac_nswindow(next) orderFrontRegardless];
            CHECK(g_monitors.count == 2);
        }
        blood_ui_close(host);
        CHECK(g_monitors.count == (next ? 2 : 0));
        if (next) blood_ui_close(next);
        CHECK(g_monitors.count == 0);
    }
    CHECK(g_removed_twice == 0);

    // ⌘H (NSApplicationWillHideNotification) closes the deck and tears down click monitors cleanly.
    host = open_deck();
    deck = (__bridge NSWindow *)blood_mac_nswindow(host);
    CHECK(ravine_mac_configure_deck(host) == 1);
    [deck orderFrontRegardless];
    CHECK(deck.visible && g_monitors.count == 2);
    [NSNotificationCenter.defaultCenter postNotificationName:NSApplicationWillHideNotification object:NSApp];
    CHECK(!deck.visible && g_monitors.count == 0 && has_closed(host));
    blood_ui_close(host);

    // Re-configuring an already-closed deck window must not re-attach KVO observers.
    host = open_deck();
    deck = (__bridge NSWindow *)blood_mac_nswindow(host);
    CHECK(ravine_mac_configure_deck(host) == 1);
    [deck orderFrontRegardless];
    [deck close];
    CHECK(!deck.visible && g_monitors.count == 0);
    CHECK(ravine_mac_configure_deck(host) == 0);
    CHECK(g_monitors.count == 0);
    blood_ui_close(host);

    // Multi-display status-item click: clicking a secondary display's status bar window positions the deck
    // beneath that window, and a subsequent click (local or global) on that replica does not close+reopen bounce.
    @autoreleasepool {
        NSScreen *targetScreen = item.screen ?: NSScreen.mainScreen ?: NSScreen.screens.firstObject;
        CHECK(targetScreen != nil);
        NSRect vis = targetScreen.visibleFrame;
        NSRect replicaRect = NSMakeRect(NSMinX(vis) + 220, NSMaxY(vis) - 24, 32, 24);
        NSWindow *replica = [[item.class alloc] initWithContentRect:replicaRect styleMask:NSWindowStyleMaskBorderless
            backing:NSBackingStoreBuffered defer:NO];
        replica.releasedWhenClosed = NO;
        replica.alphaValue = 0;
        [replica orderFrontRegardless];
        press_item(NSEventTypeLeftMouseDown, replica);

        host = open_deck();
        deck = (__bridge NSWindow *)blood_mac_nswindow(host);
        CHECK(ravine_mac_configure_deck(host) == 1);
        if (fabs(NSMaxY(deck.frame) - (NSMinY(replica.frame) - 4)) > 1 || fabs(NSMidX(deck.frame) - NSMidX(replica.frame)) > 1) {
            printf("  deck=%s replica=%s rscreen=%p item=%s iscreen=%p vis=%s\n",
                NSStringFromRect(deck.frame).UTF8String, NSStringFromRect(replica.frame).UTF8String,
                (__bridge void *)replica.screen, NSStringFromRect(item.frame).UTF8String,
                (__bridge void *)item.screen, NSStringFromRect(vis).UTF8String);
        }
        CHECK(fabs(NSMaxY(deck.frame) - (NSMinY(replica.frame) - 4)) <= 1);
        CHECK(fabs(NSMidX(deck.frame) - NSMidX(replica.frame)) <= 1);
        [deck orderFrontRegardless];
        CHECK(deck.visible && g_monitors.count == 2);
        // Global click (event.window == nil) and local click on the secondary status item keep deck open so toggle runs cleanly.
        click_elsewhere(middle_of(replica.frame));
        CHECK(deck.visible && g_monitors.count == 2);
        CHECK(own_click(NSEventTypeLeftMouseDown, replica, NSMakePoint(16, 12)) && deck.visible);
        // Click outside both deck and replica still closes it.
        click_elsewhere(beside(deck));
        CHECK(!deck.visible && g_monitors.count == 0);
        blood_ui_close(host);
        [replica close];
    }

    // A key pressed in Settings or in a preview is an event of that window, which has a title bar: the deck a keyboard
    // opens is under the menu bar item, and a click on that window still puts it away.
    @autoreleasepool {
        NSRect vis = (item.screen ?: NSScreen.mainScreen).visibleFrame;
        NSWindow *settings = [[NSWindow alloc] initWithContentRect:NSMakeRect(NSMinX(vis) + 200, NSMidY(vis), 300, 120)
            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
        settings.releasedWhenClosed = NO;
        settings.alphaValue = 0;
        [settings orderFrontRegardless];
        press_item(NSEventTypeKeyDown, settings);
        host = open_deck();
        deck = (__bridge NSWindow *)blood_mac_nswindow(host);
        CHECK(ravine_mac_configure_deck(host) == 1);
        CHECK(fabs(NSMaxY(deck.frame) - (NSMinY(settings.frame) - 4)) > 1);
        CHECK(!item.screen || fabs(NSMaxY(deck.frame) - (NSMinY(item.frame) - 4)) <= 1); // a full menu bar shows no item
        [deck orderFrontRegardless];
        CHECK(own_click(NSEventTypeLeftMouseDown, settings, NSMakePoint(5, 5)) && !deck.visible);
        blood_ui_close(host);
        [settings close];
    }

    // A window with no title bar that is not the item's, such as a menu's or a popover's: a key pressed in it does not put
    // the deck under it, and a click on it puts the deck away, where one on the item's own window does not.
    @autoreleasepool {
        NSRect vis = (item.screen ?: NSScreen.mainScreen).visibleFrame;
        NSWindow *bare = [[NSWindow alloc] initWithContentRect:NSMakeRect(NSMinX(vis) + 200, NSMidY(vis), 300, 120)
            styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        bare.releasedWhenClosed = NO;
        bare.alphaValue = 0;
        [bare orderFrontRegardless];
        for (int turn = 0; turn < 2; turn++) {
            press_item(turn == 0 ? NSEventTypeKeyDown : NSEventTypeLeftMouseDown, bare);
            host = open_deck();
            deck = (__bridge NSWindow *)blood_mac_nswindow(host);
            CHECK(ravine_mac_configure_deck(host) == 1);
            CHECK(fabs(NSMaxY(deck.frame) - (NSMinY(bare.frame) - 4)) > 1);
            [deck orderFrontRegardless];
            CHECK(own_click(NSEventTypeLeftMouseDown, item, NSMakePoint(5, 5)) && deck.visible);
            click_elsewhere(middle_of(item.frame));
            CHECK(deck.visible && g_monitors.count == 2);
            if (turn == 0) CHECK(own_click(NSEventTypeLeftMouseDown, bare, NSMakePoint(5, 5)));
            else click_elsewhere(middle_of(bare.frame));
            CHECK(!deck.visible && g_monitors.count == 0);
            blood_ui_close(host);
        }
        [bare close];
    }

    // Empty-frame guard: a click event from a zero-rect window must not place the deck at y = -4.
    @autoreleasepool {
        NSWindow *emptyWin = [[item.class alloc] initWithContentRect:NSZeroRect styleMask:NSWindowStyleMaskBorderless
            backing:NSBackingStoreBuffered defer:NO];
        emptyWin.releasedWhenClosed = NO;
        press_item(NSEventTypeLeftMouseDown, emptyWin);
        host = open_deck();
        deck = (__bridge NSWindow *)blood_mac_nswindow(host);
        CHECK(ravine_mac_configure_deck(host) == 1);
        CHECK(NSMaxY(deck.frame) > 0);
        blood_ui_close(host);
        [emptyWin close];
    }

    ravine_mac_set_status_item(0, false);
}

// The cases of engine/src/appcore/validate.zig, for computer 7 with two forwards open.
static void test_preview_policy(void) {
    NSSet *ports = [NSSet setWithObjects:@(3000u << 16 | 49152), @(5173u << 16 | 80), nil];
    for (NSString *url in @[@"http://3000.c7.localhost:49152/", @"http://5173.c7.localhost/#h", @"HTTP://3000.C7.LOCALHOST.:49152", @"http://3000.c7.localhost:49152/a@b",
                            @"https://3000.c7.localhost:49152/app?x=1"]) {
        CHECK(allows_main_frame([NSURL URLWithString:url], 7, ports));
    }
    for (NSString *url in @[@"http://3000.c7.localhost:631/", @"http://1.c7.localhost:631/", @"http://5173.c7.localhost:49152/", @"https://3000.c7.localhost/",
                            @"http://1.c7.localhost:x@127.0.0.1:631/", @"http://u:p@3000.c7.localhost:49152/", @"http://@3000.c7.localhost:49152/",
                            @"http://evil.example\\.3000.c7.localhost:49152/", @"http://3000.c2.localhost:49152/", @"http://3000.c77.localhost:49152/",
                            @"http://3000.c7.localhostx:49152/", @"http://3000.c7.localhost.evil.example:49152/", @"http://a.3000.c7.localhost:49152/",
                            @"http://03000.c7.localhost:49152/", @"http://68536.c7.localhost:49152/", @"http://3000.c7.localhost:114688/", @"http://localhost:3000/",
                            @"http://3000.c7.localhost:4295016448/", @"http://3000.c7.localhost:0/", @"http://3000.c7.localhost:49152\\@evil.example/",
                            @"http://[::1]:49152/", @"ws://3000.c7.localhost:49152/", @"about:blank", @""]) {
        bool allowed = allows_main_frame([NSURL URLWithString:url], 7, ports);
        if (allowed) printf("  allowed %s\n", url.UTF8String);
        CHECK(!allowed);
    }
    for (NSString *url in @[@"https://cdn.example/x.js", @"HTTP://a/", @"about:blank", @"data:text/html,x", @"blob:http://a/1"]) CHECK(allows_subframe([NSURL URLWithString:url]));
    for (NSString *url in @[@"file:///etc/hosts", @"mailto:a@b.c", @"vscode://open", @"httpx://a", @""]) CHECK(!allows_subframe([NSURL URLWithString:url]));
    // The one validate.zig keeps: the web data already on a Mac is under it.
    NSData *history NS_VALID_UNTIL_END_OF_SCOPE = [@"0000000000000000000000000000abcd" dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t store[36];
    CHECK(ravine_mac_preview_store(history.bytes, history.length, 7, store, sizeof store) == 36);
    CHECK([rv_text(store, sizeof store) isEqualToString:@"08566743-0445-81ef-bc95-87b75daf5680"]);
    CHECK(ravine_mac_preview_store(history.bytes, history.length, 7, store, 35) == 0);
}

// Run it last: the events wake its own pipe from then on.
static void test_open_events(void) {
    __block int fd = -1;
    LEAVES_NOTHING(fd = ravine_mac_open_events());
    CHECK(fd >= 0 && ravine_mac_open_events() == fd);
    struct pollfd waited = { .fd = fd, .events = POLLIN };
    while (ravine_mac_poll_event(NULL) != RAVINE_MAC_NONE) {}
    CHECK(poll(&waited, 1, 0) == 0);
    // One that comes while another waits writes no byte, and neither does one taken leave any.
    CHECK(rv_push(RAVINE_MAC_REOPEN, 0) && rv_push(RAVINE_MAC_SETTINGS, 0) && poll(&waited, 1, 0) == 1);
    CHECK(next_is(RAVINE_MAC_REOPEN, 0) && next_is(RAVINE_MAC_SETTINGS, 0) && next_is(RAVINE_MAC_NONE, 0) && poll(&waited, 1, 0) == 0);
    CHECK(rv_push(RAVINE_MAC_REOPEN, 0) && poll(&waited, 1, 0) == 1 && next_is(RAVINE_MAC_REOPEN, 0));
}

// What the window asks of the Mac beside its events.
static void test_mac_answers(void) {
    int64_t offset = -1, now = ravine_mac_clock(&offset);
    CHECK(llabs(now - (int64_t)(NSDate.date.timeIntervalSince1970 * 1e9)) < 2000000000 && offset == NSTimeZone.localTimeZone.secondsFromGMT);
    // The four keys that pick a lens type four characters, whatever the layout.
    NSMutableSet *typed = [NSMutableSet new];
    for (uint32_t code = 18; code <= 21; code++) [typed addObject:@(ravine_mac_key_char(code))];
    CHECK(typed.count == 4 && ![typed containsObject:@0]);

    uint8_t path[1024];
    setenv("RAVINE_DATA", "/tmp/ravine-shim-tests", 1);
    uint64_t len = ravine_mac_folder(RAVINE_MAC_FOLDER_DATA, path, sizeof path);
    CHECK([rv_text(path, len) isEqualToString:@"/tmp/ravine-shim-tests"] && ravine_mac_folder(RAVINE_MAC_FOLDER_DATA, path, 5) == 0);
    unsetenv("RAVINE_DATA");
    len = ravine_mac_folder(RAVINE_MAC_FOLDER_DATA, path, sizeof path);
    CHECK([rv_text(path, len) hasSuffix:@"/Library/Application Support/Ravine"]);
    len = ravine_mac_folder(RAVINE_MAC_FOLDER_PROGRAMS, path, sizeof path);
    CHECK(len > 0 && [NSFileManager.defaultManager fileExistsAtPath:rv_text(path, len)] && ravine_mac_folder(9, path, sizeof path) == 0);

    CHECK(ravine_mac_quit_choice() == 0);
    ravine_mac_keep_quit_choice(2);
    ravine_mac_keep_quit_choice(3);
    CHECK(ravine_mac_quit_choice() == 2);

    // History split height persisted under ravine.overview.historyHeight & historyAuto.
    NSUserDefaults *defs = NSUserDefaults.standardUserDefaults;
    [defs removeObjectForKey:@"ravine.overview.historyHeight"];
    [defs removeObjectForKey:@"ravine.overview.historyAuto"];
    CHECK(ravine_mac_history_height(240.0f) == 240.0f);
    // Parity with OverviewView.swift: height present with absent historyAuto (or non-NSNumber) stays automatic (fallback).
    [defs setDouble:300.0 forKey:@"ravine.overview.historyHeight"];
    CHECK(ravine_mac_history_height(240.0f) == 240.0f);
    [defs setObject:@"false" forKey:@"ravine.overview.historyAuto"];
    CHECK(ravine_mac_history_height(240.0f) == 240.0f);
    [defs removeObjectForKey:@"ravine.overview.historyAuto"];
    ravine_mac_set_history_height(312.5f);
    CHECK(ravine_mac_history_height(240.0f) == 312.5f);
    CHECK([defs doubleForKey:@"ravine.overview.historyHeight"] == 312.5);
    CHECK([defs objectForKey:@"ravine.overview.historyAuto"] != nil && ![defs boolForKey:@"ravine.overview.historyAuto"]);
    ravine_mac_set_history_height(0.0f);
    ravine_mac_set_history_height(-12.0f);
    ravine_mac_set_history_height(NAN);
    ravine_mac_set_history_height(INFINITY);
    CHECK(ravine_mac_history_height(240.0f) == 312.5f);
    // Reject non-numeric, boolean, overflow, underflow-to-zero, and historyAuto == YES.
    [defs setObject:@YES forKey:@"ravine.overview.historyHeight"];
    CHECK(ravine_mac_history_height(240.0f) == 240.0f);
    [defs setObject:@"bad" forKey:@"ravine.overview.historyHeight"];
    CHECK(ravine_mac_history_height(240.0f) == 240.0f);
    [defs setDouble:1e300 forKey:@"ravine.overview.historyHeight"];
    CHECK(ravine_mac_history_height(240.0f) == 240.0f);
    [defs setDouble:1e-300 forKey:@"ravine.overview.historyHeight"];
    CHECK(ravine_mac_history_height(240.0f) == 240.0f);
    ravine_mac_set_history_height(312.5f);
    [defs setBool:YES forKey:@"ravine.overview.historyAuto"];
    CHECK(ravine_mac_history_height(240.0f) == 240.0f);
    ravine_mac_set_history_height(280.0f);
    CHECK(ravine_mac_history_height(240.0f) == 280.0f);

    // No engine is started where the person says none is.
    setenv("RAVINE_NO_AUTOSTART_ENGINE", "1", 1);
    CHECK(ravine_mac_start_engine((const uint8_t *)"/tmp/ravine-shim-tests", 22) == 0);
    unsetenv("RAVINE_NO_AUTOSTART_ENGINE");
}

// Historical DST-aware local UTC offset (`own-A`): every timestamp uses the UTC offset
// in force at its own epoch second via `localtime_r`, never reusing today's offset across DST.
static void test_dst_local_time(void) {
    const char *saved_tz = getenv("TZ");
    NSString *saved_copy = saved_tz ? @(saved_tz) : nil;

    setenv("TZ", "America/New_York", 1);
    tzset();

    // 2026-01-15 12:00:00 UTC (EST = UTC-5 = -18000s)
    const int64_t winter_s = 1768478400LL;
    // 2026-07-15 12:00:00 UTC (EDT = UTC-4 = -14400s)
    const int64_t summer_s = 1784116800LL;
    // 2026-03-08 US spring-forward boundary: 06:59:59 UTC (EST) -> 07:00:00 UTC (EDT)
    const int64_t pre_spring_s = 1772953199LL;
    const int64_t post_spring_s = 1772953200LL;
    // 2026-11-01 US fall-back boundary: 05:59:59 UTC (EDT) -> 06:00:00 UTC (EST)
    const int64_t pre_fall_s = 1793512799LL;
    const int64_t post_fall_s = 1793512800LL;

    CHECK(ravine_mac_utc_offset_at(winter_s) == -18000);
    CHECK(ravine_mac_utc_offset_at(summer_s) == -14400);
    CHECK(ravine_mac_utc_offset_at(pre_spring_s) == -18000);
    CHECK(ravine_mac_utc_offset_at(post_spring_s) == -14400);
    CHECK(ravine_mac_utc_offset_at(pre_fall_s) == -14400);
    CHECK(ravine_mac_utc_offset_at(post_fall_s) == -18000);

    setenv("TZ", "UTC", 1);
    tzset();
    CHECK(ravine_mac_utc_offset_at(0) == 0);
    CHECK(ravine_mac_utc_offset_at(-1LL) == 0);

    LEAVES_NOTHING((void)ravine_mac_utc_offset_at(winter_s););

    if (saved_copy) {
        setenv("TZ", saved_copy.UTF8String, 1);
    } else {
        unsetenv("TZ");
    }
    tzset();
}

static void test_unconnected_engine_stop(void) {
    CHECK(ravine_mac_stop_unconnected_engine() == 0);
    NSString *folder = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSString *dataDir = [folder stringByAppendingPathComponent:@"data"];
    [NSFileManager.defaultManager createDirectoryAtPath:dataDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *script = [folder stringByAppendingPathComponent:@"fake-engine.sh"];
    NSString *startedFile = [dataDir stringByAppendingPathComponent:@"started"];
    NSString *stoppedFile = [dataDir stringByAppendingPathComponent:@"stopped"];
    NSString *body = @"#!/bin/sh\n"
                     "DATA=\"$2\"\n"
                     "trap 'touch \"$DATA/stopped\"; exit 0' TERM\n"
                     "echo $$ > \"$DATA/started\"\n"
                     "i=0\n"
                     "while [ $i -lt 300 ]; do sleep 0.1; i=$((i + 1)); done\n";
    CHECK([body writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    CHECK(chmod(script.UTF8String, 0700) == 0);

    unsetenv("RAVINE_NO_AUTOSTART_ENGINE");
    setenv("RAVINE_ENGINE_BIN", script.UTF8String, 1);
    CHECK(ravine_mac_start_engine((const uint8_t *)dataDir.UTF8String, strlen(dataDir.UTF8String)) == 1);
    CHECK(wait_for(^bool { return [NSFileManager.defaultManager fileExistsAtPath:startedFile]; }));
    // Duplicate start while first child lives must be rejected so we never lose track of the first child.
    CHECK(ravine_mac_start_engine((const uint8_t *)dataDir.UTF8String, strlen(dataDir.UTF8String)) == 0);
    CHECK(ravine_mac_stop_unconnected_engine() == 1);
    CHECK(wait_for(^bool { return [NSFileManager.defaultManager fileExistsAtPath:stoppedFile]; }));
    // Second call is a clean no-op: stored handle was cleared.
    CHECK(ravine_mac_stop_unconnected_engine() == 0);

    // Once the engine goes live (ravine_mac_engine_answered), a later stop_unconnected_engine must NEVER signal it.
    [NSFileManager.defaultManager removeItemAtPath:startedFile error:nil];
    [NSFileManager.defaultManager removeItemAtPath:stoppedFile error:nil];
    CHECK(ravine_mac_start_engine((const uint8_t *)dataDir.UTF8String, strlen(dataDir.UTF8String)) == 1);
    CHECK(wait_for(^bool {
        return [NSString stringWithContentsOfFile:startedFile encoding:NSUTF8StringEncoding error:nil].intValue > 1;
    }));
    pid_t live_pid = [NSString stringWithContentsOfFile:startedFile encoding:NSUTF8StringEncoding error:nil].intValue;
    CHECK(live_pid > 1 && kill(live_pid, 0) == 0);
    ravine_mac_engine_answered();
    CHECK(ravine_mac_stop_unconnected_engine() == 0);
    wait_up_to(0.1, ^bool { return false; });
    CHECK(![NSFileManager.defaultManager fileExistsAtPath:stoppedFile] && kill(live_pid, 0) == 0);
    if (live_pid > 1) kill(live_pid, SIGTERM);
    CHECK(live_pid > 1 && wait_for(^bool { return kill(live_pid, 0) != 0; }));

    // A child that already exited on its own is reaped deterministically and not signalled.
    NSString *fastScript = [folder stringByAppendingPathComponent:@"fast-engine.sh"];
    NSString *fastPidFile = [dataDir stringByAppendingPathComponent:@"fast.pid"];
    NSString *fastBody = [NSString stringWithFormat:@"#!/bin/sh\necho $$ > '%@'\nexit 0\n", fastPidFile];
    CHECK([fastBody writeToFile:fastScript atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    CHECK(chmod(fastScript.UTF8String, 0700) == 0);
    setenv("RAVINE_ENGINE_BIN", fastScript.UTF8String, 1);
    CHECK(ravine_mac_start_engine((const uint8_t *)dataDir.UTF8String, strlen(dataDir.UTF8String)) == 1);
    CHECK(wait_for(^bool {
        return [NSString stringWithContentsOfFile:fastPidFile encoding:NSUTF8StringEncoding error:nil].intValue > 1;
    }));
    pid_t fast_pid = [NSString stringWithContentsOfFile:fastPidFile encoding:NSUTF8StringEncoding error:nil].intValue;
    CHECK(fast_pid > 1 && wait_for(^bool { return kill(fast_pid, 0) != 0; }));
    CHECK(ravine_mac_stop_unconnected_engine() == 0);

    unsetenv("RAVINE_ENGINE_BIN");
    [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
}

static void test_client_wrappers(void) {
    uint8_t out[4096];
    uint64_t n = 0;

    // 1. ravine_mac_text_check (0 = valid, 1..cap = refusal reason written, >cap = too small, UINT64_MAX = bad args)
    CHECK(ravine_mac_text_check(RAVINE_TEXT_ENV_VAR, (const uint8_t *)"STRIPE_KEY", 10, out, sizeof out) == 0);
    CHECK(ravine_mac_text_check(RAVINE_TEXT_ENV_VAR, (const uint8_t *)"STRIPE_KEY", 10, NULL, 0) == 0);
    n = ravine_mac_text_check(RAVINE_TEXT_ENV_VAR, (const uint8_t *)"bad-var", 7, out, sizeof out);
    CHECK(n > 0 && n <= sizeof out && [rv_text(out, n) isEqualToString:@"invalid"]);
    CHECK(ravine_mac_text_check(RAVINE_TEXT_ENV_VAR, (const uint8_t *)"bad-var", 7, NULL, 0) == n);
    CHECK(ravine_mac_text_check(RAVINE_TEXT_SERVICE_PORT, (const uint8_t *)"8080", 4, out, sizeof out) == 0);
    n = ravine_mac_text_check(RAVINE_TEXT_SERVICE_PORT, (const uint8_t *)"80", 2, out, sizeof out);
    CHECK(n > 0 && [rv_text(out, n) isEqualToString:@"invalid"]);
    CHECK(ravine_mac_text_check(RAVINE_TEXT_GUEST_PATH, (const uint8_t *)"proj/app", 8, out, sizeof out) == 0);
    n = ravine_mac_text_check(RAVINE_TEXT_GUEST_PATH, (const uint8_t *)".ravine/x", 9, out, sizeof out);
    CHECK(n == 8 && [rv_text(out, n) isEqualToString:@"reserved"]);
    // Short cap on refusal returns full required length (> cap), never 0!
    CHECK(ravine_mac_text_check(RAVINE_TEXT_GUEST_PATH, (const uint8_t *)".ravine/x", 9, out, 3) == 8);
    n = ravine_mac_text_check(RAVINE_TEXT_GUEST_PATH, (const uint8_t *)"/etc/passwd", 11, out, sizeof out);
    CHECK(n == 8 && [rv_text(out, n) isEqualToString:@"absolute"]);
    n = ravine_mac_text_check(RAVINE_TEXT_GUEST_PATH, (const uint8_t *)"", 0, out, sizeof out);
    CHECK(n == 5 && [rv_text(out, n) isEqualToString:@"empty"]);
    NSMutableString *longPath = [NSMutableString new];
    while (longPath.length < 300) [longPath appendString:@"a"];
    n = ravine_mac_text_check(RAVINE_TEXT_GUEST_PATH, (const uint8_t *)longPath.UTF8String, longPath.length, out, sizeof out);
    CHECK(n == 8 && [rv_text(out, n) isEqualToString:@"too_long"]);
    CHECK(ravine_mac_text_check(RAVINE_TEXT_PORT_RANGE, (const uint8_t *)"5170-5180", 9, out, sizeof out) == 0);
    CHECK(ravine_mac_text_check(RAVINE_TEXT_PORT_RANGE, (const uint8_t *)"abc", 3, NULL, 0) > 0);
    CHECK(ravine_mac_text_check(RAVINE_TEXT_LINK, (const uint8_t *)"https://example.com", 19, out, sizeof out) == 0);
    CHECK(ravine_mac_text_check(RAVINE_TEXT_LINK, (const uint8_t *)"javascript:alert(1)", 19, NULL, 0) > 0);
    CHECK(ravine_mac_text_check(0, (const uint8_t *)"x", 1, out, sizeof out) == UINT64_MAX);
    CHECK(ravine_mac_text_check(UINT32_MAX, (const uint8_t *)"x", 1, out, sizeof out) == UINT64_MAX);
    CHECK(ravine_mac_text_check(RAVINE_TEXT_ENV_VAR, NULL, 5, out, sizeof out) == UINT64_MAX);
    CHECK(ravine_mac_text_check(RAVINE_TEXT_ENV_VAR, (const uint8_t *)"FOO", 3, NULL, 16) == UINT64_MAX);

    // 2. ravine_mac_hosts_infer_name
    n = ravine_mac_hosts_infer_name((const uint8_t *)"me@atlas.example.com", 20, out, sizeof out);
    CHECK(n == 5 && [rv_text(out, n) isEqualToString:@"atlas"]);
    n = ravine_mac_hosts_infer_name((const uint8_t *)"me@dev.example.com", 18, out, sizeof out);
    CHECK(n == 7 && [rv_text(out, n) isEqualToString:@"dev-box"]);
    CHECK(ravine_mac_hosts_infer_name((const uint8_t *)"!!!", 3, out, sizeof out) == 0);
    CHECK(ravine_mac_hosts_infer_name((const uint8_t *)"me@dev.example.com", 18, out, 2) == 0);
    CHECK(ravine_mac_hosts_infer_name((const uint8_t *)"me@dev.example.com", 18, NULL, sizeof out) == 0);
    CHECK(ravine_mac_hosts_infer_name(NULL, 5, out, sizeof out) == 0);

    // 3. ravine_mac_version_info
    n = ravine_mac_version_info(out, sizeof out);
    CHECK(n > 0);
    NSDictionary *ver = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:out length:n] options:0 error:nil];
    CHECK([ver isKindOfClass:NSDictionary.class] && ver[@"version"] != nil && ver[@"protocol"] != nil && ver[@"min_protocol"] != nil && [ver[@"versions"] isKindOfClass:NSArray.class]);
    CHECK(ravine_mac_version_info(out, 4) == 0 && ravine_mac_version_info(NULL, sizeof out) == 0);

    // 4. ravine_mac_extension_files_check
    NSString *folder = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *mpath = [folder stringByAppendingPathComponent:@"ext.json"];
    const char *manifest = "{\"v\":1,\"kind\":\"declarative\",\"id\":\"ext\",\"name\":\"Ext\",\"decoders\":[\"a.rvn\"]}";
    CHECK(ravine_mac_extension_files_check((const uint8_t *)mpath.UTF8String, strlen(mpath.UTF8String),
        (const uint8_t *)manifest, strlen(manifest), out, sizeof out) == 0);
    NSString *badRvn = @"reading t\nroute ends \"/t\"\nframing json,\nrequest { on string a { } }\n";
    CHECK([badRvn writeToFile:[folder stringByAppendingPathComponent:@"a.rvn"] atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    n = ravine_mac_extension_files_check((const uint8_t *)mpath.UTF8String, strlen(mpath.UTF8String),
        (const uint8_t *)manifest, strlen(manifest), out, sizeof out);
    CHECK(n > 0);
    NSDictionary *ref = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:out length:n] options:0 error:nil];
    CHECK([ref isKindOfClass:NSDictionary.class] && [ref[@"error"] isEqualToString:@"syntax"]
        && [ref[@"file"] isEqualToString:@"a.rvn"] && [ref[@"about"] isKindOfClass:NSString.class] && [ref[@"about"] length] > 0);
    // Buffer too small on a refused manifest must NEVER fail open (returns required size > cap, never 0!).
    CHECK(ravine_mac_extension_files_check((const uint8_t *)mpath.UTF8String, strlen(mpath.UTF8String),
        (const uint8_t *)manifest, strlen(manifest), out, 4) == n);
    CHECK(ravine_mac_extension_files_check((const uint8_t *)mpath.UTF8String, strlen(mpath.UTF8String),
        (const uint8_t *)manifest, strlen(manifest), NULL, 0) == n);
    CHECK(ravine_mac_extension_files_check((const uint8_t *)mpath.UTF8String, strlen(mpath.UTF8String),
        (const uint8_t *)manifest, strlen(manifest), NULL, sizeof out) == UINT64_MAX);
    CHECK(ravine_mac_extension_files_check(NULL, 3, (const uint8_t *)manifest, strlen(manifest), out, sizeof out) == UINT64_MAX);
    [NSFileManager.defaultManager removeItemAtPath:folder error:nil];

    // 5. ravine_mac_extension_refusal_about
    const char *bad_host = "{\n  \"v\":1,\"kind\":\"declarative\",\"id\":\"acme\",\"name\":\"Acme\",\"presets\":{\"hosts\":[\"not a host\"]}\n}";
    n = ravine_mac_extension_refusal_about(
        (const uint8_t *)"acme.json", 9,
        (const uint8_t *)bad_host, strlen(bad_host),
        (const uint8_t *)"badHost", 7,
        (const uint8_t *)"presets.hosts[0]", 16,
        out, sizeof out);
    CHECK(n > 0 && [rv_text(out, n) hasPrefix:@"acme.json, line 2 (badHost at presets.hosts[0]): "]);
    CHECK(ravine_mac_extension_refusal_about(
        (const uint8_t *)"acme.json", 9, (const uint8_t *)bad_host, strlen(bad_host),
        (const uint8_t *)"unknownReason", 13, (const uint8_t *)"", 0, out, sizeof out) == 0);
    CHECK(ravine_mac_extension_refusal_about(
        (const uint8_t *)"acme.json", 9, (const uint8_t *)bad_host, strlen(bad_host),
        (const uint8_t *)"badHost", 7, (const uint8_t *)"presets.hosts[0]", 16, out, 4) == 0);
    CHECK(ravine_mac_extension_refusal_about(
        (const uint8_t *)"acme.json", 9, (const uint8_t *)bad_host, strlen(bad_host),
        (const uint8_t *)"badHost", 7, (const uint8_t *)"presets.hosts[0]", 16, NULL, sizeof out) == 0);
    CHECK(ravine_mac_extension_refusal_about(
        NULL, 2, (const uint8_t *)bad_host, strlen(bad_host),
        (const uint8_t *)"badHost", 7, (const uint8_t *)"", 0, out, sizeof out) == 0);
}

// What the preview proxy at `port` answers for `path`: a page that looks for a port of the Mac, then puts what
// it has of WebRTC in its title. /quiet asks for nothing. /worker starts a service worker that looks for that
// port, then asks for /worker-done. /beating starts one that looks for it as /mac-<n> and asks for /beat-<n>,
// again and again for as long as it lives.
static NSString *served(NSString *path, uint16_t port) {
    NSString *type = @"text/html", *body;
    if ([path isEqualToString:@"/quiet"]) {
        body = @"<title>quiet</title>";
    } else if ([path isEqualToString:@"/worker"] || [path isEqualToString:@"/beating"]) {
        body = [NSString stringWithFormat:@"<title>starts</title><script>navigator.serviceWorker.register('%@.js')</script>", path];
    } else if ([path isEqualToString:@"/worker.js"]) {
        type = @"text/javascript";
        body = [NSString stringWithFormat:@"addEventListener('install', (e) => e.waitUntil(Promise.allSettled("
            "['127.0.0.1', 'localhost'].map((host) => fetch(`http://${host}:%u/mac-${host}`, { mode: 'no-cors' })))"
            ".then(() => fetch('/worker-done'))));", port];
    } else if ([path isEqualToString:@"/beating.js"]) {
        type = @"text/javascript";
        body = [NSString stringWithFormat:@"addEventListener('install', (e) => e.waitUntil((async () => { for (let n = 0; n < 400; n++) {"
            "await fetch('http://127.0.0.1:%u/mac-' + n, { mode: 'no-cors' }).catch(() => {});"
            "await fetch('/beat-' + n).catch(() => {}); await new Promise((done) => setTimeout(done, 25)); } })()));", port];
    } else {
        body = [NSString stringWithFormat:@"<img src='http://127.0.0.1:%u/x' onerror=\"document.title = 'rtc ' + typeof RTCPeerConnection\">", port];
    }
    return [NSString stringWithFormat:@"HTTP/1.1 200 OK\r\nContent-Type: %@\r\nContent-Length: %lu\r\n\r\n%@", type, body.length, body];
}

// A preview proxy: it asks for the key, and serves every request it carries. A request that went around it
// to its port on the Mac is served too. `asked` gets what it was asked for.
static uint16_t start_proxy(const char *password, NSMutableArray<NSString *> *asked) {
    int server = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in at = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t size = sizeof at;
    if (bind(server, (struct sockaddr *)&at, size) || listen(server, 16) || getsockname(server, (struct sockaddr *)&at, &size)) return 0;
    NSData *pair = [[@"ravine:" stringByAppendingString:@(password)] dataUsingEncoding:NSUTF8StringEncoding];
    NSString *credential = [@"Basic " stringByAppendingString:[pair base64EncodedStringWithOptions:0]];
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
    dispatch_async(queue, ^{
        for (int client; (client = accept(server, NULL, NULL)) >= 0;) {
            dispatch_async(queue, ^{
                (void)fcntl(client, F_SETNOSIGPIPE, 1);
                char bytes[8192];
                for (ssize_t n; (n = read(client, bytes, sizeof bytes)) > 0;) {
                    NSString *request = [[NSString alloc] initWithBytes:bytes length:(NSUInteger)n encoding:NSISOLatin1StringEncoding], *answer;
                    NSString *target = [request componentsSeparatedByString:@" "][1];
                    if (![request hasPrefix:@"CONNECT "] || [request containsString:credential]) {
                        dispatch_sync(dispatch_get_main_queue(), ^{ [asked addObject:target]; });
                    }
                    if (![request hasPrefix:@"CONNECT "]) {
                        answer = served(target, ntohs(at.sin_port));
                    } else if ([request containsString:credential]) {
                        answer = @"HTTP/1.1 200 OK\r\n\r\n";
                    } else {
                        answer = @"HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"preview\"\r\nContent-Length: 0\r\n\r\n";
                    }
                    write(client, answer.UTF8String, strlen(answer.UTF8String));
                }
                close(client);
            });
        }
    });
    return ntohs(at.sin_port);
}

static NSString *const STORE = @"08566743-0445-81EF-BC95-87B75DAF5680";

static NSArray<NSString *> *stores(void) {
    __block NSMutableArray *all;
    (void)WKWebsiteDataStore.defaultDataStore;
    [WKWebsiteDataStore fetchAllDataStoreIdentifiers:^(NSArray<NSUUID *> *ids) {
        all = [NSMutableArray new];
        for (NSUUID *one in ids) [all addObject:one.UUIDString];
    }];
    wait_for(^bool { return all != nil; });
    return all;
}

// A key as the engine makes one: 64 characters.
static const char whole_key[] = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff";

static uint32_t open_preview(uint64_t preview, uint16_t proxy, const char *key, const char *url) {
    const char *store = STORE.UTF8String;
    uint32_t ports[] = {3000u << 16 | 49152, 5173u << 16 | 49153};
    return ravine_mac_preview_open(preview, 7, (const uint8_t *)store, strlen(store), proxy, (const uint8_t *)key, strlen(key),
        ports, 2, (const uint8_t *)"api", 3, (const uint8_t *)url, strlen(url));
}

// No call leaves an object in the pool of whoever made it, where a copy of a secret or a web view would go on after
// the call. ravine_mac_open_events is judged by its own test.
static void test_leaves_nothing(void) {
    uint8_t out[256], masked[20];
    const uint8_t *fonts = (const uint8_t *)own_fonts(), *text = (const uint8_t *)"a\nb", *store = (const uint8_t *)STORE.UTF8String;
    __block uint64_t len = 0;
    uint8_t *into = out;
    uint64_t *into_len = &len;
    for (size_t i = 0; i < sizeof masked; i++) masked[i] = (uint8_t)~('a' + i);
    LEAVES_NOTHING(ravine_mac_install_menus(-1));
    LEAVES_NOTHING(rv_push(RAVINE_MAC_REOPEN, 0); ravine_mac_poll_event(NULL));
    LEAVES_NOTHING(ravine_mac_register_fonts(fonts, strlen((const char *)fonts)));
    LEAVES_NOTHING(ravine_mac_register_materials(g_host));
    LEAVES_NOTHING(ravine_mac_configure_main_window(g_host));
    uint64_t ids[] = {7, 8}, *id = ids;
    LEAVES_NOTHING(ravine_mac_set_menus(id, 2, text, 3, 0));
    LEAVES_NOTHING(ravine_mac_set_menus(NULL, 0, NULL, 0, 0));
    LEAVES_NOTHING(ravine_mac_set_appearance(RAVINE_MAC_LOOK_LIGHT));
    LEAVES_NOTHING(ravine_mac_answer_quit(false));
    LEAVES_NOTHING(ravine_mac_set_status_item(12, true));
    uint64_t deck = open_deck();
    LEAVES_NOTHING(ravine_mac_configure_deck(deck));
    blood_ui_close(deck);
    LEAVES_NOTHING(ravine_mac_secret_show(g_host, 500, 60, 200, 28, true));
    LEAVES_NOTHING(ravine_mac_secret_focus(g_host));
    type(masked, sizeof masked);
    LEAVES_NOTHING(ravine_mac_secret_resign(g_host));
    LEAVES_NOTHING(ravine_mac_secret_take(g_host, into, 256, into_len));
    CHECK(len == sizeof masked);
    memset_s(out, sizeof out, 0, sizeof out);
    LEAVES_NOTHING(ravine_mac_secret_hide(g_host));
    LEAVES_NOTHING(ravine_mac_text_pane_show(g_host, 440, 100, 340, 400, text, 3, true, true));
    LEAVES_NOTHING(ravine_mac_text_pane_show_styled(g_host, 440, 100, 340, 400, (const uint8_t *)"{\"a\":1}", 7, 1, RAVINE_MAC_PANE_JSON));
    LEAVES_NOTHING(ravine_mac_text_pane_hide(g_host));
    uint32_t ports[] = {3000u << 16 | 49152}, *port = ports;
    LEAVES_NOTHING(open_preview(8, 1, whole_key, "http://3000.c7.localhost:49152/"));
    LEAVES_NOTHING(ravine_mac_preview_allow(8, port, 1));
    LEAVES_NOTHING(ravine_mac_preview_close(8));
    CHECK(!find(8) && open_preview(8, 1, whole_key, "http://3000.c7.localhost:49152/") == 1);
    LEAVES_NOTHING(ravine_mac_preview_close_all());
    LEAVES_NOTHING(ravine_mac_preview_store((const uint8_t *)"0000000000000000000000000000abcd", 32, 7, into, 36));
    LEAVES_NOTHING(ravine_mac_preview_sweep(store, 36));
    CHECK(wait_for(^bool { return !g_sweeping; }));
    LEAVES_NOTHING(ravine_mac_clock(NULL));
    LEAVES_NOTHING(ravine_mac_key_char(18));
    LEAVES_NOTHING(ravine_mac_folder(RAVINE_MAC_FOLDER_DATA, into, 256));
    LEAVES_NOTHING(ravine_mac_folder(RAVINE_MAC_FOLDER_PROGRAMS, into, 256));
    LEAVES_NOTHING(ravine_mac_quit_choice());
    LEAVES_NOTHING(ravine_mac_keep_quit_choice(0));
    LEAVES_NOTHING(ravine_mac_history_height(200.0f));
    LEAVES_NOTHING(ravine_mac_set_history_height(250.0f));
    setenv("RAVINE_NO_AUTOSTART_ENGINE", "1", 1);
    LEAVES_NOTHING(ravine_mac_start_engine((const uint8_t *)"/tmp/ravine-shim-tests", 22));
    unsetenv("RAVINE_NO_AUTOSTART_ENGINE");
    LEAVES_NOTHING(ravine_mac_engine_answered());
    LEAVES_NOTHING(ravine_mac_stop_unconnected_engine());
    LEAVES_NOTHING(ravine_mac_run_recipe(NULL, 0, NULL, 0, NULL, 0, NULL, 0, NULL, 0, NULL, 0));
    LEAVES_NOTHING(ravine_mac_recipe_is_running());
    LEAVES_NOTHING(ravine_mac_stop_recipe());
    LEAVES_NOTHING(ravine_mac_recipe_error(into, 256));
    LEAVES_NOTHING(ravine_mac_text_check(RAVINE_TEXT_ENV_VAR, (const uint8_t *)"FOO", 3, into, 256));
    LEAVES_NOTHING(ravine_mac_hosts_infer_name((const uint8_t *)"me@dev.example.com", 18, into, 256));
    LEAVES_NOTHING(ravine_mac_version_info(into, 256));
    LEAVES_NOTHING(ravine_mac_extension_files_check(NULL, 0, (const uint8_t *)"{}", 2, into, 256));
    LEAVES_NOTHING(ravine_mac_extension_refusal_about((const uint8_t *)"a.json", 6, (const uint8_t *)"{}", 2, (const uint8_t *)"badHost", 7, NULL, 0, into, 256));
    // The recorder, off and then on.
    for (int on = 0; on < 2; on++) {
        const uint8_t *event = (const uint8_t *)"{\"event\":\"x\"}";
        NSString *file = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        setenv("RAVINE_TRACE", on ? "full" : "off", 1);
        setenv("RAVINE_TRACE_FILE", file.UTF8String, 1);
        rv_trace_reset_for_test();
        LEAVES_NOTHING(ravine_mac_trace_mask());
        LEAVES_NOTHING(ravine_mac_trace_state(event, 13, 1));
        LEAVES_NOTHING(ravine_mac_trace_state(event, 13, 1));
        LEAVES_NOTHING(ravine_mac_trace_event(RAVINE_MAC_TRACE_INPUT | RAVINE_MAC_TRACE_DUMP, event, 13));
        LEAVES_NOTHING(CHECK(rv_trace_dump_req("a", "b") == (on == 1)));
        for (NSString *path in @[file, [file stringByAppendingString:@".events.jsonl"]]) [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    }
    unsetenv("RAVINE_TRACE");
    unsetenv("RAVINE_TRACE_FILE");
    rv_trace_reset_for_test();
    drain();
}

static uint32_t start_recipe_c(const char *path, const char *data, const char *recipe, const char *server, const char *name, const char *mode) {
    return ravine_mac_run_recipe(
        (const uint8_t *)path, path ? strlen(path) : 0,
        (const uint8_t *)data, data ? strlen(data) : 0,
        (const uint8_t *)recipe, recipe ? strlen(recipe) : 0,
        (const uint8_t *)server, server ? strlen(server) : 0,
        (const uint8_t *)name, name ? strlen(name) : 0,
        (const uint8_t *)mode, mode ? strlen(mode) : 0);
}

static void test_recipe(void) {
    NSString *folder = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *script = [folder stringByAppendingPathComponent:@"fake-ravine.sh"];
    NSString *argsLog = [folder stringByAppendingPathComponent:@"args.txt"];
    NSString *body = [NSString stringWithFormat:
        @"#!/bin/sh\n"
         "printf '%%s\\n' \"$@\" > '%@'\n"
         "case \"$*\" in\n"
         "  *slow-recipe*) sleep 0.25; exit 0 ;;\n"
         "  *fail-recipe*) echo 'recipe failed: disk full' >&2; exit 1 ;;\n"
         "  *) exit 0 ;;\n"
         "esac\n", argsLog];
    CHECK([body writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    CHECK(chmod(script.UTF8String, 0700) == 0);

    // Validation: empty required args return 0.
    unsetenv("RAVINE_CLI_BIN");
    CHECK(start_recipe_c("", "/tmp/d", "dev", "", "box1", "isolated") == 0);
    CHECK(start_recipe_c(script.UTF8String, "", "dev", "", "box1", "isolated") == 0);

    setenv("RAVINE_CLI_BIN", script.UTF8String, 1);

    // Exit-0 via RAVINE_CLI_BIN override, including optional --host <server>.
    drain();
    CHECK(start_recipe_c("/ignored/path", "/tmp/d", "dev", "srv1", "box1", "isolated") == 1);
    __block uint64_t arg = 99;
    CHECK(wait_for(^bool { return ravine_mac_poll_event(&arg) == RAVINE_MAC_RECIPE_DONE; }) && arg == 1);
    uint8_t errbuf[512];
    CHECK(ravine_mac_recipe_error(errbuf, sizeof errbuf) == 0);
    NSString *recorded = [NSString stringWithContentsOfFile:argsLog encoding:NSUTF8StringEncoding error:nil];
    CHECK([recorded isEqualToString:@"computers\nsetup\n--recipe\ndev\n--data\n/tmp/d\n--host\nsrv1\n--\nbox1\nisolated\n"]);

    // Exit-1 with stderr message, without --host.
    drain();
    CHECK(start_recipe_c("/ignored/path", "/tmp/d", "fail-recipe", "", "box2", "allowlist") == 1);
    arg = 99;
    CHECK(wait_for(^bool { return ravine_mac_poll_event(&arg) == RAVINE_MAC_RECIPE_DONE; }) && arg == 0);
    CHECK(ravine_mac_recipe_error(errbuf, 5) == 0);
    CHECK(ravine_mac_recipe_error(NULL, sizeof errbuf) == 0);
    uint64_t err_len = ravine_mac_recipe_error(errbuf, sizeof errbuf);
    CHECK(err_len > 0 && [rv_text(errbuf, err_len) isEqualToString:@"recipe failed: disk full"]);
    recorded = [NSString stringWithContentsOfFile:argsLog encoding:NSUTF8StringEncoding error:nil];
    CHECK([recorded isEqualToString:@"computers\nsetup\n--recipe\nfail-recipe\n--data\n/tmp/d\n--\nbox2\nallowlist\n"]);

    // Concurrent-run rejection while a recipe is in flight, then next run succeeds after completion.
    drain();
    CHECK(start_recipe_c("/ignored/path", "/tmp/d", "slow-recipe", "", "box3", "isolated") == 1);
    CHECK(start_recipe_c("/ignored/path", "/tmp/d", "dev", "", "box4", "isolated") == 0);
    arg = 99;
    CHECK(wait_for(^bool { return ravine_mac_poll_event(&arg) == RAVINE_MAC_RECIPE_DONE; }) && arg == 1);

    // Launch failure (missing executable) pushes RAVINE_MAC_RECIPE_DONE with arg == 0 and error message.
    setenv("RAVINE_CLI_BIN", "/nonexistent/ravine-cli-missing", 1);
    drain();
    CHECK(start_recipe_c("/ignored/path", "/tmp/d", "dev", "", "box5", "isolated") == 1);
    arg = 99;
    CHECK(wait_for(^bool { return ravine_mac_poll_event(&arg) == RAVINE_MAC_RECIPE_DONE; }) && arg == 0);
    err_len = ravine_mac_recipe_error(errbuf, sizeof errbuf);
    CHECK(err_len > 0);

    unsetenv("RAVINE_CLI_BIN");
    [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
}

// Runs `body` as the `ravine` that sets up from a recipe, and waits for it to end. Answers how many seconds that
// took, or -1 when it did not start or had not ended after 5: `ok` then says nothing.
static double ran_recipe(NSString *folder, NSString *body, bool *ok) {
    NSString *script = [folder stringByAppendingPathComponent:@"ravine.sh"];
    CHECK([[@"#!/bin/sh\n" stringByAppendingString:body] writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    CHECK(chmod(script.UTF8String, 0700) == 0);
    setenv("RAVINE_CLI_BIN", script.UTF8String, 1);
    drain();
    __block uint64_t arg = 99;
    NSDate *start = NSDate.now;
    bool ended = start_recipe_c("/ignored/path", "/tmp/d", "dev", "", "box", "isolated") == 1
        && wait_for(^bool { return ravine_mac_poll_event(&arg) == RAVINE_MAC_RECIPE_DONE; });
    *ok = arg == 1;
    return ended ? -start.timeIntervalSinceNow : -1;
}

// What the last recipe that failed said, which is always text; nil when it is not.
static NSString *recipe_said(void) {
    uint8_t said[4096];
    uint64_t len = ravine_mac_recipe_error(said, sizeof said);
    return [[NSString alloc] initWithBytes:said length:len encoding:NSUTF8StringEncoding];
}

// A `ravine` that hangs, one that does not listen when it is asked to end, and one that leaves a program behind with
// its output open: each run ends, and the next one starts. What hangs does so for 8 seconds, longer than a run is waited
// for, so one that ended was not waited out.
static void test_recipe_ends(void) {
    NSString *folder = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
    bool ok = false;
    double took = 0;

    setenv("RAVINE_RECIPE_TIMEOUT_MS", "200", 1);
    took = ran_recipe(folder, @"exec sleep 8\n", &ok);
    CHECK(took >= 0.2 && !ok);
    CHECK([recipe_said() isEqualToString:@"ravine had not finished after 0.2 seconds, and was stopped."]);
    // The next one has the usual limit: a busy Mac may take longer than this one to start a program.
    unsetenv("RAVINE_RECIPE_TIMEOUT_MS");
    CHECK(ran_recipe(folder, @"exit 0\n", &ok) >= 0 && ok && recipe_said().length == 0);
    setenv("RAVINE_RECIPE_TIMEOUT_MS", "200", 1);

    took = ran_recipe(folder, @"trap '' TERM\ni=0\nwhile [ $i -lt 80 ]; do sleep 0.1; i=$((i + 1)); done\n", &ok);
    CHECK(took >= 0.2 && !ok && [recipe_said() hasSuffix:@"was stopped."]);

    // A limit that is none is not taken for one.
    for (NSString *none in @[@"0", @"-5", @"soon", @"200ms", @""]) {
        setenv("RAVINE_RECIPE_TIMEOUT_MS", none.UTF8String, 1);
        took = ran_recipe(folder, @"sleep 0.3\n", &ok);
        CHECK(took >= 0.3 && ok);
    }
    unsetenv("RAVINE_RECIPE_TIMEOUT_MS");

    // It ended, and a program it started has its output still open: how it ended is known without that one.
    took = ran_recipe(folder, @"sleep 8 &\necho 'recipe failed: no disk'\nexit 1\n", &ok);
    CHECK(took >= 0 && !ok && [recipe_said() isEqualToString:@"recipe failed: no disk"]);
    took = ran_recipe(folder, @"(i=0; while [ $i -lt 80 ]; do echo still here; sleep 0.1; i=$((i + 1)); done) &\nexit 0\n", &ok);
    CHECK(took >= 0 && ok);
    took = ran_recipe(folder, @"exit 3\n", &ok);
    CHECK(took >= 0 && !ok && [recipe_said() isEqualToString:@"ravine exited with 3"]);

    unsetenv("RAVINE_CLI_BIN");
    [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
}

// Starts `body` as the `ravine` that sets up from a recipe, in `folder`, and returns once it made the file `begun` there
// and what it said until then is read. Its limit is the usual one when `limit_ms` is NULL.
static bool begun_recipe(NSString *folder, const char *limit_ms, NSString *body) {
    NSString *script = [folder stringByAppendingPathComponent:@"ravine.sh"], *begun = [folder stringByAppendingPathComponent:@"begun"];
    for (NSString *one in @[@"begun", @"go"]) [NSFileManager.defaultManager removeItemAtPath:[folder stringByAppendingPathComponent:one] error:nil];
    NSString *text = [NSString stringWithFormat:@"#!/bin/sh\ncd '%@'\n%@", folder, body];
    CHECK([text writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:nil] && chmod(script.UTF8String, 0700) == 0);
    setenv("RAVINE_CLI_BIN", script.UTF8String, 1);
    if (limit_ms) setenv("RAVINE_RECIPE_TIMEOUT_MS", limit_ms, 1);
    else unsetenv("RAVINE_RECIPE_TIMEOUT_MS");
    drain();
    bool is_there = start_recipe_c("/ignored/path", "/tmp/d", "dev", "srv1", "box", "isolated") == 1
        && wait_for(^bool { return [NSFileManager.defaultManager fileExistsAtPath:begun]; });
    wait_up_to(0.2, ^bool { return false; });
    return is_there;
}

// Whether the recipe under way ends within `seconds`, and in `ok` whether it was done.
static bool recipe_ends(double seconds, bool *ok) {
    __block uint64_t arg = 99;
    bool ended = wait_up_to(seconds, ^bool { return ravine_mac_poll_event(&arg) == RAVINE_MAC_RECIPE_DONE; });
    *ok = arg == 1;
    return ended;
}

// A `ravine` that hangs with a program of its own, which NSTask has in one process group with it: both end. Where neither
// listens, or that program alone does not, it is killed all the same, and does not go on by itself.
static void test_recipe_group(void) {
    NSString *folder = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
    for (NSArray<NSString *> *traps in @[@[@"", @""], @[@"trap '' TERM", @"trap '' TERM"], @[@"", @"trap '' TERM"]]) {
        bool ok = false;
        // The time of the shim goes by only once the program is there.
        g_held_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        CHECK(begun_recipe(folder, "400", [NSString stringWithFormat:
            @"%@\n(%@; exec sh -c 'echo $$ > pid; touch begun; sleep 30') &\nwait\nsleep 30\n", traps[0], traps[1].length > 0 ? traps[1] : @":"]));
        pid_t left = [NSString stringWithContentsOfFile:[folder stringByAppendingPathComponent:@"pid"] encoding:NSUTF8StringEncoding error:nil].intValue;
        CHECK(left > 1 && kill(left, 0) == 0 && getpgid(left) != getpgrp() && getpgid(left) != left);
        g_held_ns = 0;
        CHECK(recipe_ends(4, &ok) && !ok && [recipe_said() isEqualToString:@"ravine had not finished after 0.4 seconds, and was stopped."]);
        bool is_gone = left > 1 && wait_up_to(1, ^bool { return kill(left, 0) != 0; });
        CHECK(is_gone);
        if (left > 1 && !is_gone) kill(-getpgid(left), SIGKILL);
    }
    unsetenv("RAVINE_CLI_BIN");
    unsetenv("RAVINE_RECIPE_TIMEOUT_MS");
    [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
}

static volatile sig_atomic_t g_fork_race_term;
static int g_fork_race_pipe_w = -1;

static void fork_race_on_term(int sig) {
    (void)sig;
    g_fork_race_term = 1;
    if (g_fork_race_pipe_w >= 0) {
        char b = 1;
        ssize_t n = write(g_fork_race_pipe_w, &b, 1);
        (void)n;
    }
}

static void fork_race_record_pid(int fd, pid_t pid) {
    char buf[32];
    int len = snprintf(buf, sizeof buf, "%d\n", (int)pid);
    if (len > 0) {
        ssize_t n = write(fd, buf, (size_t)len);
        (void)n;
    }
}

// The other half of test_recipe_fork_race, running as NSTask's process-group leader: spawns a SIGTERM-ignoring
// grandchild that forks rapid SIGTERM-ignoring sub-children right as SIGTERM arrives (covering both a leader that
// exits on SIGTERM and one that ignores termination until SIGKILL).
static int fork_race(const char *folder, int keep_leader_alive) {
    char pids_path[1024], begun_path[1024];
    snprintf(pids_path, sizeof pids_path, "%s/pids", folder);
    snprintf(begun_path, sizeof begun_path, "%s/begun", folder);
    int pids_fd = open(pids_path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
    if (pids_fd < 0) return 2;

    int notify[2];
    if (pipe(notify) != 0) {
        close(pids_fd);
        return 2;
    }
    (void)fcntl(notify[0], F_SETFD, FD_CLOEXEC);
    (void)fcntl(notify[1], F_SETFD, FD_CLOEXEC);

    // Record leader PID first (equals process group ID).
    fork_race_record_pid(pids_fd, getpid());

    g_fork_race_term = 0;
    g_fork_race_pipe_w = notify[1];
    struct sigaction sa = { .sa_handler = fork_race_on_term };
    sigemptyset(&sa.sa_mask);
    sigaction(SIGTERM, &sa, NULL);

    pid_t gc = fork();
    if (gc < 0) return 2;
    if (gc == 0) {
        signal(SIGTERM, SIG_IGN);
        close(notify[1]);
        fork_race_record_pid(pids_fd, getpid());
        int bfd = open(begun_path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
        if (bfd >= 0) close(bfd);
        char b = 0;
        while (read(notify[0], &b, 1) < 0 && errno == EINTR) {}
        close(notify[0]);
        // Fork rapid SIGTERM-ignoring sub-children across the stop -> SIGKILL window (capped at 30).
        for (int i = 0; i < 30; i++) {
            pid_t sub = fork();
            if (sub == 0) {
                signal(SIGTERM, SIG_IGN);
                fork_race_record_pid(pids_fd, getpid());
                close(pids_fd);
                for (int s = 0; s < 300; s++) usleep(100 * 1000);
                _exit(0);
            }
            if (sub > 0) fork_race_record_pid(pids_fd, sub);
            usleep(15 * 1000);
        }
        close(pids_fd);
        for (int s = 0; s < 300; s++) usleep(100 * 1000);
        _exit(0);
    }

    close(notify[0]);
    if (!keep_leader_alive) {
        while (!g_fork_race_term) usleep(5 * 1000);
        close(notify[1]);
        close(pids_fd);
        _exit(0);
    }
    for (int s = 0; s < 300; s++) usleep(100 * 1000);
    close(notify[1]);
    close(pids_fd);
    _exit(0);
}

// Regression test for repeated-SIGKILL cleanup of fork-racing descendants (shell_shim.m:run_bounded):
// spawns a leader + SIGTERM-ignoring grandchild that forks rapid SIGTERM-ignoring sub-children right as
// SIGTERM arrives, and proves 0 survivors remain after run_bounded returns AND stop time stays bounded.
static void test_recipe_fork_race(void) {
    NSString *folder = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *exe = NSBundle.mainBundle.executableURL.path;
    NSString *pidsFile = [folder stringByAppendingPathComponent:@"pids"];

    for (int keep_leader_alive = 0; keep_leader_alive <= 1; keep_leader_alive++) {
        [NSFileManager.defaultManager removeItemAtPath:pidsFile error:nil];
        bool ok = false;
        g_held_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        NSString *body = [NSString stringWithFormat:@"exec '%@' --fork-race '%@' %d\n", exe, folder, keep_leader_alive];
        CHECK(begun_recipe(folder, "300", body));
        NSDate *released = NSDate.now;
        g_held_ns = 0;
        CHECK(recipe_ends(4, &ok) && !ok && [recipe_said() isEqualToString:@"ravine had not finished after 0.3 seconds, and was stopped."]);
        double elapsed = -released.timeIntervalSinceNow;
        // 300ms timeout + 300ms stop grace + <=250ms repeated-SIGKILL drain must finish well under 2.0s.
        CHECK(elapsed >= 0.3 && elapsed < 2.0);

        NSString *raw = [NSString stringWithContentsOfFile:pidsFile encoding:NSUTF8StringEncoding error:nil];
        NSMutableOrderedSet<NSNumber *> *pids = [NSMutableOrderedSet new];
        for (NSString *line in [raw componentsSeparatedByString:@"\n"]) {
            int p = line.intValue;
            if (p > 1) [pids addObject:@(p)];
        }
        // Leader + grandchild + multiple sub-children forked on SIGTERM.
        CHECK(pids.count >= 4);
        pid_t pgid = pids.count > 0 ? (pid_t)pids.firstObject.intValue : -1;
        CHECK(pgid > 1 && pgid != getpgrp());
        bool group_gone = pgid > 1 && wait_up_to(0.25, ^bool { return kill(-pgid, 0) != 0 && errno == ESRCH; });
        CHECK(group_gone);
        int survivors = 0;
        for (NSNumber *num in pids) {
            pid_t p = (pid_t)num.intValue;
            if (kill(p, 0) == 0) survivors++;
        }
        if (survivors > 0) printf("  keep_leader_alive=%d: %d survivor(s) in pgrp %d\n", keep_leader_alive, survivors, pgid);
        CHECK(survivors == 0);
        if (pgid > 1 && (!group_gone || survivors > 0)) kill(-pgid, SIGKILL);
    }

    unsetenv("RAVINE_CLI_BIN");
    unsetenv("RAVINE_RECIPE_TIMEOUT_MS");
    [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
}

// The usual limit is past what `ravine` itself allows a setup on a server, two steps of 80 minutes, and what the recipe
// said until then is told with it.
static void test_recipe_limit(void) {
    NSString *folder = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
    enum { MINUTE_MS = 60 * 1000 };
    bool ok = false;

    CHECK(begun_recipe(folder, NULL, @"touch begun\ni=0\nwhile [ $i -lt 120 ]; do echo 'Building the disk'; sleep 0.05; i=$((i + 1)); done\n"));
    bool has_ended = false;
    for (int minutes = 11; minutes < 200 && !has_ended; minutes += 53) { // 11, 64, 117, 170
        g_ahead_ms = (uint64_t)minutes * MINUTE_MS;
        has_ended = recipe_ends(0.2, &ok);
        if (has_ended) printf("  stopped after %d minutes: %s\n", minutes, recipe_said().UTF8String);
        CHECK(!has_ended);
    }
    if (!has_ended) {
        g_ahead_ms = 190 * MINUTE_MS + 1000;
        CHECK(!recipe_ends(0.2, &ok));
        g_ahead_ms = 200 * MINUTE_MS;
        CHECK(recipe_ends(3, &ok) && !ok);
        NSString *said = recipe_said();
        CHECK([said hasPrefix:@"ravine had not finished after 200 minutes, and was stopped. It last said:\nBuilding the disk\n"]);
        CHECK([said hasSuffix:@"\nBuilding the disk"]);
    }
    g_ahead_ms = 0;

    // Singular "1 second" and INT_MAX ms (no scientific notation). Hold the shim's clock while /bin/sh starts
    // so a busy Mac cannot expire the 1000 ms budget before `touch begun` runs (as in test_recipe_group).
    g_held_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    CHECK(begun_recipe(folder, "1000", @"touch begun\nwhile :; do echo; sleep 0.05; done\n"));
    g_held_ns = 0;
    g_ahead_ms = 1000;
    CHECK(recipe_ends(3, &ok) && !ok);
    CHECK([recipe_said() isEqualToString:@"ravine had not finished after 1 second, and was stopped."]);
    g_ahead_ms = 0;

    CHECK(begun_recipe(folder, "2147483647", @"touch begun\nwhile :; do echo; sleep 0.05; done\n"));
    g_ahead_ms = 2147483647ULL;
    CHECK(recipe_ends(3, &ok) && !ok);
    CHECK([recipe_said() isEqualToString:@"ravine had not finished after 2147483.647 seconds, and was stopped."]);
    g_ahead_ms = 0;

    // More than there is room for: what is left out is the oldest of it, never its end, and never part of a character.
    CHECK(begun_recipe(folder, NULL, @"i=0\nwhile [ $i -lt 300 ]; do printf 'éééééééé'; i=$((i + 1)); done\nprintf ' the last of it'\ntouch begun\n"
                                "while [ ! -e go ]; do sleep 0.02; echo; done\n"));
    g_ahead_ms = 201 * MINUTE_MS;
    CHECK(recipe_ends(3, &ok) && !ok);
    g_ahead_ms = 0;
    NSString *said = recipe_said();
    NSUInteger bytes = [said lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    CHECK([said hasPrefix:@"ravine had not finished after 200 minutes, and was stopped. It last said:\né"] && [said hasSuffix:@"é the last of it"]);
    CHECK(bytes > 4000 && bytes <= 4096);

    // One that ends just as its time is up was not stopped: how it ended is what is told.
    for (int turn = 0; turn < 6; turn++) {
        bool fails = turn % 2 == 1;
        CHECK(begun_recipe(folder, NULL, [NSString stringWithFormat:@"echo 'recipe failed: no disk'\ntouch begun\nwhile [ ! -e go ]; do sleep 0.02; done\nexit %d\n", fails]));
        g_ahead_ms = 201 * MINUTE_MS;
        CHECK([NSFileManager.defaultManager createFileAtPath:[folder stringByAppendingPathComponent:@"go"] contents:nil attributes:nil]);
        CHECK(recipe_ends(3, &ok) && ok == !fails);
        CHECK([recipe_said() isEqualToString:fails ? @"recipe failed: no disk" : @""]);
        g_ahead_ms = 0;
    }

    // Repeated failed launches (missing binary) must not leak file descriptors.
    NSString *missing = [folder stringByAppendingPathComponent:@"does-not-exist"];
    setenv("RAVINE_CLI_BIN", missing.UTF8String, 1);
    unsetenv("RAVINE_RECIPE_TIMEOUT_MS");
    int (^open_fds)(void) = ^int {
        int count = 0;
        for (int fd = 0; fd < 256; fd++) if (fcntl(fd, F_GETFD) != -1) count++;
        return count;
    };
    CHECK(start_recipe_c("/ignored/path", "/tmp/d", "dev", "", "box", "isolated") == 1 && recipe_ends(2, &ok) && !ok);
    int fds_before = open_fds();
    for (int i = 0; i < 20; i++) {
        CHECK(start_recipe_c("/ignored/path", "/tmp/d", "dev", "", "box", "isolated") == 1);
        CHECK(recipe_ends(2, &ok) && !ok);
    }
    int fds_after = open_fds();
    CHECK(fds_after == fds_before);

    unsetenv("RAVINE_CLI_BIN");
    [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
}

static void test_recipe_stop(void) {
    CHECK(ravine_mac_recipe_is_running() == 0);
    ravine_mac_stop_recipe(); // safe no-op when idle
    CHECK(ravine_mac_recipe_is_running() == 0);

    NSString *folder = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
    bool ok = false;

    // Active recipe with a grandchild in its process group: stop_recipe terminates the whole group cleanly.
    CHECK(begun_recipe(folder, NULL, @"(exec sh -c 'echo $$ > pid; touch begun; sleep 30') &\nwait\nsleep 30\n"));
    CHECK(ravine_mac_recipe_is_running() == 1);
    pid_t child = [NSString stringWithContentsOfFile:[folder stringByAppendingPathComponent:@"pid"] encoding:NSUTF8StringEncoding error:nil].intValue;
    CHECK(child > 1 && kill(child, 0) == 0);
    ravine_mac_stop_recipe();
    CHECK(recipe_ends(3, &ok) && !ok);
    CHECK(ravine_mac_recipe_is_running() == 0);
    CHECK([recipe_said() isEqualToString:@"The recipe was stopped."]);
    bool child_gone = child > 1 && wait_up_to(1, ^bool { return kill(child, 0) != 0; });
    CHECK(child_gone);
    if (child > 1 && !child_gone) kill(-getpgid(child), SIGKILL);

    // Even a SIGTERM-ignoring recipe is escalated to SIGKILL and cleaned up by stop_recipe.
    // Hold the shim clock while /bin/sh starts (as in test_recipe_group) so stop_recipe, not timeout, triggers the stop.
    g_held_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    CHECK(begun_recipe(folder, "400", @"trap '' TERM\n(trap '' TERM; exec sh -c 'echo $$ > pid2; touch begun; sleep 30') &\nwait\nsleep 30\n"));
    CHECK(ravine_mac_recipe_is_running() == 1);
    pid_t stubborn = [NSString stringWithContentsOfFile:[folder stringByAppendingPathComponent:@"pid2"] encoding:NSUTF8StringEncoding error:nil].intValue;
    CHECK(stubborn > 1 && kill(stubborn, 0) == 0);
    ravine_mac_stop_recipe();
    g_held_ns = 0;
    CHECK(recipe_ends(3, &ok) && !ok);
    CHECK(ravine_mac_recipe_is_running() == 0);
    CHECK([recipe_said() isEqualToString:@"The recipe was stopped."]);
    bool stubborn_gone = stubborn > 1 && wait_up_to(1, ^bool { return kill(stubborn, 0) != 0; });
    CHECK(stubborn_gone);
    if (stubborn > 1 && !stubborn_gone) kill(-getpgid(stubborn), SIGKILL);

    // Leader closes stdout and exits immediately on SIGTERM while a SIGTERM-ignoring grandchild stays alive:
    // stop_recipe must STILL run the SIGKILL sweep and never orphan the grandchild.
    g_held_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    CHECK(begun_recipe(folder, "400", @"(trap '' TERM; exec sh -c 'echo $$ > pid3; touch begun; exec sleep 30' </dev/null >/dev/null 2>&1) &\nexec >/dev/null 2>&1\nexec sleep 30\n"));
    CHECK(ravine_mac_recipe_is_running() == 1);
    pid_t orphan = [NSString stringWithContentsOfFile:[folder stringByAppendingPathComponent:@"pid3"] encoding:NSUTF8StringEncoding error:nil].intValue;
    CHECK(orphan > 1 && kill(orphan, 0) == 0);
    ravine_mac_stop_recipe();
    g_held_ns = 0;
    CHECK(recipe_ends(3, &ok) && !ok);
    CHECK(ravine_mac_recipe_is_running() == 0);
    CHECK([recipe_said() isEqualToString:@"The recipe was stopped."]);
    bool orphan_gone = orphan > 1 && wait_up_to(1, ^bool { return kill(orphan, 0) != 0; });
    CHECK(orphan_gone);
    if (orphan > 1 && !orphan_gone) kill(-getpgid(orphan), SIGKILL);

    // Immediate stop right after start must finish promptly (no 10s hang).
    NSString *immScript = [folder stringByAppendingPathComponent:@"imm.sh"];
    CHECK([@"#!/bin/sh\nsleep 30\n" writeToFile:immScript atomically:YES encoding:NSUTF8StringEncoding error:nil] && chmod(immScript.UTF8String, 0700) == 0);
    setenv("RAVINE_CLI_BIN", immScript.UTF8String, 1);
    unsetenv("RAVINE_RECIPE_TIMEOUT_MS");
    drain();
    NSDate *immStart = NSDate.now;
    CHECK(start_recipe_c("/ignored/path", "/tmp/d", "dev", "", "box", "isolated") == 1);
    ravine_mac_stop_recipe();
    CHECK(recipe_ends(3, &ok) && !ok && -immStart.timeIntervalSinceNow < 2.0);
    CHECK(ravine_mac_recipe_is_running() == 0);

    // Stop arriving during the 250 ms drain after leader already exited 0 must report RECIPE_ENDED (ok == 1).
    NSString *drainScript = [folder stringByAppendingPathComponent:@"drain.sh"];
    NSString *exitedMark = [folder stringByAppendingPathComponent:@"exited"];
    NSString *drainBody = [NSString stringWithFormat:@"#!/bin/sh\n(sleep 2) &\ntouch '%@'\nexit 0\n", exitedMark];
    CHECK([drainBody writeToFile:drainScript atomically:YES encoding:NSUTF8StringEncoding error:nil] && chmod(drainScript.UTF8String, 0700) == 0);
    setenv("RAVINE_CLI_BIN", drainScript.UTF8String, 1);
    setenv("RAVINE_RECIPE_TIMEOUT_MS", "400", 1);
    drain();
    // Hold the shim clock while the newly written script starts so cold XProtect/exec latency never trips 400 ms.
    g_held_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    CHECK(start_recipe_c("/ignored/path", "/tmp/d", "dev", "", "box", "isolated") == 1);
    CHECK(wait_for(^bool { return [NSFileManager.defaultManager fileExistsAtPath:exitedMark]; }));
    wait_up_to(0.05, ^bool { return false; });
    ravine_mac_stop_recipe();
    g_held_ns = 0;
    CHECK(recipe_ends(3, &ok) && ok);
    CHECK(ravine_mac_recipe_is_running() == 0);
    CHECK(recipe_said().length == 0);

    // Lost child exit status (inherited SIGCHLD == SIG_IGN) must fail closed, never report success.
    NSString *failScript = [folder stringByAppendingPathComponent:@"fail7.sh"];
    CHECK([@"#!/bin/sh\nexit 7\n" writeToFile:failScript atomically:YES encoding:NSUTF8StringEncoding error:nil]
        && chmod(failScript.UTF8String, 0700) == 0);
    setenv("RAVINE_CLI_BIN", failScript.UTF8String, 1);
    unsetenv("RAVINE_RECIPE_TIMEOUT_MS");
    drain();
    struct sigaction prev_chld = { 0 }, ign_chld = { 0 };
    ign_chld.sa_handler = SIG_IGN;
    CHECK(sigaction(SIGCHLD, &ign_chld, &prev_chld) == 0);
    CHECK(start_recipe_c("/ignored/path", "/tmp/d", "dev", "", "box", "isolated") == 1);
    CHECK(recipe_ends(3, &ok) && !ok);
    CHECK(ravine_mac_recipe_is_running() == 0);
    CHECK(sigaction(SIGCHLD, &prev_chld, NULL) == 0);

    unsetenv("RAVINE_CLI_BIN");
    unsetenv("RAVINE_RECIPE_TIMEOUT_MS");
    [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
}

// How a recipe that this process starts ends, with no window to run: 1 when it was done, 0 when it failed.
static uint64_t recipe_alone(void) {
    uint64_t arg = 99;
    if (start_recipe_c("/ignored/path", "/tmp/d", "dev", "", "box", "isolated") != 1) return arg;
    for (int i = 0; i < 1000 && ravine_mac_poll_event(&arg) != RAVINE_MAC_RECIPE_DONE; i++) usleep(5000);
    return arg;
}

// The other half of test_recipe_starved, in a process of its own: sets up with `ravine` and `room` descriptors left to
// open, then with as many as before. Exits 0 when the first could not be started, 1 when it was done, and else 2.
static int starve(int room, const char *ravine) {
    enum { MOST = 256 };
    int filler[MOST], n = 0;
    setenv("RAVINE_CLI_BIN", "/usr/bin/true", 1);
    if (recipe_alone() != 1) return 2; // what the first of all opens, and leaves open, is open
    struct rlimit few = { .rlim_cur = MOST, .rlim_max = MOST };
    if (setrlimit(RLIMIT_NOFILE, &few) != 0) return 2;
    while (n < MOST && (filler[n] = open("/dev/null", O_RDONLY | O_CLOEXEC)) >= 0) n++;
    if (n < room) return 2;
    for (int i = 0; i < room; i++) close(filler[--n]);
    setenv("RAVINE_CLI_BIN", ravine, 1);
    uint64_t was_done = recipe_alone();
    setenv("RAVINE_CLI_BIN", "/usr/bin/true", 1);
    NSString *said = recipe_said();
    while (n > 0) close(filler[--n]);
    if (was_done > 1 || (was_done == 0) != (said.length > 0) || recipe_alone() != 1) return 2;
    return was_done == 0 && [said isEqualToString:@"The ravine command could not be started."] ? 0 : 1;
}

// A Ravine that has no descriptor left to open starts no recipe, says so, and goes on. Each pipe of a run takes two: with
// 1 left it has neither, with 3 only the first. The recipe goes on for longer than its output is waited for once it ended.
static void test_recipe_starved(void) {
    enum { ROOMS = 13, PIPES = 4 };
    NSString *script = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    CHECK([@"#!/bin/sh\nsleep 0.6\n" writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:nil] && chmod(script.UTF8String, 0700) == 0);
    NSMutableArray<NSTask *> *all = [NSMutableArray new];
    for (int room = 0; room < ROOMS; room++) {
        NSTask *starved = [NSTask new];
        starved.executableURL = NSBundle.mainBundle.executableURL;
        starved.arguments = @[@"--starve", @(room).stringValue, script];
        starved.standardInput = NSFileHandle.fileHandleWithNullDevice;
        starved.standardError = NSFileHandle.fileHandleWithNullDevice;
        CHECK([starved launchAndReturnError:nil]);
        [all addObject:starved];
    }
    for (int room = 0; room < ROOMS; room++) {
        NSTask *starved = all[(NSUInteger)room];
        [starved waitUntilExit];
        bool has_crashed = starved.terminationReason != NSTaskTerminationReasonExit;
        bool is_right = !has_crashed && (starved.terminationStatus == 0 || (room >= PIPES && starved.terminationStatus == 1));
        if (!is_right) printf("  with %d left: %s %d\n", room, has_crashed ? "signal" : "exit", starved.terminationStatus);
        CHECK(is_right);
    }
    [NSFileManager.defaultManager removeItemAtPath:script error:nil];
}

// What a `ravine` that says much says last is why it failed: that is what is kept, as text, whatever is cut.
static void test_recipe_says_why(void) {
    NSString *folder = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
    bool ok = false;
    NSString *last = @"recipe failed: « ripgrep » is not in the catalog";
    // 12 KiB of é, two bytes each, then a line one byte longer: one of the two cuts falls inside an é.
    for (NSString *pad in @[@"", @"x"]) {
        NSString *body = [NSString stringWithFormat:@"i=0\nwhile [ $i -lt 96 ]; do printf '%@'; i=$((i + 1)); done\nprintf '\\n%@%@\\n' >&2\nexit 1\n",
            [@"" stringByPaddingToLength:64 withString:@"é" startingAtIndex:0], pad, last];
        CHECK(ran_recipe(folder, body, &ok) >= 0 && !ok);
        NSString *said = recipe_said();
        NSUInteger bytes = [said lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
        CHECK([said hasSuffix:[@"\n" stringByAppendingString:[pad stringByAppendingString:last]]]);
        CHECK([said hasPrefix:@"é"] && bytes > 4090 && bytes <= 4096);
    }
    // Bytes that are no text do not hide the text around them.
    CHECK(ran_recipe(folder, @"printf 'disk \\377\\355\\240\\200 full \\342\\202'\nexit 1\n", &ok) >= 0 && !ok);
    CHECK([recipe_said() isEqualToString:@"disk ???? full"]);

    unsetenv("RAVINE_CLI_BIN");
    [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
}

static NSArray<NSString *> *lines_of(NSString *file) {
    NSString *text = [NSString stringWithContentsOfFile:file encoding:NSUTF8StringEncoding error:nil];
    return [text hasSuffix:@"\n"] ? [[text substringToIndex:text.length - 1] componentsSeparatedByString:@"\n"] : @[];
}

// Asks this process what it is doing, as `kill -USR1` does, and answers the line it adds to `file`.
static NSDictionary *told(NSString *file) {
    NSUInteger before = lines_of(file).count;
    CHECK(kill(getpid(), SIGUSR1) == 0);
    CHECK(wait_for(^bool { return lines_of(file).count > before; }) && lines_of(file).count == before + 1);
    NSData *last = [lines_of(file).lastObject dataUsingEncoding:NSUTF8StringEncoding];
    id answer = last ? [NSJSONSerialization JSONObjectWithData:last options:0 error:nil] : nil;
    return [answer isKindOfClass:NSDictionary.class] ? answer : nil;
}

static NSArray *sides(NSRect r) { return @[@(NSMinX(r)), @(NSMinY(r)), @(NSWidth(r)), @(NSHeight(r))]; }

static void test_signal(void) {
    struct sigaction now;
    sigaction(SIGUSR1, NULL, &now);
    CHECK(now.sa_handler == SIG_IGN);
    if (now.sa_handler != SIG_IGN) return; // The signal would end this program.
    NSString *folder = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *file = [folder stringByAppendingPathComponent:@"trace.jsonl"], *symLink = [folder stringByAppendingPathComponent:@"link"];
    NSString *errors = [folder stringByAppendingPathComponent:@"errors"];

    // When RAVINE_TRACE is off or unset, SIGUSR1 must never create or write RAVINE_TRACE_FILE (nor stderr).
    for (NSString *mode in @[@"off", @"0", @"false", @"no", @"disabled", @""]) {
        NSString *untouched = [folder stringByAppendingPathComponent:[NSString stringWithFormat:@"off-%@.jsonl", mode.length ? mode : @"unset"]];
        if (mode.length > 0) setenv("RAVINE_TRACE", mode.UTF8String, 1);
        else unsetenv("RAVINE_TRACE");
        setenv("RAVINE_TRACE_FILE", untouched.UTF8String, 1);
        rv_trace_reset_for_test();
        int kept = dup(STDERR_FILENO), err_fd = open(errors.UTF8String, O_WRONLY | O_CREAT | O_TRUNC, 0600);
        dup2(err_fd, STDERR_FILENO);
        close(err_fd);
        CHECK(kill(getpid(), SIGUSR1) == 0);
        wait_up_to(0.15, ^bool { return false; });
        dup2(kept, STDERR_FILENO);
        close(kept);
        struct stat est;
        CHECK(![NSFileManager.defaultManager fileExistsAtPath:untouched]);
        CHECK(stat(errors.UTF8String, &est) == 0 && est.st_size == 0);
    }

    setenv("RAVINE_TRACE", "full", 1);
    setenv("RAVINE_TRACE_FILE", file.UTF8String, 1);
    rv_trace_reset_for_test();

    ravine_mac_configure_main_window(g_host);
    ravine_mac_set_appearance(RAVINE_MAC_LOOK_DARK);
    const uint64_t comp_ids[2] = { 1, 2 };
    const char *comp_names = "alpha-box\nbeta-box";
    ravine_mac_set_menus(comp_ids, 2, (const uint8_t *)comp_names, strlen(comp_names), RAVINE_MAC_CAN_INSPECT);
    ravine_mac_set_status_item(2, true);
    uint8_t masked[20];
    for (size_t i = 0; i < sizeof masked; i++) masked[i] = (uint8_t)~("abcdefghijklmnopqrstuvwxyz234567"[arc4random_uniform(32)]);
    ravine_mac_secret_show(g_host, 500, 60, 200, 28, true);
    ravine_mac_secret_focus(g_host);
    type(masked, sizeof masked);
    drain();
    for (uint32_t i = 0; i < 3; i++) rv_push(RAVINE_MAC_PANE_KEY, i);
    NSDictionary *said = told(file);
    CHECK([said[@"event"] isEqual:@"ravine_mac.sigusr1"] && [said[@"pid"] isEqual:@(getpid())]);
    CHECK([said[@"main"][@"visible"] isEqual:@(window().visible)] && [said[@"main"][@"frame"] isEqual:sides(window().frame)]);
    CHECK([said[@"deck"] isEqual:NSNull.null] && [said[@"previews"] isEqual:@0] && [said[@"events"] isEqual:@3]);
    CHECK([said[@"dark"] isEqual:@YES] && [said[@"look"] isEqual:@"dark"]);
    CHECK([said[@"more_contrast"] isEqual:@(NSWorkspace.sharedWorkspace.accessibilityDisplayShouldIncreaseContrast)]);
    CHECK([said[@"less_motion"] isEqual:@(NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion)]);
    CHECK([said[@"connected"] isEqual:@YES] && [said[@"waiting"] isEqual:@2]);
    CHECK([said[@"computers"] isEqual:@[@"alpha-box", @"beta-box"]]);
    CHECK([said[@"materials"] isEqual:@"metallib"] || [said[@"materials"] isEqual:@"msl"]);
    ravine_mac_set_menus(NULL, 0, NULL, 0, 0);
    ravine_mac_set_status_item(0, false);
    NSData *line NS_VALID_UNTIL_END_OF_SCOPE = [lines_of(file).lastObject dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t clear[sizeof masked];
    for (size_t i = 0; i < sizeof masked; i++) clear[i] = (uint8_t)~masked[i];
    CHECK(line.length > 0 && !memmem(line.bytes, line.length, clear, sizeof clear));
    memset_s(clear, sizeof clear, 0, sizeof clear);
    ravine_mac_secret_hide(g_host);
    drain();
    struct stat made;
    CHECK(stat(file.UTF8String, &made) == 0 && (made.st_mode & 0777) == 0600);

    // Rapid back-to-back SIGUSR1 within the 1.0s cooldown is rate-limited.
    NSUInteger count_before_flood = lines_of(file).count;
    CHECK(kill(getpid(), SIGUSR1) == 0);
    wait_up_to(0.2, ^bool { return lines_of(file).count > count_before_flood; });
    CHECK(lines_of(file).count == count_before_flood);

    // After the 1.0s cooldown passes, a deck and preview show up in the next dump.
    wait_up_to(0.95, ^bool { return false; });
    uint64_t deck = open_deck();
    ravine_mac_configure_deck(deck);
    CHECK(open_preview(9, 1, whole_key, "http://3000.c7.localhost:49152/") == 1);
    said = told(file);
    CHECK([said[@"deck"][@"visible"] isEqual:@NO] && [said[@"deck"][@"frame"] isEqual:sides(((__bridge NSWindow *)blood_mac_nswindow(deck)).frame)]);
    CHECK([said[@"previews"] isEqual:@1] && [said[@"events"] isEqual:@0]);
    ravine_mac_preview_close(9);
    blood_ui_close(deck);
    wait_up_to(1.05, ^bool { return false; });
    said = told(file);
    CHECK([said[@"deck"] isEqual:NSNull.null] && [said[@"previews"] isEqual:@0]);

    // Unsafe RAVINE_TRACE_FILE targets (hard link, 0644/0666 mode, FIFO with active reader, symlink, missing dir)
    // are refused without writing to the target OR silently falling back to stderr.
    NSUInteger lines = lines_of(file).count;
    NSString *hardTarget = [folder stringByAppendingPathComponent:@"hard_target"];
    NSString *hardLink = [folder stringByAppendingPathComponent:@"hard_link"];
    int ht = open(hardTarget.UTF8String, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    CHECK(ht >= 0 && close(ht) == 0 && link(hardTarget.UTF8String, hardLink.UTF8String) == 0);
    NSString *mode644 = [folder stringByAppendingPathComponent:@"mode644"];
    int m644 = open(mode644.UTF8String, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    CHECK(m644 >= 0 && close(m644) == 0 && chmod(mode644.UTF8String, 0644) == 0);
    NSString *mode666 = [folder stringByAppendingPathComponent:@"mode666"];
    int m666 = open(mode666.UTF8String, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    CHECK(m666 >= 0 && close(m666) == 0 && chmod(mode666.UTF8String, 0666) == 0);
    NSString *activeFifo = [folder stringByAppendingPathComponent:@"active_pipe"];
    CHECK(mkfifo(activeFifo.UTF8String, 0600) == 0);
    int fifo_r = open(activeFifo.UTF8String, O_RDONLY | O_NONBLOCK);
    CHECK(fifo_r >= 0);
    CHECK(symlink(file.UTF8String, symLink.UTF8String) == 0);
    NSString *missingDir = [folder stringByAppendingPathComponent:@"missing/trace.jsonl"];

    for (NSString *bad in @[hardLink, mode644, mode666, activeFifo, symLink, missingDir]) {
        wait_up_to(1.05, ^bool { return false; });
        setenv("RAVINE_TRACE", "full", 1);
        setenv("RAVINE_TRACE_FILE", bad.UTF8String, 1);
        rv_trace_reset_for_test();
        int kept = dup(STDERR_FILENO), err_fd = open(errors.UTF8String, O_WRONLY | O_CREAT | O_TRUNC, 0600);
        dup2(err_fd, STDERR_FILENO);
        close(err_fd);
        CHECK(kill(getpid(), SIGUSR1) == 0);
        wait_up_to(0.15, ^bool { return false; });
        dup2(kept, STDERR_FILENO);
        close(kept);
        struct stat est;
        CHECK(stat(errors.UTF8String, &est) == 0 && est.st_size == 0);
    }
    struct stat st_bad;
    CHECK(stat(hardTarget.UTF8String, &st_bad) == 0 && st_bad.st_size == 0);
    CHECK(stat(mode644.UTF8String, &st_bad) == 0 && st_bad.st_size == 0);
    CHECK(stat(mode666.UTF8String, &st_bad) == 0 && st_bad.st_size == 0);
    char fifo_buf[64];
    CHECK(read(fifo_r, fifo_buf, sizeof fifo_buf) <= 0);
    close(fifo_r);
    CHECK(lines_of(file).count == lines);

    // When RAVINE_TRACE names valid categories (or debug) and RAVINE_TRACE_FILE is unset, it writes to stderr.
    wait_up_to(1.05, ^bool { return false; });
    unsetenv("RAVINE_TRACE_FILE");
    setenv("RAVINE_TRACE", "input,focus", 1);
    rv_trace_reset_for_test();
    int kept = dup(STDERR_FILENO), other = open(errors.UTF8String, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    dup2(other, STDERR_FILENO);
    close(other);
    CHECK([told(errors)[@"pid"] isEqual:@(getpid())]);
    dup2(kept, STDERR_FILENO);
    close(kept);

    // Standard error is a pipe that nobody reads, and full: this program does not wait for a reader. It may write there
    // again as before, since whoever else has that pipe shares how it is written to.
    wait_up_to(1.05, ^bool { return false; });
    int full[2];
    kept = dup(STDERR_FILENO);
    CHECK(pipe(full) == 0);
    int reader = full[0];
    CHECK(fcntl(full[1], F_SETFL, O_NONBLOCK) == 0);
    static const char filler[4096];
    while (write(full[1], filler, sizeof filler) > 0 || write(full[1], filler, 1) > 0) {}
    CHECK(fcntl(full[1], F_SETFL, 0) == 0);
    dup2(full[1], STDERR_FILENO);
    close(full[1]);
    // Whoever waits is let go after 3 seconds, so that this ends either way.
    dispatch_semaphore_t passed = dispatch_semaphore_create(0), emptied = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char room[65536];
        if (dispatch_semaphore_wait(passed, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) != 0) (void)read(reader, room, sizeof room);
        dispatch_semaphore_signal(emptied);
    });
    NSDate *asked = NSDate.now;
    kill(getpid(), SIGUSR1);
    wait_up_to(0.2, ^bool { return false; });
    CHECK(-asked.timeIntervalSinceNow < 2.9);
    dispatch_semaphore_signal(passed);
    dispatch_semaphore_wait(emptied, DISPATCH_TIME_FOREVER);
    CHECK((fcntl(STDERR_FILENO, F_GETFL) & O_NONBLOCK) == 0);
    dup2(kept, STDERR_FILENO);
    close(kept);
    close(reader);

    // With nobody at the other end of standard error, this program goes on: SIGPIPE would end it here.
    wait_up_to(1.05, ^bool { return false; });
    setenv("RAVINE_TRACE", "debug", 1);
    rv_trace_reset_for_test();
    int ends[2];
    kept = dup(STDERR_FILENO);
    CHECK(pipe(ends) == 0 && close(ends[0]) == 0);
    dup2(ends[1], STDERR_FILENO);
    close(ends[1]);
    void (*before)(int) = signal(SIGPIPE, SIG_DFL);
    kill(getpid(), SIGUSR1);
    wait_up_to(0.2, ^bool { return false; });
    signal(SIGPIPE, before);
    dup2(kept, STDERR_FILENO);
    close(kept);
    unsetenv("RAVINE_TRACE");
    unsetenv("RAVINE_TRACE_FILE");
    rv_trace_reset_for_test();
    [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
}

// MARK: The flight recorder

static NSString *a_folder(void) {
    NSString *folder = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
    return folder;
}

static void set_or_unset(const char *name, NSString *value) {
    if (value) setenv(name, value.UTF8String, 1);
    else unsetenv(name);
}

// Has the recorder read its variables again, unset where nil.
static void trace_with(NSString *mode, NSString *file) {
    set_or_unset("RAVINE_TRACE", mode);
    set_or_unset("RAVINE_TRACE_FILE", file);
    rv_trace_reset_for_test();
}

static void trace_off(void) {
    for (NSString *name in @[@"RAVINE_TRACE_RING", @"RAVINE_TRACE_MAX_EVENTS", @"RAVINE_TRACE_MAX_BYTES"]) unsetenv(name.UTF8String);
    trace_with(nil, nil);
}

static void say(uint32_t kind, const char *json) { ravine_mac_trace_event(kind, (const uint8_t *)json, strlen(json)); }

static void hold(const char *json, uint32_t natives) { ravine_mac_trace_state((const uint8_t *)json, strlen(json), natives); }

static NSDictionary *parsed(NSString *line) {
    id value = [NSJSONSerialization JSONObjectWithData:[line dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

// What each line of `file` says. A line that is no object of its own is a failed check.
static NSArray<NSDictionary *> *told_in(NSString *file) {
    NSMutableArray *all = [NSMutableArray new];
    for (NSString *line in lines_of(file)) {
        NSDictionary *one = parsed(line);
        CHECK(one != nil);
        if (one) [all addObject:one];
    }
    return all;
}

static NSArray *seqs(NSArray<NSDictionary *> *events) { return [events valueForKey:@"seq"]; }

static NSDictionary *dumped_to(NSString *file) {
    NSUInteger before = lines_of(file).count;
    CHECK(rv_trace_dump_req("r-1", "test") && lines_of(file).count == before + 1);
    return parsed(lines_of(file).lastObject);
}

// What `call` writes to standard error.
static NSString *said_aloud(void (^call)(void)) {
    NSString *folder = a_folder(), *file = [folder stringByAppendingPathComponent:@"errors"];
    int kept = dup(STDERR_FILENO), here = open(file.UTF8String, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, 0600);
    dup2(here, STDERR_FILENO);
    close(here);
    call();
    dup2(kept, STDERR_FILENO);
    close(kept);
    NSString *text = [NSString stringWithContentsOfFile:file encoding:NSUTF8StringEncoding error:nil];
    [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
    return text;
}

static void test_trace_mask(void) {
    const uint32_t all = RAVINE_MAC_TRACE_INPUT | RAVINE_MAC_TRACE_FOCUS | RAVINE_MAC_TRACE_PANEL | RAVINE_MAC_TRACE_STORE
        | RAVINE_MAC_TRACE_HOT | RAVINE_MAC_TRACE_INVARIANTS;
    CHECK(all == 63 && RAVINE_MAC_TRACE_DUMP == 64);
    NSDictionary<NSString *, NSNumber *> *modes = @{
        @"": @0, @" ": @0, @"0": @0, @"off": @0, @"false": @0, @"no": @0, @"disabled": @0, @",": @0, @"verbose": @0, @"inputs": @0,
        @"input,verbose": @0, @"full,input": @0, @"off,input": @0, @"input focus": @0,
        @"debug": @(all), @"1": @(all), @"on": @(all), @"true": @(all), @"yes": @(all), @"full": @(all), @"all": @(all), @" DEBUG\n": @(all),
        @"input": @1, @"hittest": @1, @"focus": @2, @"panel": @4, @"store": @8, @"hot": @16, @"invariants": @32,
        @"input,focus": @3, @" Store , hot ,": @24, @"input,all": @(all), @"hittest,input": @1,
        [@"" stringByPaddingToLength:400 withString:@"input" startingAtIndex:0]: @0,
    };
    for (NSString *mode in modes) {
        trace_with(mode, nil);
        uint32_t got = ravine_mac_trace_mask();
        if (got != modes[mode].unsignedIntValue) printf("  RAVINE_TRACE=%s is %u\n", mode.UTF8String, got);
        CHECK(got == modes[mode].unsignedIntValue);
    }
    trace_with(nil, nil);
    CHECK(ravine_mac_trace_mask() == 0);
    // It is read once: the app has one answer from its start to its end.
    setenv("RAVINE_TRACE", "full", 1);
    CHECK(ravine_mac_trace_mask() == 0);

    // Off, no call does a thing, and nobody is told of a crash.
    NSString *folder = a_folder(), *file = [folder stringByAppendingPathComponent:@"t.jsonl"];
    trace_with(@"off", file);
    say(63 | RAVINE_MAC_TRACE_DUMP, "{\"event\":\"x\"}");
    hold("{}", 3);
    CHECK(!rv_trace_dump_req("a", "b") && [NSFileManager.defaultManager contentsOfDirectoryAtPath:folder error:nil].count == 0);
    struct sigaction now;
    CHECK(sigaction(SIGABRT, NULL, &now) == 0 && now.sa_handler == SIG_DFL);

    // How many events a dump has, and what is no number.
    for (NSArray *ring in @[@[@"3", @3], @[@"0", @1], @[@"none", @1], @[@" 7 ", @7], @[@"9999999", @70], @[@"-5", @64], @[@"1e3", @64], @[@"3,4", @64], @[@"", @64]]) {
        setenv("RAVINE_TRACE_RING", [ring[0] UTF8String], 1);
        [NSFileManager.defaultManager removeItemAtPath:file error:nil];
        trace_with(@"full", file);
        for (int i = 0; i < 70; i++) say(RAVINE_MAC_TRACE_HOT, "{\"event\":\"x\"}");
        NSArray *kept = dumped_to(file)[@"ring"];
        CHECK(kept.count == [ring[1] unsignedIntegerValue] && [[kept.lastObject valueForKey:@"seq"] isEqual:@70]);
    }
    setenv("RAVINE_TRACE_RING", "99999", 1);
    trace_with(@"full", file);
    for (int i = 0; i < 4100; i++) say(RAVINE_MAC_TRACE_HOT, "{\"event\":\"x\"}");
    CHECK([dumped_to(file)[@"ring"] count] == 4096);
    trace_off();
    [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
}

static void test_trace_stream(void) {
    NSString *folder = a_folder(), *file = [folder stringByAppendingPathComponent:@"trace.jsonl"];
    NSString *stream = [folder stringByAppendingPathComponent:@"trace.events.jsonl"], *old = [stream stringByAppendingString:@".1"];
    trace_with(@"input,store,invariants", file);
    int64_t began = (int64_t)(NSDate.now.timeIntervalSince1970 * 1000);
    say(RAVINE_MAC_TRACE_INPUT, "{\"event\":\"input.click\",\"ok\":true,\"x\":1.5e2}");
    say(RAVINE_MAC_TRACE_FOCUS, "{\"event\":\"focus.lost\"}");
    // What the event calls its own number, time and kind is not believed, and a line stays one line.
    say(RAVINE_MAC_TRACE_STORE, " { \"seq\" : 99 ,\n \"event\":\"store.set\",\r\n\t\"cat\":\"input\", \"ts_ms\":0, \"list\":[ {\"seq\":1}, null ] } ");
    say(RAVINE_MAC_TRACE_STORE, "{}");
    NSArray<NSDictionary *> *events = told_in(stream);
    CHECK(events.count == 3 && [seqs(events) isEqual:@[@1, @2, @3]]);
    int64_t at = [events[0][@"ts_ms"] longLongValue], ended = (int64_t)(NSDate.now.timeIntervalSince1970 * 1000);
    CHECK(at >= began && at <= ended);
    CHECK([events[0][@"cat"] isEqual:@"input"] && [events[0][@"event"] isEqual:@"input.click"] && [events[0][@"ok"] isEqual:@YES] && [events[0][@"x"] isEqual:@150]);
    CHECK([events[1][@"cat"] isEqual:@"store"] && [events[1][@"event"] isEqual:@"store.set"] && [events[1][@"ts_ms"] longLongValue] >= began);
    CHECK([events[1][@"list"] isEqual:(@[@{@"seq": @1}, NSNull.null])] && [events[2] count] == 3);
    CHECK([lines_of(stream)[0] hasPrefix:@"{\"seq\":1,\"ts_ms\":"]);
    CHECK(![NSFileManager.defaultManager fileExistsAtPath:file]);
    struct stat is;
    CHECK(stat(stream.UTF8String, &is) == 0 && (is.st_mode & 0777) == 0600);
    [NSFileManager.defaultManager removeItemAtPath:stream error:nil];

    // Nor is it when it spells one of the three with escapes. A name that only looks like one of them stays.
    trace_with(@"store,invariants", file);
    const char *taken[] = { "\"s\\u0065q\":999999", "\"c\\u0061t\":\"x\"", "\"ts_\\u006ds\":1", "\"ts_\\u006Ds\":1", "\"\\u0073\\u0065\\u0071\":999999",
        "\"\\u0063\\u0061\\u0074\":\"x\"", "\"\\u0074\\u0073\\u005f\\u006d\\u0073\":1", "\"ts\\u005F\\u006ds\" : 1", "\"seq\":999999" };
    NSUInteger takens = sizeof taken / sizeof *taken;
    for (NSUInteger i = 0; i < takens; i++) say(RAVINE_MAC_TRACE_STORE, [NSString stringWithFormat:@"{%s,\"event\":\"e\",%s}", taken[i], taken[i]].UTF8String);
    events = told_in(stream);
    CHECK(events.count == takens);
    for (NSUInteger i = 0; i < events.count; i++) {
        CHECK(events[i].count == 4 && [events[i][@"seq"] isEqual:@(i + 1)] && [events[i][@"cat"] isEqual:@"store"] && [events[i][@"ts_ms"] longLongValue] >= began);
        CHECK(![lines_of(stream)[i] containsString:@"\\u"] && ![lines_of(stream)[i] containsString:@":999999"]);
    }
    say(RAVINE_MAC_TRACE_STORE, "{\"se\\u0171\":1,\"seq\\u0000\":2,\"\\u0053eq\":3,\"c\\\\u0061t\":4,\"ca\\t\":5,\"se\":6,\"seqs\":7,\"in\":{\"s\\u0065q\":8}}");
    CHECK(told_in(stream).lastObject.count == 3 + 8 && [told_in(stream).lastObject[@"in"] isEqual:@{@"seq": @8}]);
    // What says that an invariant broke is read the same way.
    say(RAVINE_MAC_TRACE_INVARIANTS, "{\"\\u006fk\":false}");
    CHECK([dumped_to(file)[@"trace"][@"failed"] isEqual:@1]);
    for (NSString *path in @[file, stream]) [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    trace_with(@"input,store,invariants", file);
    for (int i = 0; i < 3; i++) say(RAVINE_MAC_TRACE_STORE, "{}");

    // What is no object of JSON, or a longer one than is taken, is counted and leaves the next line whole.
    char most[4200], more[4200];
    snprintf(most, sizeof most, "{\"event\":\"%s\"}", [@"" stringByPaddingToLength:4096 - 12 withString:@"y" startingAtIndex:0].UTF8String);
    snprintf(more, sizeof more, "{\"event\":\"%s\"}", [@"" stringByPaddingToLength:4096 - 11 withString:@"y" startingAtIndex:0].UTF8String);
    CHECK(strlen(most) == 4096 && strlen(more) == 4097);
    const char *bad[] = { "", " ", "[]", "\"x\"", "1", "{", "}", "{\"a\"}", "{\"a\":}", "{\"a\":1,}", "{a:1}", "{\"a\":01}", "{\"a\":1.}", "{\"a\":.5}",
        "{\"a\":+1}", "{\"a\":1e}", "{\"a\":tru}", "{\"a\":\"\n\"}", "{\"a\":\"\\x\"}", "{\"a\":\"\\u12g4\"}", "{\"a\":\"\xC0\xAF\"}", "{\"a\":\"\xED\xA0\x80\"}",
        "{\"a\":\"\xF4\x90\x80\x80\"}", "{\"a\":\"\xE2\x82\"}", "{} {}", "{}\n{\"seq\":1}", "{\"a\":[1 2]}", "{\"a\":\"b", "{\"a\":'b'}", "\xEF\xBB\xBF{}", more };
    const char *good[] = { "{\"a\":\"\\u00e9\\\\\\\"\\/\\b\\f\\n\\r\\t\",\"b\":[],\"c\":{ },\"d\":-0.5E-3,\"e\":0}", "{\"a\":\"\xC3\xA9 \xE2\x82\xAC \xF0\x9F\x98\x80\"}", most };
    NSUInteger bads = sizeof bad / sizeof *bad, goods = sizeof good / sizeof *good;
    for (NSUInteger i = 0; i < bads; i++) say(RAVINE_MAC_TRACE_STORE, bad[i]);
    CHECK(lines_of(stream).count == 3);
    ravine_mac_trace_event(RAVINE_MAC_TRACE_STORE, NULL, 0);
    ravine_mac_trace_event(RAVINE_MAC_TRACE_STORE, NULL, 9);
    ravine_mac_trace_event(RAVINE_MAC_TRACE_STORE, (const uint8_t *)"{}\0", 3);
    NSString *deep = [[@"" stringByPaddingToLength:40 withString:@"[" startingAtIndex:0] stringByAppendingString:[@"" stringByPaddingToLength:40 withString:@"]" startingAtIndex:0]];
    say(RAVINE_MAC_TRACE_STORE, [NSString stringWithFormat:@"{\"a\":%@}", deep].UTF8String);
    for (NSUInteger i = 0; i < goods; i++) say(RAVINE_MAC_TRACE_STORE, good[i]);
    events = told_in(stream);
    CHECK(events.count == 3 + goods && [events[3][@"a"] isEqual:@"\u00e9\\\"/\b\f\n\r\t"] && [events.lastObject[@"event"] length] == 4096 - 12);
    NSDictionary *trace = dumped_to(file)[@"trace"];
    CHECK([trace[@"dropped_events"] isEqual:@(bads + 4)] && [trace[@"seq"] isEqual:@(3 + goods)] && [trace[@"failed"] isEqual:@0] && [trace[@"refusals"] isEqual:@0]);

    // An invariant that broke, a store that refused.
    for (NSString *json in @[@"{\"ok\":false}", @"{\"failed\":true}", @"{\"broken\" : true}", @"{\"event\":\"invariant.broken\"}", @"{\"event\":\"invariant.fail\"}"]) {
        say(RAVINE_MAC_TRACE_INVARIANTS, json.UTF8String);
        say(RAVINE_MAC_TRACE_STORE, json.UTF8String);
    }
    for (NSString *json in @[@"{\"ok\":true,\"failed\":false,\"event\":\"checked\"}", @"{\"deep\":{\"ok\":false}}"]) say(RAVINE_MAC_TRACE_INVARIANTS, json.UTF8String);
    say(RAVINE_MAC_TRACE_STORE, "{\"refusal\":\"invalid\"}");
    say(RAVINE_MAC_TRACE_STORE, "{\"event\":\"store.refusal\"}");
    say(RAVINE_MAC_TRACE_INPUT, "{\"refusal\":\"invalid\"}");
    trace = dumped_to(file)[@"trace"];
    CHECK([trace[@"failed"] isEqual:@5] && [trace[@"refusals"] isEqual:@2] && [trace[@"dumps"] isEqual:@2]);

    // A full file makes way for an empty one, and only the last full one stays beside it.
    setenv("RAVINE_TRACE_MAX_EVENTS", "3", 1);
    [NSFileManager.defaultManager removeItemAtPath:stream error:nil];
    trace_with(@"full", file);
    for (int i = 0; i < 10; i++) say(RAVINE_MAC_TRACE_HOT, "{\"event\":\"x\"}");
    CHECK([seqs(told_in(stream)) isEqual:@[@10]] && [seqs(told_in(old)) isEqual:(@[@7, @8, @9])]);
    CHECK(stat(stream.UTF8String, &is) == 0 && (is.st_mode & 0777) == 0600);
    // Taken away by someone, it is made again, and counted from there.
    [NSFileManager.defaultManager removeItemAtPath:stream error:nil];
    for (int i = 0; i < 3; i++) say(RAVINE_MAC_TRACE_HOT, "{\"event\":\"x\"}");
    CHECK([seqs(told_in(stream)) isEqual:(@[@11, @12, @13])] && [seqs(told_in(old)) isEqual:(@[@7, @8, @9])]);

    setenv("RAVINE_TRACE_MAX_EVENTS", "none", 1);
    setenv("RAVINE_TRACE_MAX_BYTES", "1000", 1);
    [NSFileManager.defaultManager removeItemAtPath:stream error:nil];
    [NSFileManager.defaultManager removeItemAtPath:old error:nil];
    trace_with(@"full", file);
    for (int i = 0; i < 50; i++) say(RAVINE_MAC_TRACE_HOT, "{\"event\":\"0123456789\"}");
    struct stat was;
    CHECK(stat(stream.UTF8String, &is) == 0 && is.st_size > 0 && is.st_size <= 1000 && stat(old.UTF8String, &was) == 0 && was.st_size > 900 && was.st_size <= 1000);
    NSArray *both = [seqs(told_in(old)) arrayByAddingObjectsFromArray:seqs(told_in(stream))];
    CHECK([both.lastObject isEqual:@50] && [both.lastObject integerValue] - [both.firstObject integerValue] == (NSInteger)both.count - 1);
    // A line longer than the most a file may have is written all the same, alone.
    say(RAVINE_MAC_TRACE_HOT, most);
    say(RAVINE_MAC_TRACE_HOT, "{}");
    CHECK([seqs(told_in(old)) isEqual:@[@51]] && [seqs(told_in(stream)) isEqual:@[@52]]);
    // With no other name to give it, the file is emptied: recording does not stop, and does not grow.
    [NSFileManager.defaultManager removeItemAtPath:old error:nil];
    [NSFileManager.defaultManager createDirectoryAtPath:[old stringByAppendingPathComponent:@"in the way"] withIntermediateDirectories:YES attributes:nil error:nil];
    for (int i = 0; i < 50; i++) say(RAVINE_MAC_TRACE_HOT, "{\"event\":\"0123456789\"}");
    CHECK([[seqs(told_in(stream)) lastObject] isEqual:@102] && stat(stream.UTF8String, &is) == 0 && is.st_size <= 1000);
    [NSFileManager.defaultManager removeItemAtPath:old error:nil];
    unsetenv("RAVINE_TRACE_MAX_BYTES");

    // No limit at all, and a file with another ending.
    setenv("RAVINE_TRACE_MAX_EVENTS", "0", 1);
    trace_with(@"full", [folder stringByAppendingPathComponent:@"plain.log"]);
    for (int i = 0; i < 20; i++) say(RAVINE_MAC_TRACE_HOT, "{}");
    CHECK(told_in([folder stringByAppendingPathComponent:@"plain.log.events.jsonl"]).count == 20);

    // From many threads at once, each event is a whole line with a number of its own.
    setenv("RAVINE_TRACE_MAX_EVENTS", "700", 1);
    [NSFileManager.defaultManager removeItemAtPath:stream error:nil];
    trace_with(@"full", file);
    dispatch_apply(8, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t thread) {
        char json[64];
        snprintf(json, sizeof json, "{\"event\":\"x\",\"thread\":%zu}", thread);
        for (int i = 0; i < 125; i++) say(RAVINE_MAC_TRACE_HOT, json);
    });
    NSArray *numbers = [seqs(told_in(old)) arrayByAddingObjectsFromArray:seqs(told_in(stream))];
    CHECK(numbers.count == 1000 && [numbers.firstObject isEqual:@1] && [numbers.lastObject isEqual:@1000] && [NSSet setWithArray:numbers].count == 1000);
    trace_off();

    // A stream that is not this user's own file, closed to others and with one name, is left alone, and nothing is
    // said on standard error in its place. What was recorded is still in a dump.
    NSString *victim = [folder stringByAppendingPathComponent:@"victim"];
    for (NSString *how in @[@"symlink", @"hard link", @"open to others", @"fifo", @"folder"]) {
        for (NSString *path in @[stream, victim, file]) [NSFileManager.defaultManager removeItemAtPath:path error:nil];
        CHECK([NSData.data writeToFile:victim atomically:NO] && chmod(victim.UTF8String, 0600) == 0);
        if ([how isEqual:@"symlink"]) CHECK(symlink(victim.UTF8String, stream.UTF8String) == 0);
        if ([how isEqual:@"hard link"]) CHECK(link(victim.UTF8String, stream.UTF8String) == 0);
        if ([how isEqual:@"open to others"]) CHECK([NSData.data writeToFile:stream atomically:NO] && chmod(stream.UTF8String, 0640) == 0);
        if ([how isEqual:@"fifo"]) CHECK(mkfifo(stream.UTF8String, 0600) == 0);
        if ([how isEqual:@"folder"]) CHECK(mkdir(stream.UTF8String, 0700) == 0);
        int reading = [how isEqual:@"fifo"] ? open(stream.UTF8String, O_RDONLY | O_NONBLOCK) : -1;
        trace_with(@"full", file);
        NSString *aloud = said_aloud(^{ say(RAVINE_MAC_TRACE_HOT, "{\"event\":\"x\"}"); });
        CHECK(aloud.length == 0 && stat(victim.UTF8String, &is) == 0 && is.st_size == 0);
        char byte;
        CHECK(reading < 0 || read(reading, &byte, 1) <= 0);
        if (reading >= 0) close(reading);
        if ([how isEqual:@"open to others"]) CHECK(stat(stream.UTF8String, &is) == 0 && is.st_size == 0);
        CHECK([dumped_to(file)[@"ring"] count] == 1);
    }
    // The other way round: a refused dump says so, and the stream goes on.
    [NSFileManager.defaultManager removeItemAtPath:stream error:nil];
    CHECK(chmod(file.UTF8String, 0644) == 0 && stat(file.UTF8String, &was) == 0);
    trace_with(@"full", file);
    say(RAVINE_MAC_TRACE_HOT, "{\"event\":\"x\"}");
    CHECK(!rv_trace_dump_req("a", "b") && stat(file.UTF8String, &is) == 0 && is.st_size == was.st_size && told_in(stream).count == 1);

    // With no file, events go to standard error up to the same limit, and dumps after it.
    setenv("RAVINE_TRACE_MAX_EVENTS", "2", 1);
    trace_with(@"hot", nil);
    NSString *aloud = said_aloud(^{
        for (int i = 0; i < 5; i++) say(RAVINE_MAC_TRACE_HOT, "{\"event\":\"x\"}");
        CHECK(rv_trace_dump_req("a", "b"));
    });
    NSArray<NSString *> *spoken = [aloud componentsSeparatedByString:@"\n"];
    CHECK(spoken.count == 4 && [seqs(@[parsed(spoken[0]) ?: @{}, parsed(spoken[1]) ?: @{}]) isEqual:(@[@1, @2])]);
    CHECK([parsed(spoken[2])[@"req"] isEqual:@"a"] && [parsed(spoken[2])[@"ring"] count] == 5);

    // A pipe that is full takes a part of a line, or none: nobody waits, and the next line begins on its own.
    int full[2];
    CHECK(pipe(full) == 0 && fcntl(full[1], F_SETFL, O_NONBLOCK) == 0 && fcntl(full[0], F_SETFL, O_NONBLOCK) == 0);
    static char filler[4096];
    memset(filler, '\n', sizeof filler);
    while (write(full[1], filler, sizeof filler) > 0 || write(full[1], filler, 1) > 0) {}
    CHECK(fcntl(full[1], F_SETFL, 0) == 0);
    int kept = dup(STDERR_FILENO);
    dup2(full[1], STDERR_FILENO);
    setenv("RAVINE_TRACE_MAX_EVENTS", "none", 1);
    trace_with(@"hot", nil);
    NSDate *asked = NSDate.now;
    for (int i = 0; i < 40; i++) {
        if (i == 5) (void)read(full[0], filler, 4096);
        say(RAVINE_MAC_TRACE_HOT, most);
    }
    CHECK(-asked.timeIntervalSinceNow < 2 && (fcntl(STDERR_FILENO, F_GETFL) & O_NONBLOCK) == 0);
    NSMutableData *through = [NSMutableData new];
    for (ssize_t n; (n = read(full[0], filler, sizeof filler)) > 0;) [through appendBytes:filler length:(NSUInteger)n];
    say(RAVINE_MAC_TRACE_HOT, "{\"event\":\"last\"}");
    for (ssize_t n; (n = read(full[0], filler, sizeof filler)) > 0;) [through appendBytes:filler length:(NSUInteger)n];
    dup2(kept, STDERR_FILENO);
    close(kept);
    close(full[0]);
    close(full[1]);
    NSString *all = [[NSString alloc] initWithData:through encoding:NSUTF8StringEncoding];
    CHECK([parsed([all componentsSeparatedByString:@"\n"][[all componentsSeparatedByString:@"\n"].count - 2])[@"event"] isEqual:@"last"]);
    trace_off();
    [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
}

// Typed in the secret field, a key leaves nothing in the recorder: neither what it was, nor that there was one.
static void test_trace_secret(void) {
    NSString *folder = a_folder(), *file = [folder stringByAppendingPathComponent:@"trace.jsonl"];
    NSString *stream = [folder stringByAppendingPathComponent:@"trace.events.jsonl"];
    ravine_mac_configure_main_window(g_host);
    trace_with(@"full", file);
    const char *typed[] = { "{\"event\":\"input.edit\",\"key\":\"s\"}", "{\"event\":\"input.key\",\"char\":\"s\"}", "{\"event\":\"input.key\",\"text\":\"hunter2\"}",
        "{\"event\":\"input.key\",\"key\":\"s\"}", "{\"event\":\"input.key\",\"key\":\"tab\",\"text\":\"hunter2\"}", "{\"event\":\"Edit\",\"key\":\"escape\"}",
        "{\"event\":\"input.key\",\"key\":\"tab\",\"\\u0074ext\":\"hunter2\"}", "{\"event\":\"input.key\",\"tab\":\"hunter2\"}", "hunter2" };
    const char *keys[] = { "{\"event\":\"input.key\",\"key\":\"Escape\"}", "{\"key\":\"return\"}", "{\"key\":\"enter\"}", "{\"key\":\"tab\"}", "{\"key\":\"backtab\"}", "{\"key\":\"shift-tab\"}" };
    NSUInteger types = sizeof typed / sizeof *typed, controls = sizeof keys / sizeof *keys;

    CHECK(!rv_secret_field_is_mounted() && !rv_secret_field_is_focused());
    for (NSUInteger i = 0; i < types - 1; i++) say(RAVINE_MAC_TRACE_INPUT, typed[i]);
    CHECK(lines_of(stream).count == types - 1); // with the keyboard elsewhere, each of them is recorded
    ravine_mac_secret_show(g_host, 500, 60, 200, 28, true);
    CHECK(rv_secret_field_is_mounted() && !rv_secret_field_is_focused());
    say(RAVINE_MAC_TRACE_INPUT, typed[0]);
    CHECK(lines_of(stream).count == types);

    ravine_mac_secret_focus(g_host);
    __block bool elsewhere = false;
    dispatch_sync(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ elsewhere = rv_secret_field_is_focused(); });
    CHECK(rv_secret_field_is_focused() && elsewhere);
    NSDictionary *before = dumped_to(file);
    CHECK([before[@"native"][@"first_responder"] isEqual:@"secret"] && [before[@"native"][@"secret_mounted"] isEqual:@YES]);
    uint8_t masked[20];
    for (size_t i = 0; i < sizeof masked; i++) masked[i] = (uint8_t)~("abcdefghijklmnopqrstuvwxyz234567"[arc4random_uniform(32)]);
    for (size_t i = 0; i < sizeof masked; i++) {
        type(masked + i, 1);
        char json[64];
        snprintf(json, sizeof json, "{\"event\":\"input.edit\",\"key\":\"%c\"}", (char)~masked[i]);
        say(RAVINE_MAC_TRACE_INPUT, json);
        say(RAVINE_MAC_TRACE_INPUT | RAVINE_MAC_TRACE_FOCUS | RAVINE_MAC_TRACE_DUMP, json);
        memset_s(json, sizeof json, 0, sizeof json);
    }
    for (NSUInteger i = 0; i < types; i++) {
        const char *key = typed[i];
        say(RAVINE_MAC_TRACE_INPUT, key);
        dispatch_sync(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ say(RAVINE_MAC_TRACE_INPUT, key); });
    }
    NSDictionary *after = dumped_to(file);
    CHECK(lines_of(stream).count == types && lines_of(file).count == 2);
    CHECK([after[@"trace"][@"seq"] isEqual:before[@"trace"][@"seq"]] && [after[@"trace"][@"dropped_events"] isEqual:before[@"trace"][@"dropped_events"]]);
    // No other kind is held back, and the keys that type nothing are told.
    say(RAVINE_MAC_TRACE_FOCUS, "{\"event\":\"focus.kept\"}");
    for (NSUInteger i = 0; i < controls; i++) say(RAVINE_MAC_TRACE_INPUT, keys[i]);
    CHECK(lines_of(stream).count == types + 1 + controls);
    NSMutableData *all NS_VALID_UNTIL_END_OF_SCOPE = [NSMutableData dataWithContentsOfFile:stream];
    [all appendData:[NSData dataWithContentsOfFile:file]];
    uint8_t clear[sizeof masked];
    for (size_t i = 0; i < sizeof masked; i++) clear[i] = (uint8_t)~masked[i];
    CHECK(all.length > 0 && !memmem(all.bytes, all.length, clear, sizeof clear));
    memset_s(clear, sizeof clear, 0, sizeof clear);

    // Each way the field lets the keyboard go: given back, hidden, and moved away with its window.
    ravine_mac_secret_resign(g_host);
    CHECK(!rv_secret_field_is_focused());
    ravine_mac_secret_focus(g_host);
    CHECK(rv_secret_field_is_focused());
    ravine_mac_secret_hide(g_host);
    CHECK(!rv_secret_field_is_focused() && !rv_secret_field_is_mounted());
    @autoreleasepool {
        NSWindow *own = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 200, 60) styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:YES];
        own.releasedWhenClosed = NO;
        RavineSecretField *field = [RavineSecretField new];
        [own.contentView addSubview:field];
        CHECK([own makeFirstResponder:field] && rv_secret_field_is_focused());
        [field removeFromSuperview];
        CHECK(!atomic_load(&g_typed_in));
        [own.contentView addSubview:field];
        CHECK([own makeFirstResponder:field] && atomic_load(&g_typed_in));
        // Even when the field's own word is lost, the main thread sees who has the keyboard.
        atomic_store(&g_typed_in, NULL);
        CHECK(rv_secret_field_is_focused());
        [own makeFirstResponder:nil];
        [own close];
    }
    CHECK(!rv_secret_field_is_focused());
    drain();
    trace_off();
    [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
}

static NSWindow *g_key_window;

static void test_trace_dump(void) {
    NSString *folder = a_folder(), *file = [folder stringByAppendingPathComponent:@"trace.jsonl"];
    ravine_mac_configure_main_window(g_host);
    trace_with(@"full", file);
    NSDictionary *said = dumped_to(file);
    CHECK([said[@"event"] isEqual:@"ravine_mac.dump"] && [said[@"req"] isEqual:@"r-1"] && [said[@"reason"] isEqual:@"test"] && [said[@"pid"] isEqual:@(getpid())]);
    for (NSString *key in @[@"main", @"deck", @"previews", @"events", @"look", @"dark", @"more_contrast", @"less_motion", @"connected", @"waiting",
            @"computers", @"materials", @"native", @"trace", @"app", @"ring"]) {
        CHECK(said[key] != nil);
    }
    CHECK(said[@"app"] == NSNull.null && [said[@"ring"] isEqual:@[]]);
    CHECK([said[@"trace"] isEqual:(@{@"seq": @0, @"failed": @0, @"refusals": @0, @"dumps": @1, @"dropped_events": @0, @"native_orphan": @NO})]);

    // The app's own state, as it was last told, one after the other and none too long.
    hold("{ \"panel\":\"secrets\",\n\"n\":[1,2] }", 0);
    CHECK([dumped_to(file)[@"app"] isEqual:(@{@"panel": @"secrets", @"n": @[@1, @2]})]);
    hold("{\"n\":", 0);
    hold("", 0);
    hold("[]", 0);
    NSString *longest = [NSString stringWithFormat:@"{\"a\":\"%@\"}", [@"" stringByPaddingToLength:16384 - 8 withString:@"z" startingAtIndex:0]];
    CHECK(longest.length == 16384);
    hold([longest stringByAppendingString:@" "].UTF8String, 0);
    said = dumped_to(file);
    CHECK([said[@"app"][@"panel"] isEqual:@"secrets"] && [said[@"trace"][@"dropped_events"] isEqual:@3]);
    hold(longest.UTF8String, 0);
    CHECK([dumped_to(file)[@"app"][@"a"] length] == 16384 - 8);
    hold("{\"n\":3}", 0);
    CHECK([dumped_to(file)[@"app"] isEqual:@{@"n": @3}]);
    // An id is text in the line, whatever it holds.
    CHECK(rv_trace_dump_req("a\"},\n{", "b\\") && [told_in(file).lastObject[@"req"] isEqual:@"a\"},\n{"]);
    CHECK(!rv_trace_dump_req(NULL, "b") && !rv_trace_dump_req("a", NULL) && !rv_trace_dump_req("\xFF", "b"));

    // The signal is answered once a second, and what is asked by name each time.
    trace_with(@"full", file);
    said = told(file);
    CHECK([said[@"event"] isEqual:@"ravine_mac.sigusr1"] && !said[@"req"] && !said[@"reason"] && [said[@"ring"] isEqual:@[]] && said[@"native"] && said[@"trace"]);
    NSUInteger before = lines_of(file).count;
    CHECK(kill(getpid(), SIGUSR1) == 0);
    wait_up_to(0.2, ^bool { return false; });
    CHECK(lines_of(file).count == before);
    for (int i = 0; i < 5; i++) CHECK(rv_trace_dump_req("again", "test"));
    CHECK(lines_of(file).count == before + 5);

    // Who has the keyboard, and in which window.
    Method key_window = class_getInstanceMethod(NSApplication.class, @selector(keyWindow));
    IMP real = method_setImplementation(key_window, imp_implementationWithBlock(^NSWindow *(id self) { (void)self; return g_key_window; }));
    NSDictionary *(^native)(NSWindow *) = ^NSDictionary *(NSWindow *key) {
        g_key_window = key;
        NSDictionary *now = dumped_to(file)[@"native"];
        g_key_window = nil;
        return now;
    };
    CHECK([native(nil)[@"key_window"] isEqual:@"none"]);
    ravine_mac_secret_show(g_host, 500, 60, 200, 28, true);
    ravine_mac_secret_focus(g_host);
    CHECK([native(window()) isEqual:(@{@"first_responder": @"secret", @"key_window": @"main", @"secret_mounted": @YES, @"pane_mounted": @NO})]);
    ravine_mac_secret_resign(g_host);
    CHECK([native(window())[@"first_responder"] isEqual:@"blood"]);
    ravine_mac_text_pane_show(g_host, 440, 100, 340, 400, (const uint8_t *)"text", 4, false, true);
    [window() makeFirstResponder:((NSScrollView *)rv_overlay(g_host, NSClassFromString(@"RavineTextPane"))).documentView];
    CHECK([native(window()) isEqual:(@{@"first_responder": @"pane", @"key_window": @"main", @"secret_mounted": @YES, @"pane_mounted": @YES})]);
    ravine_mac_text_pane_hide(g_host);
    ravine_mac_secret_hide(g_host);
    [window() makeFirstResponder:nil];
    CHECK([native(window()) isEqual:(@{@"first_responder": @"none", @"key_window": @"main", @"secret_mounted": @NO, @"pane_mounted": @NO})]);
    rv_resign(window());
    uint64_t deck = open_deck();
    ravine_mac_configure_deck(deck);
    CHECK([native((__bridge NSWindow *)blood_mac_nswindow(deck))[@"key_window"] isEqual:@"deck"]);
    blood_ui_close(deck);
    NSWindow *other = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 90, 60) styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:YES];
    other.releasedWhenClosed = NO;
    NSTextField *box = [NSTextField new];
    [other.contentView addSubview:box];
    [other makeFirstResponder:box];
    CHECK([native(other)[@"key_window"] isEqual:@"other"] && [native(other)[@"first_responder"] isEqual:@"other"]);
    other.identifier = @"ravine.preview.window";
    CHECK([native(other)[@"key_window"] isEqual:@"preview"]);
    [other close];
    method_setImplementation(key_window, real);

    // By itself, a dump comes at most every ten seconds for a kind, sixty-four times in all, and from any thread.
    trace_with(@"invariants,store", file);
    before = lines_of(file).count;
    say(RAVINE_MAC_TRACE_INVARIANTS | RAVINE_MAC_TRACE_DUMP, "{\"event\":\"invariant.broken\",\"ok\":false}");
    CHECK(lines_of(file).count == before + 1);
    said = told_in(file).lastObject;
    CHECK([said[@"event"] isEqual:@"ravine_mac.dump"] && [said[@"reason"] isEqual:@"invariants"] && !said[@"req"]);
    CHECK([said[@"ring"] count] == 1 && [said[@"trace"][@"failed"] isEqual:@1]);
    say(RAVINE_MAC_TRACE_INVARIANTS | RAVINE_MAC_TRACE_DUMP, "{\"event\":\"invariant.broken\",\"ok\":false}");
    CHECK(lines_of(file).count == before + 1);
    dispatch_sync(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ say(RAVINE_MAC_TRACE_STORE | RAVINE_MAC_TRACE_DUMP, "{\"refusal\":\"x\"}"); });
    CHECK(wait_for(^bool { return lines_of(file).count == before + 2; }) && [told_in(file).lastObject[@"reason"] isEqual:@"store"]);
    // A kind that is off records nothing, and may still ask; so may no kind at all, with or without an event.
    say(RAVINE_MAC_TRACE_HOT | RAVINE_MAC_TRACE_DUMP, "{\"event\":\"x\"}");
    ravine_mac_trace_event(RAVINE_MAC_TRACE_DUMP, NULL, 0);
    said = told_in(file).lastObject;
    CHECK(lines_of(file).count == before + 4 && [said[@"reason"] isEqual:@"dump"] && [said[@"trace"][@"seq"] isEqual:@3] && [said[@"trace"][@"dropped_events"] isEqual:@0]);
    g_ahead_ms += 10001;
    say(RAVINE_MAC_TRACE_DUMP, "{\"event\":\"asked\"}");
    said = told_in(file).lastObject;
    CHECK(lines_of(file).count == before + 5 && [[said[@"ring"] lastObject][@"cat"] isEqual:@"dump"] && [[said[@"ring"] lastObject][@"event"] isEqual:@"asked"]);
    for (int i = 0; i < 70; i++) {
        g_ahead_ms += 10001;
        say(RAVINE_MAC_TRACE_INVARIANTS | RAVINE_MAC_TRACE_DUMP, "{\"ok\":true}");
    }
    CHECK(lines_of(file).count == before + 64);
    CHECK(rv_trace_dump_req("still", "asked") && lines_of(file).count == before + 65);
    g_ahead_ms = 0;
    trace_off();
    [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
}

// Each invariant has ten seconds of its own between two dumps, so that one which breaks hides no other.
static void test_trace_dump_each_invariant(void) {
    NSString *folder = a_folder(), *file = [folder stringByAppendingPathComponent:@"trace.jsonl"];
    trace_with(@"full", file);
    const uint32_t both = RAVINE_MAC_TRACE_INVARIANTS | RAVINE_MAC_TRACE_DUMP;
    // How many dumps `json` adds.
    NSUInteger (^adds)(const char *) = ^NSUInteger(const char *json) {
        NSUInteger before = lines_of(file).count;
        say(both, json);
        return lines_of(file).count - before;
    };
    NSDate *began = NSDate.now;
    CHECK(adds("{\"event\":\"invariant.broken\",\"name\":\"SlowTurn\",\"ok\":false,\"detail_a\":1}") == 1);
    CHECK(adds("{\"event\":\"invariant.broken\",\"name\":\"FocusOrphan\",\"ok\":false}") == 1);
    CHECK(-began.timeIntervalSinceNow < 1);
    NSDictionary *said = told_in(file).lastObject;
    CHECK([said[@"reason"] isEqual:@"invariants"] && [[said[@"ring"] lastObject][@"name"] isEqual:@"FocusOrphan"] && [said[@"trace"][@"failed"] isEqual:@2]);
    // The same one again, whatever else it says and however its name is spelled.
    CHECK(adds("{\"event\":\"invariant.broken\",\"name\":\"SlowTurn\",\"ok\":false,\"detail_a\":2}") == 0);
    CHECK(adds(" { \"detail_a\" : 3, \"n\\u0061me\" : \"Slow\\u0054urn\" } ") == 0);
    CHECK(adds("{\"name\":\"FocusOrphan\"}") == 0);
    // One with no name is known by its kind, or by its event. What is inside a member names nothing.
    CHECK(adds("{\"event\":\"invariant.broken\",\"kind\":\"a\"}") == 1 && adds("{\"kind\":\"b\"}") == 1 && adds("{\"kind\":\"a\",\"of\":{\"name\":\"c\"}}") == 0);
    CHECK(adds("{\"event\":\"one.fail\"}") == 1 && adds("{\"event\":\"two.fail\"}") == 1 && adds("{\"event\":\"one.fail\"}") == 0);
    CHECK(adds("{\"ok\":false}") == 1 && adds("{\"name\":3}") == 0 && adds("not json") == 0 && adds("") == 0);
    // Time passes for all of them alike.
    g_ahead_ms += 9000;
    CHECK(adds("{\"name\":\"SlowTurn\"}") == 0 && adds("{\"name\":\"FocusOrphan\"}") == 0 && adds("{\"name\":\"PendingLost\"}") == 1);
    g_ahead_ms += 1001;
    CHECK(adds("{\"name\":\"SlowTurn\"}") == 1 && adds("{\"name\":\"FocusOrphan\"}") == 1 && adds("{\"name\":\"PendingLost\"}") == 0);
    CHECK(adds("{\"name\":\"SlowTurn\"}") == 0 && adds("{\"name\":\"FocusOrphan\"}") == 0);
    // Of more of them than are remembered, the ones dumped for last are.
    g_ahead_ms += 10001;
    for (int i = 0; i < 20; i++) CHECK(adds([NSString stringWithFormat:@"{\"name\":\"n%d\"}", i].UTF8String) == 1);
    for (int i = 4; i < 20; i++) CHECK(adds([NSString stringWithFormat:@"{\"name\":\"n%d\"}", i].UTF8String) == 0);
    // From another thread too, and the other kinds still have ten seconds each.
    NSUInteger before = lines_of(file).count;
    dispatch_sync(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (int i = 0; i < 2; i++) for (int k = 0; k < 2; k++) say(both, k ? "{\"name\":\"away.a\"}" : "{\"name\":\"away.b\"}");
    });
    CHECK(wait_for(^bool { return lines_of(file).count >= before + 2; }));
    wait_up_to(0.1, ^bool { return false; });
    CHECK(lines_of(file).count == before + 2);
    say(RAVINE_MAC_TRACE_STORE | RAVINE_MAC_TRACE_DUMP, "{\"name\":\"a\"}");
    say(RAVINE_MAC_TRACE_STORE | RAVINE_MAC_TRACE_DUMP, "{\"name\":\"b\"}");
    CHECK(lines_of(file).count == before + 3);
    // All of them together still have sixty-four.
    for (int i = 0; i < 70; i++) say(both, [NSString stringWithFormat:@"{\"name\":\"last%d\"}", i].UTF8String);
    CHECK(lines_of(file).count == 64);
    g_ahead_ms = 0;
    trace_off();
    [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
}

// A native view that is there when the app does not mean it to be, or the other way round, breaks an invariant once,
// with a dump, and says when it holds again.
static void test_trace_orphan(void) {
    NSString *folder = a_folder(), *file = [folder stringByAppendingPathComponent:@"trace.jsonl"];
    NSString *stream = [folder stringByAppendingPathComponent:@"trace.events.jsonl"];
    trace_with(@"full", file);
    NSDictionary *(^trace)(void) = ^{ return (NSDictionary *)dumped_to(file)[@"trace"]; };
    for (int i = 0; i < 3; i++) hold("{}", 0);
    CHECK([trace()[@"native_orphan"] isEqual:@NO]);
    // The view comes one call after it is asked for, and goes one call late.
    hold("{}", 1);
    ravine_mac_secret_show(g_host, 500, 60, 200, 28, true);
    for (int i = 0; i < 3; i++) hold("{}", 1);
    hold("{}", 0);
    ravine_mac_secret_hide(g_host);
    for (int i = 0; i < 3; i++) hold("{}", 0);
    CHECK([trace()[@"native_orphan"] isEqual:@NO] && [trace()[@"failed"] isEqual:@0] && lines_of(stream).count == 0);

    ravine_mac_secret_show(g_host, 500, 60, 200, 28, true);
    hold("{}", 0);
    CHECK([trace()[@"native_orphan"] isEqual:@NO]);
    NSUInteger before = lines_of(file).count;
    for (int i = 0; i < 4; i++) hold("{}", 0);
    NSDictionary *dump = told_in(file).lastObject;
    CHECK(lines_of(file).count == before + 1 && [dump[@"reason"] isEqual:@"invariants"] && [dump[@"trace"][@"native_orphan"] isEqual:@YES]);
    CHECK([[dump[@"ring"] lastObject][@"name"] isEqual:@"native_orphan"] && [dump[@"native"][@"secret_mounted"] isEqual:@YES]);
    NSDictionary *now = trace();
    CHECK([now[@"native_orphan"] isEqual:@YES] && [now[@"failed"] isEqual:@1]);
    NSArray<NSDictionary *> *broken = told_in(stream);
    CHECK(broken.count == 1 && [broken[0][@"cat"] isEqual:@"invariants"] && [broken[0][@"name"] isEqual:@"native_orphan"] && [broken[0][@"ok"] isEqual:@NO]);
    CHECK([broken[0][@"event"] isEqual:@"invariant.broken"] && [broken[0][@"broken"] isEqual:@YES]);
    CHECK([broken[0][@"secret_mounted"] isEqual:@YES] && [broken[0][@"secret_expected"] isEqual:@NO] && [broken[0][@"pane_mounted"] isEqual:@NO]);
    ravine_mac_secret_hide(g_host);
    before = lines_of(file).count;
    for (int i = 0; i < 3; i++) hold("{}", 0);
    CHECK(lines_of(file).count == before && [trace()[@"native_orphan"] isEqual:@NO] && [trace()[@"failed"] isEqual:@1]);
    broken = told_in(stream);
    CHECK(broken.count == 2 && [broken[1][@"event"] isEqual:@"invariant.clear"] && [broken[1][@"name"] isEqual:@"native_orphan"] && [broken[1][@"cat"] isEqual:@"invariants"]);
    CHECK([broken.lastObject[@"broken"] isEqual:@NO] && [broken.lastObject[@"ok"] isEqual:@YES] && [broken.lastObject[@"secret_mounted"] isEqual:@NO]);

    // The text pane is watched too, here meant to be shown and missing.
    hold("{}", 2);
    hold("{}", 2);
    now = trace();
    CHECK([now[@"native_orphan"] isEqual:@YES] && [now[@"failed"] isEqual:@2] && [told_in(stream).lastObject[@"pane_expected"] isEqual:@YES]);
    ravine_mac_text_pane_show(g_host, 440, 100, 340, 400, (const uint8_t *)"text", 4, false, true);
    hold("{}", 2);
    CHECK([trace()[@"native_orphan"] isEqual:@NO]);
    ravine_mac_text_pane_hide(g_host);
    hold("{}", 0);
    CHECK([[told_in(stream) valueForKey:@"broken"] isEqual:(@[@YES, @NO, @YES, @NO])]);
    // Back and forth, it never breaks twice without holding in between.
    for (int i = 0; i < 40; i++) hold("{}", i % 7 < 4 ? 1 : 0);
    hold("{}", 0);
    NSArray *turns = [told_in(stream) valueForKey:@"broken"];
    CHECK(turns.count == 16);
    for (NSUInteger i = 0; i < turns.count; i++) CHECK([turns[i] isEqual:@(i % 2 == 0)]);
    // With invariants off, it is neither said nor dumped.
    [NSFileManager.defaultManager removeItemAtPath:file error:nil];
    trace_with(@"input", file);
    for (int i = 0; i < 3; i++) hold("{}", 1);
    hold("{}", 0);
    CHECK(![NSFileManager.defaultManager fileExistsAtPath:file] && told_in(stream).count == 16);
    trace_off();
    [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
}

// The app is told of what its queue lost: the first time in the stream, and every time in the count.
static void test_trace_queue(void) {
    NSString *folder = a_folder(), *file = [folder stringByAppendingPathComponent:@"trace.jsonl"];
    NSString *stream = [folder stringByAppendingPathComponent:@"trace.events.jsonl"];
    drain();
    trace_with(@"full", file);
    for (int i = 0; i < 256; i++) CHECK(rv_push(RAVINE_MAC_PANE_KEY, 27));
    CHECK([dumped_to(file)[@"trace"][@"dropped_events"] isEqual:@0]);
    CHECK(!rv_push(RAVINE_MAC_PANE_KEY, 27) && !rv_push(RAVINE_MAC_PANE_KEY, 27));
    CHECK(rv_push(RAVINE_MAC_QUIT, 0)); // it arrives, in the place of the oldest key
    NSDictionary *said = dumped_to(file);
    CHECK([said[@"trace"][@"dropped_events"] isEqual:@3] && [said[@"trace"][@"failed"] isEqual:@1] && [said[@"events"] isEqual:@256]);
    NSArray<NSDictionary *> *told = told_in(stream);
    CHECK(told.count == 1 && [told[0][@"cat"] isEqual:@"invariants"] && [told[0][@"name"] isEqual:@"event_queue_full"]);
    drain();
    trace_off();
    [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
}

// Runs `end` in a copy of this process and answers how that ended, as waitpid says it. macOS makes no report of it.
static int ends_with(void (^end)(void)) {
    fflush(stdout);
    pid_t child = fork();
    if (child == 0) {
        (void)task_set_exception_ports(mach_task_self(), EXC_MASK_ALL | EXC_MASK_CRASH | EXC_MASK_CORPSE_NOTIFY, MACH_PORT_NULL, EXCEPTION_DEFAULT, THREAD_STATE_NONE);
        alarm(20);
        end();
        _exit(99);
    }
    int status = -1;
    while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
    return status;
}

static void *g_fault_at;
static volatile size_t g_length;

static void had_it_before(int sig, siginfo_t *info, void *context) {
    _exit(context && info && info->si_signo == sig && (!g_fault_at || info->si_addr == g_fault_at) ? 40 + sig : 98);
}

// Where the two below say that they were called.
static int g_called = -1;
static volatile sig_atomic_t g_calls;

// Does what the handler of Blood's own runtime does: it says where the crash was and ends the app by the same signal,
// and called again before that it only ends it, by a status.
static void as_blood_does(int sig, siginfo_t *info, void *context) {
    if (g_calls++ > 0 || !info || !context) _exit(128 + sig);
    (void)write(g_called, "x", 1);
    sigset_t one;
    sigemptyset(&one);
    sigaddset(&one, sig);
    sigprocmask(SIG_UNBLOCK, &one, NULL);
    raise(sig);
    _exit(128 + sig);
}

// Leaves the signal it raises waiting until it returns.
static void raises_it(int sig) {
    if (g_calls++ > 0) _exit(128 + sig);
    (void)write(g_called, "x", 1);
    raise(sig);
}

static const char RACED[] = "{\"event\":\"hot.race\",\"long\":\"0123456789012345678901234567890123456789\"}";

// Three threads record while this one ends in the middle of it. So many events are kept that most of the time goes to
// writing them where a crash finds them.
static int crash_race(const char *file, useconds_t after) {
    setenv("RAVINE_TRACE", "full", 1);
    setenv("RAVINE_TRACE_FILE", file, 1);
    setenv("RAVINE_TRACE_RING", "1000", 1);
    sigaction(SIGABRT, &(struct sigaction){ .sa_sigaction = had_it_before, .sa_flags = SA_SIGINFO }, NULL);
    hold("{\"panel\":\"race\"}", 0);
    for (int i = 0; i < 1000; i++) say(RAVINE_MAC_TRACE_HOT, RACED);
    for (int i = 0; i < 3; i++) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            for (;;) say(RAVINE_MAC_TRACE_HOT, RACED);
        });
    }
    usleep(after);
    abort();
}

enum { CRASHES = 6 };
static const int SENT[CRASHES] = { SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE };

// Whoever had the signal before and ends the app by it still does, so that macOS makes its report: it is called once,
// and the app ends by the signal, not by a status.
static void test_trace_crash_raised_again(void) {
    NSString *folder = a_folder(), *file = [folder stringByAppendingPathComponent:@"trace.jsonl"], *calls = [folder stringByAppendingPathComponent:@"calls"];
    g_called = open(calls.UTF8String, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
    char *closed = mmap(NULL, 16384, PROT_NONE, MAP_ANON | MAP_PRIVATE, -1, 0);
    struct sigaction kept[CRASHES];
    for (int i = 0; i < CRASHES; i++) CHECK(sigaction(SENT[i], NULL, &kept[i]) == 0);
    struct sigaction before[] = {
        { .sa_sigaction = as_blood_does, .sa_flags = SA_SIGINFO | SA_ONSTACK | SA_RESETHAND },
        { .sa_handler = raises_it, .sa_flags = SA_RESETHAND },
        { .sa_handler = raises_it },
    };
    __block NSUInteger said_so = 0;
    for (size_t b = 0; b < sizeof before / sizeof *before; b++) {
        trace_off();
        for (int i = 0; i < CRASHES; i++) sigaction(SENT[i], &before[b], NULL);
        trace_with(@"full", file);
        say(RAVINE_MAC_TRACE_HOT, "{\"event\":\"x\"}");
        void (^ends_by)(int, void (^)(void)) = ^(int sig, void (^end)(void)) {
            int how = ends_with(end), ended = WIFSIGNALED(how) ? WTERMSIG(how) : 0;
            struct stat is;
            NSArray<NSDictionary *> *lines = told_in(file);
            bool right = sig ? ended == sig : ended == SIGSEGV || ended == SIGBUS || ended == SIGTRAP || ended == SIGILL;
            if (!right) printf("  handler %zu, signal %d: %s %d\n", b, sig, ended ? "signal" : "status", ended ?: WEXITSTATUS(how));
            CHECK(right && lines.count == ++said_so && [lines.lastObject[@"event"] isEqual:@"ravine_mac.crash"] && [lines.lastObject[@"sig"] isEqual:@(ended)]);
            CHECK(fstat(g_called, &is) == 0 && is.st_size == (off_t)said_so);
        };
        for (int i = 0; i < CRASHES; i++) {
            int sig = SENT[i];
            ends_by(sig, ^{ raise(sig); });
        }
        ends_by(SIGABRT, ^{ abort(); });
        ends_by(0, ^{ *(volatile char *)closed = 1; });
        ends_by(0, ^{ __builtin_trap(); });
    }
    trace_off();
    for (int i = 0; i < CRASHES; i++) sigaction(SENT[i], &kept[i], NULL);
    munmap(closed, 16384);
    close(g_called);
    g_called = -1;
    [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
}

// Before anything is recorded, a crash says what the app last told macOS.
static void test_trace_crash_before_events(void) {
    NSString *folder = a_folder(), *file = [folder stringByAppendingPathComponent:@"trace.jsonl"];
    NSDictionary *(^crashed)(void) = ^NSDictionary *(void) {
        (void)ends_with(^{ abort(); });
        NSDictionary *said = told_in(file).lastObject;
        CHECK([said[@"event"] isEqual:@"ravine_mac.crash"] && [said[@"trace"][@"seq"] isEqual:@0] && said[@"app"] == NSNull.null);
        return said;
    };
    NSRect was = window().frame;
    trace_with(@"full", file);
    CHECK(ravine_mac_trace_mask() == 63);
    ravine_mac_configure_main_window(g_host);
    CHECK([crashed()[@"main"][@"frame"] isEqual:sides(window().frame)]);
    ravine_mac_set_status_item(3, true);
    NSDictionary *said = crashed();
    CHECK([said[@"waiting"] isEqual:@3] && [said[@"connected"] isEqual:@YES]);
    ravine_mac_set_status_item(0, false);
    said = crashed();
    CHECK([said[@"waiting"] isEqual:@0] && [said[@"connected"] isEqual:@NO]);
    const uint64_t ids[] = { 7, 8 };
    ravine_mac_set_menus(ids, 2, (const uint8_t *)"alpha\nbeta", 10, 0);
    CHECK([crashed()[@"computers"] isEqual:(@[@"alpha", @"beta"])]);
    ravine_mac_set_menus(NULL, 0, NULL, 0, 0);
    CHECK([crashed()[@"computers"] isEqual:@[]]);
    ravine_mac_set_appearance(RAVINE_MAC_LOOK_DARK);
    CHECK([crashed()[@"look"] isEqual:@"dark"]);
    ravine_mac_set_appearance(RAVINE_MAC_LOOK_SYSTEM);
    CHECK([crashed()[@"look"] isEqual:@"system"]);
    uint64_t deck = open_deck();
    ravine_mac_configure_deck(deck);
    CHECK([crashed()[@"deck"][@"frame"] isEqual:sides(((__bridge NSWindow *)blood_mac_nswindow(deck)).frame)]);
    blood_ui_close(deck);
    // What a dump saw, a crash after it says too.
    [window() setFrame:NSOffsetRect(was, 11, 7) display:NO];
    CHECK(rv_trace_dump_req("a", "b") && [crashed()[@"main"][@"frame"] isEqual:sides(NSOffsetRect(was, 11, 7))]);
    [window() setFrame:was display:NO];
    trace_off();
    drain();
    [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
}

static void test_trace_crash(void) {
    NSString *folder = a_folder(), *file = [folder stringByAppendingPathComponent:@"trace.jsonl"];
    // The stack kept for a crash is the main thread's, whichever thread records first: another one ends, and what it
    // had as its own may be taken apart with it.
    trace_with(@"full", [folder stringByAppendingPathComponent:@"first.jsonl"]);
    __block stack_t had = { 0 }, has = { 0 };
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        sigaltstack(NULL, &had);
        say(RAVINE_MAC_TRACE_HOT, "{\"event\":\"x\"}");
        sigaltstack(NULL, &has);
        dispatch_semaphore_signal(done);
    });
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    CHECK(had.ss_flags == has.ss_flags && had.ss_sp == has.ss_sp);
    trace_with(@"full", [folder stringByAppendingPathComponent:@"first.jsonl"]);
    CHECK(ravine_mac_trace_mask() != 0 && sigaltstack(NULL, &has) == 0 && !(has.ss_flags & SS_DISABLE));
    trace_off();
    struct sigaction first;
    CHECK(sigaction(SIGABRT, NULL, &first) == 0);
    ravine_mac_configure_main_window(g_host);
    trace_with(@"full", file);
    ravine_mac_set_status_item(2, true);
    hold("{\"panel\":\"secrets\"}", 0);
    say(RAVINE_MAC_TRACE_STORE, "{\"event\":\"store.set\",\"refusal\":\"no\"}");
    say(RAVINE_MAC_TRACE_HOT, "{\"event\":\"last.words\"}");
    int status = ends_with(^{ abort(); });
    CHECK(WIFSIGNALED(status) && WTERMSIG(status) == SIGABRT);
    NSArray<NSDictionary *> *lines = told_in(file);
    CHECK(lines.count == 1);
    NSDictionary *said = lines.lastObject;
    CHECK([said[@"event"] isEqual:@"ravine_mac.crash"] && [said[@"sig"] isEqual:@(SIGABRT)] && [said[@"pid"] intValue] > 0 && ![said[@"pid"] isEqual:@(getpid())]);
    CHECK([said[@"app"] isEqual:@{@"panel": @"secrets"}] && [said[@"trace"][@"seq"] isEqual:@2] && [said[@"trace"][@"refusals"] isEqual:@1]);
    CHECK([said[@"ring"] count] == 2 && [[said[@"ring"] lastObject][@"event"] isEqual:@"last.words"]);
    CHECK([said[@"waiting"] isEqual:@2] && [said[@"main"][@"frame"] isEqual:sides(window().frame)] && said[@"native"] && said[@"computers"]);
    struct stat is;
    CHECK(stat(file.UTF8String, &is) == 0 && (is.st_mode & 0777) == 0600);
    ravine_mac_set_status_item(0, false);

    // When nobody had the signal before, it ends the app as it would have, whether it was sent or happened. Each
    // signal says its own line. A sanitizer has some of them, and ends the app its own way.
    char *closed = mmap(NULL, 16384, PROT_NONE, MAP_ANON | MAP_PRIVATE, -1, 0);
    [NSFileManager.defaultManager removeItemAtPath:file error:nil];
    __block NSUInteger said_so = 0;
    NSString *report = said_aloud(^{
        for (int i = 0; i < CRASHES; i++) {
            int sig = SENT[i], how = ends_with(^{ raise(sig); });
            CHECK(SANITIZED ? !WIFEXITED(how) || WEXITSTATUS(how) != 99 : WIFSIGNALED(how) && WTERMSIG(how) == sig);
            CHECK([told_in(file).lastObject[@"sig"] isEqual:@(sig)] && lines_of(file).count == ++said_so);
        }
        void (^faults[])(void) = { ^{ *(volatile char *)closed = 1; }, ^{ g_length = strlen(g_fault_at); }, ^{ __builtin_trap(); } };
        for (int i = 0; i < 3; i++) {
            int how = ends_with(faults[i]), one = i < 2 ? SIGSEGV : SIGTRAP, other = i < 2 ? SIGBUS : SIGILL;
            CHECK(SANITIZED ? !WIFEXITED(how) || WEXITSTATUS(how) != 99 : WIFSIGNALED(how) && (WTERMSIG(how) == one || WTERMSIG(how) == other));
            CHECK(lines_of(file).count == ++said_so);
        }
    });
    CHECK(SANITIZED || report.length == 0);

    // Whoever had it has it after, for a real fault as for a sent signal, and is told where the fault was.
    trace_off();
    struct sigaction kept[CRASHES], before = { .sa_sigaction = had_it_before, .sa_flags = SA_SIGINFO };
    for (int i = 0; i < CRASHES; i++) sigaction(SENT[i], &before, &kept[i]);
    trace_with(@"full", file);
    say(RAVINE_MAC_TRACE_HOT, "{\"event\":\"x\"}");
    for (int i = 0; i < CRASHES; i++) {
        int sig = SENT[i];
        status = ends_with(^{ raise(sig); });
        CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 40 + sig && [told_in(file).lastObject[@"sig"] isEqual:@(sig)]);
    }
    g_fault_at = closed;
    status = ends_with(^{ *(volatile char *)closed = 1; });
    g_fault_at = NULL;
    munmap(closed, 16384);
    int fault = WIFEXITED(status) ? WEXITSTATUS(status) - 40 : 0;
    CHECK((fault == SIGSEGV || fault == SIGBUS) && [told_in(file).lastObject[@"sig"] isEqual:@(fault)] && lines_of(file).count == said_so + CRASHES + 1);

    // A file that is not to be written is not, and nothing is said elsewhere. With no file, the line is on standard error.
    CHECK(chmod(file.UTF8String, 0644) == 0);
    NSString *aloud = said_aloud(^{ (void)ends_with(^{ abort(); }); });
    CHECK(aloud.length == 0 && lines_of(file).count == said_so + CRASHES + 1);
    trace_with(@"full", nil);
    aloud = said_aloud(^{
        say(RAVINE_MAC_TRACE_HOT, "{\"event\":\"x\"}");
        (void)ends_with(^{ abort(); });
    });
    NSArray<NSString *> *spoken = [aloud componentsSeparatedByString:@"\n"];
    CHECK(spoken.count == 3 && [parsed(spoken[1])[@"event"] isEqual:@"ravine_mac.crash"] && [parsed(spoken[1])[@"ring"] count] == 1);

    // Events that are more than a crash's line can have: the last ones are in it, and it is whole.
    setenv("RAVINE_TRACE_RING", "4096", 1);
    [NSFileManager.defaultManager removeItemAtPath:file error:nil];
    trace_with(@"full", file);
    NSString *wide = [NSString stringWithFormat:@"{\"event\":\"%@\"}", [@"" stringByPaddingToLength:4000 withString:@"w" startingAtIndex:0]];
    for (int i = 0; i < 100; i++) say(RAVINE_MAC_TRACE_HOT, wide.UTF8String);
    (void)ends_with(^{ abort(); });
    said = told_in(file).lastObject;
    CHECK([said[@"ring"] count] > 20 && [said[@"ring"] count] < 40 && [[said[@"ring"] lastObject][@"seq"] isEqual:@100]);

    // Turned off, the signals are given back.
    trace_off();
    for (int i = 0; i < CRASHES; i++) {
        struct sigaction now;
        CHECK(sigaction(SENT[i], NULL, &now) == 0 && now.sa_sigaction == had_it_before);
        sigaction(SENT[i], &kept[i], NULL);
    }
    struct sigaction last;
    CHECK(sigaction(SIGABRT, NULL, &last) == 0 && last.sa_handler == first.sa_handler);

    // In the middle of three threads that record, the line is whole each time, and so are all but the last of the stream.
    for (int i = 0; i < 12; i++) {
        NSString *own = [folder stringByAppendingPathComponent:[NSString stringWithFormat:@"race%d.jsonl", i]];
        NSTask *race = [NSTask new];
        race.executableURL = NSBundle.mainBundle.executableURL;
        race.arguments = @[@"--crash-race", own, @(1000 + 700 * i).stringValue];
        CHECK([race launchAndReturnError:nil]);
        [race waitUntilExit];
        CHECK(race.terminationReason == NSTaskTerminationReasonExit && race.terminationStatus == 40 + SIGABRT);
        said = told_in(own).lastObject;
        CHECK(lines_of(own).count == 1 && [said[@"app"] isEqual:@{@"panel": @"race"}] && [said[@"ring"] count] == 1000);
        uint64_t next = [[said[@"ring"] firstObject][@"seq"] unsignedLongLongValue];
        bool in_order = true;
        for (NSDictionary *event in said[@"ring"]) in_order &= [event[@"seq"] unsignedLongLongValue] == next++;
        CHECK(in_order && [said[@"trace"][@"seq"] unsignedLongLongValue] == next - 1);
    }
    [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
}

// A debug bundle records when nobody said anything, and only then.
static void test_trace_debug_default(void) {
    NSString *folder = a_folder(), *logs = [folder stringByAppendingPathComponent:@"Library/Logs/Ravine"];
    NSString *file = [logs stringByAppendingPathComponent:@"ravine-debug.jsonl"], *stream = [logs stringByAppendingPathComponent:@"ravine-debug.events.jsonl"];
    NSString *was = NSProcessInfo.processInfo.environment[@"HOME"];
    setenv("HOME", folder.UTF8String, 1);
    trace_with(nil, nil);
    CHECK(ravine_mac_trace_mask() == 0); // this program's bundle does not say it is one

    __block id flag = @YES;
    Method info = class_getInstanceMethod(NSBundle.class, @selector(infoDictionary));
    IMP real = method_setImplementation(info, imp_implementationWithBlock(^NSDictionary *(id self) {
        (void)self;
        return flag ? @{@"RavineDebugDefaultTrace": flag} : @{};
    }));
    for (NSString *mode in @[@"off", @"0", @"no", @"", @"unknown"]) {
        trace_with(mode, nil);
        CHECK(ravine_mac_trace_mask() == 0 && ![NSFileManager.defaultManager fileExistsAtPath:logs]);
    }
    trace_with(@"focus", nil);
    CHECK(ravine_mac_trace_mask() == RAVINE_MAC_TRACE_FOCUS && ![NSFileManager.defaultManager fileExistsAtPath:logs]);
    for (id other in @[@NO, @"YES", @"true"]) {
        flag = other;
        trace_with(nil, nil);
        CHECK(ravine_mac_trace_mask() == 0);
    }
    flag = nil;
    trace_with(nil, nil);
    CHECK(ravine_mac_trace_mask() == 0 && ![NSFileManager.defaultManager fileExistsAtPath:logs]);

    flag = @YES;
    trace_with(nil, nil);
    CHECK(ravine_mac_trace_mask() == 63);
    say(RAVINE_MAC_TRACE_PANEL, "{\"event\":\"panel.open\"}");
    CHECK(told_in(stream).count == 1 && [dumped_to(file)[@"ring"] count] == 1);
    struct stat is;
    CHECK(stat(logs.UTF8String, &is) == 0 && (is.st_mode & 0777) == 0700);
    CHECK(stat(file.UTF8String, &is) == 0 && (is.st_mode & 0777) == 0600 && stat(stream.UTF8String, &is) == 0 && (is.st_mode & 0777) == 0600);
    // Its file of dumps makes way at 16 MiB, for a dump and for a crash, and only the last full one stays beside it.
    const off_t most = 16 << 20;
    NSString *old = [file stringByAppendingString:@".1"];
    off_t (^size_of)(NSString *) = ^off_t(NSString *path) {
        struct stat now;
        return lstat(path.UTF8String, &now) == 0 ? now.st_size : -1;
    };
    off_t one = size_of(file);
    CHECK(one > 0 && rv_trace_dump_req("a", "b") && size_of(file) > one && size_of(old) == -1);
    CHECK(truncate(file.UTF8String, most) == 0 && rv_trace_dump_req("made-way", "b"));
    CHECK(size_of(old) == most && told_in(file).count == 1 && [told_in(file)[0][@"req"] isEqual:@"made-way"]);
    CHECK(stat(file.UTF8String, &is) == 0 && (is.st_mode & 0777) == 0600 && stat(old.UTF8String, &is) == 0 && (is.st_mode & 0777) == 0600);
    // A line that would pass it, however little, goes in the empty one; one that ends short of it does not.
    CHECK(truncate(file.UTF8String, most - 10) == 0 && rv_trace_dump_req("a", "b") && size_of(old) == most - 10 && told_in(file).count == 1);
    CHECK(truncate(file.UTF8String, most / 2) == 0 && rv_trace_dump_req("a", "b") && size_of(file) > most / 2 && size_of(old) == most - 10);
    CHECK(truncate(file.UTF8String, most) == 0);
    (void)ends_with(^{ abort(); });
    CHECK(size_of(old) == most && told_in(file).count == 1 && [told_in(file)[0][@"event"] isEqual:@"ravine_mac.crash"]);
    // What is not to be written is not moved either, and a link in the old one's place goes without being followed.
    NSString *other = [folder stringByAppendingPathComponent:@"other"];
    CHECK(truncate(file.UTF8String, most + 1) == 0 && chmod(file.UTF8String, 0644) == 0 && !rv_trace_dump_req("a", "b"));
    CHECK(size_of(file) == most + 1 && size_of(old) == most && chmod(file.UTF8String, 0600) == 0);
    CHECK(link(file.UTF8String, other.UTF8String) == 0 && !rv_trace_dump_req("a", "b") && size_of(file) == most + 1 && size_of(old) == most);
    CHECK(unlink(other.UTF8String) == 0 && [NSData.data writeToFile:other atomically:NO]);
    CHECK(unlink(old.UTF8String) == 0 && symlink(other.UTF8String, old.UTF8String) == 0 && rv_trace_dump_req("a", "b"));
    CHECK(size_of(old) == most + 1 && size_of(other) == 0 && told_in(file).count == 1);
    // With no other name to give it, it is emptied.
    CHECK(unlink(old.UTF8String) == 0 && mkdir(old.UTF8String, 0700) == 0 && mkdir([old stringByAppendingPathComponent:@"in"].UTF8String, 0700) == 0);
    CHECK(truncate(file.UTF8String, most) == 0 && rv_trace_dump_req("a", "b") && told_in(file).count == 1);
    [NSFileManager.defaultManager removeItemAtPath:old error:nil];
    // A file that was named grows as it is told to, be it the same one.
    trace_with(nil, file);
    CHECK(truncate(file.UTF8String, most) == 0 && rv_trace_dump_req("a", "b") && size_of(file) > most && size_of(old) == -1);
    trace_with(@"full", file);
    CHECK(rv_trace_dump_req("a", "b") && size_of(file) > most && size_of(old) == -1);

    // Its own file is held to what any other is.
    NSString *victim = [folder stringByAppendingPathComponent:@"victim"];
    CHECK([NSData.data writeToFile:victim atomically:NO] && chmod(victim.UTF8String, 0600) == 0);
    for (NSString *path in @[file, stream]) {
        [NSFileManager.defaultManager removeItemAtPath:path error:nil];
        CHECK(symlink(victim.UTF8String, path.UTF8String) == 0);
    }
    trace_with(nil, nil);
    NSString *aloud = said_aloud(^{
        say(RAVINE_MAC_TRACE_PANEL, "{\"event\":\"panel.open\"}");
        CHECK(!rv_trace_dump_req("a", "b"));
    });
    CHECK(aloud.length == 0 && stat(victim.UTF8String, &is) == 0 && is.st_size == 0);
    method_setImplementation(info, real);
    set_or_unset("HOME", was);
    trace_off();
    [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
}

static void test_preview(void) {
    const char *key = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const char *url = "http://3000.c7.localhost:49152/";
    NSMutableArray *asked = [NSMutableArray new];
    uint16_t proxy = start_proxy(key, asked);
    CHECK(open_preview(1, proxy, "not a key", url) == 0 && open_preview(1, 0, key, url) == 0 && !find(1));
    CHECK(!is_key(NULL, 0) && !is_key((const uint8_t *)"", 0) && !is_key(NULL, 64) && set_of(NULL, 2).count == 0);
    CHECK(open_preview(1, proxy, key, url) == 1);
    RavinePreview *first = find(1);
    CHECK(!first->_web.allowsLinkPreview); // a firm press on a link opens no page of its own beside this one
    CHECK(!nw_proxy_config_get_failover_allowed(first->_web.configuration.websiteDataStore.proxyConfigurations[0]));
    CHECK(wait_for(^bool { return first->_web.title.length > 0; }) && [first->_web.title isEqualToString:@"rtc undefined"]);
    CHECK([[NSSet setWithArray:asked] isEqual:[NSSet setWithObjects:@"3000.c7.localhost:49152", @"/", nil]]); // not the port of the Mac
    CHECK(first->_shows && !first->_failure && [first->_window.title isEqualToString:@"api · Preview in Ravine"]);
    CHECK([first->_window.subtitle isEqualToString:@"3000.c7.localhost"]);

    // Another computer's address does not load, and the page that is there stays.
    CHECK(open_preview(1, proxy, key, "http://3000.c2.localhost:49152/") == 1 && find(1) == first);
    CHECK([first->_window.subtitle isEqualToString:@"3000.c7.localhost"]);
    CHECK(wait_for(^bool { return first->_ready && !first->_pending && !first->_web.loading; }));
    CHECK([first->_window.subtitle isEqualToString:@"3000.c7.localhost"] && [first->_asked.host isEqualToString:@"3000.c7.localhost"]);
    CHECK([first->_web.URL.host isEqualToString:@"3000.c7.localhost"] && !first->_failure);

    // The proxy was opened again with another key: the old window goes, and the old key is refused at once.
    drain();
    uint16_t again = start_proxy("f123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", asked);
    CHECK(open_preview(2, again, key, "http://5173.c7.localhost:49153/") == 1 && !find(1) && next_is(RAVINE_MAC_NONE, 0));
    RavinePreview *second = find(2);
    CHECK(wait_for(^bool { return second->_failure != nil; }));
    CHECK([second->_window.subtitle hasPrefix:@"Not loaded"] && ![asked containsObject:@"5173.c7.localhost:49153"]);
    [second->_window close];
    CHECK(!find(2) && next_is(RAVINE_MAC_PREVIEW_CLOSED, 2));

    // Without the whole key any program on the Mac could use the proxy: no window opens.
    NSUInteger windows = NSApp.windows.count;
    const char *short_of_one = key + 1, *one_too_many = "00123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    for (int i = 0; i < 3; i++) {
        const char *not_whole[] = {"", short_of_one, one_too_many};
        CHECK(open_preview(3, proxy, not_whole[i], url) == 0 && !find(3));
    }
    CHECK(NSApp.windows.count == windows && next_is(RAVINE_MAC_NONE, 0));

    CHECK(open_preview(3, proxy, key, url) == 1 && find(3));
    ravine_mac_preview_close_all();
    CHECK(!find(3) && next_is(RAVINE_MAC_NONE, 0));
    CHECK([stores() containsObject:STORE]);
}

// Answers `body` with one method of WKPreferences replaced by `block`.
static bool with_preferences(Method method, id block, bool (^body)(void)) {
    if (!method) return false;
    IMP own = method_getImplementation(method);
    method_setImplementation(method, imp_implementationWithBlock(block));
    bool answer = body();
    method_setImplementation(method, own);
    return answer;
}

// WebRTC, DNS lookups ahead of a click and WebTransport each go around the proxy. A WebKit that keeps one of them
// on, or has no way to say, opens no window.
static void test_preview_guards(void) {
    const char *key = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const char *url = "http://3000.c7.localhost:49152/";
    uint16_t proxy = start_proxy(key, [NSMutableArray new]);
    NSUInteger windows = NSApp.windows.count;
    bool (^refused)(void) = ^bool { return open_preview(6, proxy, key, url) == 0 && !find(6) && NSApp.windows.count == windows; };
    BOOL (^stays_on)(id) = ^BOOL(id self) { (void)self; return YES; };
    Class prefs = WKPreferences.class;
    CHECK(with_preferences(class_getInstanceMethod(prefs, NSSelectorFromString(@"_peerConnectionEnabled")), stays_on, refused));
    ravine_mac_preview_close_all();
    CHECK(with_preferences(class_getInstanceMethod(prefs, NSSelectorFromString(@"_dnsPrefetchingEnabled")), stays_on, refused));
    ravine_mac_preview_close_all();
    Method is_enabled = class_getInstanceMethod(prefs, NSSelectorFromString(@"_isEnabledForFeature:"));
    CHECK(with_preferences(is_enabled, ^BOOL(id self, id feature) { (void)self, (void)feature; return YES; }, refused));
    ravine_mac_preview_close_all();
    CHECK(with_preferences(class_getClassMethod(prefs, NSSelectorFromString(@"_features")), ^NSArray *(id self) { (void)self; return @[]; }, refused));
    ravine_mac_preview_close_all();

    // With all of them off it opens, and the preferences its page runs with say so.
    CHECK(open_preview(6, proxy, key, url) == 1 && NSApp.windows.count == windows + 1);
    WKPreferences *in_use = find(6)->_web.configuration.preferences;
    int transports = 0;
    for (id feature in ((NSArray *(*)(id, SEL))[prefs methodForSelector:NSSelectorFromString(@"_features")])(prefs, NSSelectorFromString(@"_features"))) {
        if (![[feature valueForKey:@"key"] isEqualToString:@"WebTransportEnabled"]) continue;
        transports++;
        CHECK(!((BOOL (*)(id, SEL, id))method_getImplementation(is_enabled))(in_use, method_getName(is_enabled), feature));
    }
    CHECK(transports == 1);
    ravine_mac_preview_close_all();
}

// Every web data but the preview's stays. WebKit lets go of it a moment after its web view, so the sweep
// is asked for more than once, as Ravine asks each time a server's computers change.
static void test_preview_sweep(void) {
    NSMutableArray *kept = [stores() mutableCopy];
    NSString *other = @"00000000-0000-8000-8000-000000000001";
    @autoreleasepool { (void)[WKWebsiteDataStore dataStoreForIdentifier:[[NSUUID alloc] initWithUUIDString:other]]; }
    [kept removeObject:STORE];
    [kept addObject:other];
    NSString *keep = [kept componentsJoinedByString:@"\n"];
    CHECK(wait_for(^bool {
        ravine_mac_preview_sweep((const uint8_t *)keep.UTF8String, keep.length);
        wait_up_to(0.5, ^bool { return false; });
        return ![stores() containsObject:STORE];
    }));
    CHECK([stores() containsObject:other]);
    ravine_mac_preview_sweep(NULL, 0);
    CHECK(wait_for(^bool { return ![stores() containsObject:other]; }));
}

static bool has_prefix(NSArray<NSString *> *asked, NSString *prefix) {
    for (NSString *one in asked) if ([one hasPrefix:prefix]) return true;
    return false;
}

// A service worker outlives the window that started it, and WebKit gives the worker of a later window the
// rules of the first. So the rules must hold after a window closes, or a worker reaches the ports of the Mac.
static void test_preview_reopened(void) {
    const char *key = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    NSMutableArray *asked = [NSMutableArray new];
    uint16_t proxy = start_proxy(key, asked);
    @autoreleasepool {
        CHECK(open_preview(4, proxy, key, "http://3000.c7.localhost:49152/quiet") == 1);
        CHECK(wait_for(^bool { return [find(4)->_web.title isEqualToString:@"quiet"]; }));
        ravine_mac_preview_close(4);
        CHECK(!find(4) && open_preview(5, proxy, key, "http://3000.c7.localhost:49152/worker") == 1);
        CHECK(wait_for(^bool { return [asked containsObject:@"/worker-done"]; }));
        if (has_prefix(asked, @"/mac-")) printf("  a worker of the reopened preview reached the Mac\n");
        CHECK(!has_prefix(asked, @"/mac-"));

        // The worker goes on after its window closes: it asks through the proxy, and still not the Mac.
        CHECK(open_preview(5, proxy, key, "http://3000.c7.localhost:49152/beating") == 1);
        CHECK(wait_for(^bool { return has_prefix(asked, @"/beat-"); }));
        ravine_mac_preview_close(5);
        [asked removeAllObjects];
        CHECK(wait_for(^bool { return has_prefix(asked, @"/beat-"); }));
        wait_up_to(1, ^bool { return has_prefix(asked, @"/mac-"); });
        if (has_prefix(asked, @"/mac-")) printf("  a worker whose preview closed reached the Mac\n");
        CHECK(!has_prefix(asked, @"/mac-"));
    }
    // Its web data goes, with the workers in it.
    CHECK(wait_up_to(20, ^bool {
        ravine_mac_preview_sweep(NULL, 0);
        wait_up_to(0.5, ^bool { return false; });
        return ![stores() containsObject:STORE];
    }));
}

static void test_preview_ui_delegate(void) {
    const char *key = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    CHECK(open_preview(12, 1, key, "http://3000.c7.localhost:49152/") == 1);
    RavinePreview *p = find(12);
    CHECK(p != nil);
    if (!p) return;

    CHECK([p respondsToSelector:@selector(webView:createWebViewWithConfiguration:forNavigationAction:windowFeatures:)]);
    CHECK([p respondsToSelector:@selector(webView:runJavaScriptAlertPanelWithMessage:initiatedByFrame:completionHandler:)]);
    CHECK([p respondsToSelector:@selector(webView:runJavaScriptConfirmPanelWithMessage:initiatedByFrame:completionHandler:)]);
    CHECK([p respondsToSelector:@selector(webView:runJavaScriptTextInputPanelWithPrompt:defaultText:initiatedByFrame:completionHandler:)]);
    CHECK([p respondsToSelector:@selector(webView:runOpenPanelWithParameters:initiatedByFrame:completionHandler:)]);
    CHECK([p respondsToSelector:@selector(webView:requestMediaCapturePermissionForOrigin:initiatedByFrame:type:decisionHandler:)]);

    WKWebViewConfiguration *cfg = [WKWebViewConfiguration new];
    id dummy = [NSObject new];

    // 1. createWebViewWithConfiguration -> nil (no popups)
    CHECK([p webView:p->_web createWebViewWithConfiguration:cfg forNavigationAction:dummy windowFeatures:dummy] == nil);

    // 2. JS alert -> completionHandler() called immediately
    __block bool alert_done = false;
    [p webView:p->_web runJavaScriptAlertPanelWithMessage:@"alert" initiatedByFrame:dummy completionHandler:^{ alert_done = true; }];
    CHECK(alert_done);

    // 3. JS confirm -> completionHandler(NO)
    __block bool confirm_done = false;
    __block BOOL confirm_val = YES;
    [p webView:p->_web runJavaScriptConfirmPanelWithMessage:@"confirm" initiatedByFrame:dummy completionHandler:^(BOOL ans) {
        confirm_done = true;
        confirm_val = ans;
    }];
    CHECK(confirm_done && confirm_val == NO);

    // 4. JS text input prompt -> completionHandler(nil)
    __block bool prompt_done = false;
    __block NSString *prompt_val = @"keep";
    [p webView:p->_web runJavaScriptTextInputPanelWithPrompt:@"prompt" defaultText:@"x" initiatedByFrame:dummy completionHandler:^(NSString *ans) {
        prompt_done = true;
        prompt_val = ans;
    }];
    CHECK(prompt_done && prompt_val == nil);

    // 5. Open panel (file upload) -> completionHandler(nil)
    __block bool open_done = false;
    __block NSArray<NSURL *> *open_val = @[];
    [p webView:p->_web runOpenPanelWithParameters:dummy initiatedByFrame:dummy completionHandler:^(NSArray<NSURL *> *urls) {
        open_done = true;
        open_val = urls;
    }];
    CHECK(open_done && open_val == nil);

    // 6. Media capture -> WKPermissionDecisionDeny
    __block bool media_done = false;
    __block WKPermissionDecision media_val = WKPermissionDecisionPrompt;
    [p webView:p->_web requestMediaCapturePermissionForOrigin:dummy initiatedByFrame:dummy
        type:WKMediaCaptureTypeCameraAndMicrophone decisionHandler:^(WKPermissionDecision d) {
            media_done = true;
            media_val = d;
        }];
    CHECK(media_done && media_val == WKPermissionDecisionDeny);

#if defined(__MAC_27_0) && __MAC_OS_X_VERSION_MAX_ALLOWED >= __MAC_27_0
    // 7. Geolocation -> WKPermissionDecisionDeny (macOS 27+ SDK)
    CHECK([p respondsToSelector:@selector(webView:requestGeolocationPermissionForOrigin:initiatedByFrame:decisionHandler:)]);
    if (@available(macOS 27.0, *)) {
        __block bool geo_done = false;
        __block WKPermissionDecision geo_val = WKPermissionDecisionPrompt;
        [p webView:p->_web requestGeolocationPermissionForOrigin:dummy initiatedByFrame:dummy
            decisionHandler:^(WKPermissionDecision d) {
                geo_done = true;
                geo_val = d;
            }];
        CHECK(geo_done && geo_val == WKPermissionDecisionDeny);
    }
#endif

    ravine_mac_preview_close(12);
    CHECK(!find(12));
}

static void test_wave_c_mac_regressions(void) {
    // L2: ravine_mac_key_char rejects codes > UINT16_MAX instead of truncating to CGKeyCode.
    CHECK(ravine_mac_key_char(0x10000u) == 0);
    CHECK(ravine_mac_key_char(0x10012u) == 0);
    CHECK(ravine_mac_key_char(UINT32_MAX) == 0);

    // M8: Zero-width/zero-height rounded quads and zero-height ridges must produce 0 lit pixels.
    {
        static Shot bare, shot;
        uint64_t host = open_canvas();
        shoot(host, &bare, 0.0f, NULL, 0, NULL, 0);
        QuadInst zero_quads[] = {
            quad(20.25f, 10, 0, 30, RAISED, 6, 0.5f, 0.8f, 0.5f),
            quad(20.25f, 10, 0, 30, RECESS, 6, 0.9f, 0.8f, 0.5f),
            quad(10, 20.25f, 50, 0, RAISED, 6, 0.5f, 0.8f, 0.5f),
            quad(10, 20.25f, 50, 0, RIDGE, 20, 20, 1, 0),
        };
        for (size_t i = 0; i < sizeof zero_quads / sizeof *zero_quads; i++) {
            shoot(host, &shot, 0.0f, &zero_quads[i], 1, NULL, 0);
            CHECK(apart(&shot, &bare) == 0);
        }
        blood_ui_close(host);
    }

    // H7: content_rules skips zero ports, blocks localhost.., *.local, 169.254.*, and compiles in WebKit.
    {
        NSSet<NSNumber *> *ports = [NSSet setWithObjects:
            @(0u << 16 | 8080u), @(3000u << 16 | 0u), @(0u), @(3000u << 16 | 49152u), nil];
        NSString *rules = content_rules(7, ports);
        NSData *json_data = [rules dataUsingEncoding:NSUTF8StringEncoding];
        id parsed = [NSJSONSerialization JSONObjectWithData:json_data options:0 error:nil];
        CHECK([parsed isKindOfClass:NSArray.class]);
        NSMutableArray<NSString *> *filters = [NSMutableArray new];
        for (NSDictionary *entry in [parsed isKindOfClass:NSArray.class] ? parsed : @[]) {
            NSString *f = entry[@"trigger"][@"url-filter"];
            if ([f isKindOfClass:NSString.class]) [filters addObject:f];
        }
        NSString *joined = [filters componentsJoinedByString:@"\n"];
        CHECK([joined containsString:@"localhost\\.*[:/]"]);
        CHECK([joined containsString:@"\\.local\\.*[:/]"]);
        CHECK([joined containsString:@"169\\.254\\."]);
        CHECK(![joined containsString:@"://0\\.c7\\.localhost"]);
        CHECK(![joined containsString:@":0[/?#]"]);

        __block bool done = false, ok_compile = false;
        [WKContentRuleListStore.defaultStore
            compileContentRuleListForIdentifier:@"ravine.test.wavec.rules"
            encodedContentRuleList:rules
            completionHandler:^(WKContentRuleList *list, NSError *err) {
                ok_compile = (list != nil && err == nil);
                done = true;
            }];
        CHECK(wait_for(^bool { return done; }) && ok_compile);
        __block bool removed = false;
        [WKContentRuleListStore.defaultStore removeContentRuleListForIdentifier:@"ravine.test.wavec.rules"
            completionHandler:^(NSError *err) { (void)err; removed = true; }];
        CHECK(wait_for(^bool { return removed; }));
    }

    // H6 + M7: Preview reuse rejects mismatched computer/store/proxy_port/key; compiled:nil blanks page;
    // sweep protects active open previews and deletes swept rule lists.
    {
        const char *keyA = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
        const char *keyB = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210";
        const char *otherStore = "00000000-0000-8000-8000-000000000099";
        uint32_t ports[] = { 3000u << 16 | 49152u };
        const char *url = "http://3000.c7.localhost:49152/";
        @autoreleasepool {
            CHECK(ravine_mac_preview_open(50, 7, (const uint8_t *)STORE.UTF8String, STORE.length, 49152,
                (const uint8_t *)keyA, 64, ports, 1, (const uint8_t *)"api", 3, (const uint8_t *)url, strlen(url)) == 1);
            RavinePreview *p = find(50);
            CHECK(p != nil);
            // Mismatched computer, store, proxy_port, key, and empty-vs-key must all fail closed (return 0).
            CHECK(ravine_mac_preview_open(50, 99, (const uint8_t *)STORE.UTF8String, STORE.length, 49152,
                (const uint8_t *)keyA, 64, ports, 1, (const uint8_t *)"api", 3, (const uint8_t *)url, strlen(url)) == 0);
            CHECK(ravine_mac_preview_open(50, 7, (const uint8_t *)otherStore, strlen(otherStore), 49152,
                (const uint8_t *)keyA, 64, ports, 1, (const uint8_t *)"api", 3, (const uint8_t *)url, strlen(url)) == 0);
            CHECK(ravine_mac_preview_open(50, 7, (const uint8_t *)STORE.UTF8String, STORE.length, 49153,
                (const uint8_t *)keyA, 64, ports, 1, (const uint8_t *)"api", 3, (const uint8_t *)url, strlen(url)) == 0);
            CHECK(ravine_mac_preview_open(50, 7, (const uint8_t *)STORE.UTF8String, STORE.length, 49152,
                (const uint8_t *)keyB, 64, ports, 1, (const uint8_t *)"api", 3, (const uint8_t *)url, strlen(url)) == 0);
            CHECK(ravine_mac_preview_open(50, 7, (const uint8_t *)STORE.UTF8String, STORE.length, 49152,
                (const uint8_t *)"", 0, ports, 1, (const uint8_t *)"api", 3, (const uint8_t *)url, strlen(url)) == 0);
            CHECK(p && p->_computer == 7);

            // Wait for rules to compile, then verify sweep with empty keep-list protects active preview STORE (M7).
            CHECK(p && wait_for(^bool { return p->_ready; }));
            ravine_mac_preview_sweep(NULL, 0);
            CHECK(wait_for(^bool { return !g_sweeping; }));
            CHECK([stores() containsObject:STORE]);

            // Recompile failure (compiled:nil) clears _shows, blanks page to about:blank, keeps _failure visible (H6).
            if (p) {
                p->_shows = YES;
                [p compiled:nil];
                CHECK(!p->_shows && p->_failure != nil);
                CHECK(wait_for(^bool { return [p->_web.URL.absoluteString isEqualToString:@"about:blank"]; }));
                CHECK(!p->_shows && p->_failure != nil);
            }

            ravine_mac_preview_close(50);
            CHECK(!find(50));
        }

        // Sweeping after close removes both the data store AND its WKContentRuleList identifier (M7).
        CHECK(wait_up_to(20, ^bool {
            ravine_mac_preview_sweep(NULL, 0);
            wait_up_to(0.4, ^bool { return false; });
            return ![stores() containsObject:STORE];
        }));
        __block bool looked_up = false, rule_gone = false;
        [WKContentRuleListStore.defaultStore
            lookUpContentRuleListForIdentifier:[@"ravine.preview." stringByAppendingString:STORE]
            completionHandler:^(WKContentRuleList *list, NSError *err) {
                (void)err;
                rule_gone = (list == nil);
                looked_up = true;
            }];
        CHECK(wait_for(^bool { return looked_up; }) && rule_gone);
    }

    // M5: Recipe timeout signals the entire process group (-pid), so a grandchild gets SIGTERM even if leader ignores SIGTERM.
    {
        NSString *folder = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *gcTerm = [folder stringByAppendingPathComponent:@"gc_term"];
        bool ok = false;
        g_held_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        CHECK(begun_recipe(folder, "300",
            @"trap ':' TERM\n"
             "(sh -c 'trap \"touch gc_term; exit 0\" TERM; touch begun; i=0; while [ $i -lt 300 ]; do sleep 0.05; i=$((i + 1)); done') &\n"
             "wait\n"
             "sleep 30\n"));
        g_held_ns = 0;
        CHECK(recipe_ends(4, &ok) && !ok);
        CHECK([NSFileManager.defaultManager fileExistsAtPath:gcTerm]);
        unsetenv("RAVINE_CLI_BIN");
        unsetenv("RAVINE_RECIPE_TIMEOUT_MS");
        [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
    }

    // L1: Tracked deck window does not rely on fragile NSWindow KVO registration for visibility.
    {
        follow_monitors();
        uint64_t deck_host = open_deck();
        NSWindow *deck = (__bridge NSWindow *)blood_mac_nswindow(deck_host);
        void *obs_before = deck.observationInfo;
        CHECK(ravine_mac_configure_deck(deck_host) == 1);
        CHECK(deck.observationInfo == obs_before);
        [deck orderFrontRegardless];
        CHECK(g_monitors.count == 2);
        [deck orderOut:nil];
        CHECK(g_monitors.count == 0);
        blood_ui_close(deck_host);
    }
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc == 4 && !strcmp(argv[1], "--ask")) return ask(atoi(argv[2]), (AEEventID)strtoul(argv[3], NULL, 10));
        if (argc == 4 && !strcmp(argv[1], "--starve")) return starve(atoi(argv[2]), argv[3]);
        if (argc == 4 && !strcmp(argv[1], "--fork-race")) return fork_race(argv[2], atoi(argv[3]));
        if (argc == 4 && !strcmp(argv[1], "--crash-race")) return crash_race(argv[2], (useconds_t)atoi(argv[3]));
        if (argc < 2) return printf("usage: shim_tests <folder of fonts> [materials.png]\n"), 2;
        // Windows are ordered in and out for the checks, and never drawn over what the person does.
        method_setImplementation(class_getInstanceMethod(NSWindow.class, @selector(makeKeyAndOrderFront:)),
            imp_implementationWithBlock(^(id self, id sender) { (void)self, (void)sender; }));
        g_host = blood_ui_open(800, 600, (const uint8_t *)"Ravine", 6, UI_WINDOW_STANDARD | UI_WINDOW_START_HIDDEN | UI_WINDOW_UNIFIED_TOOLBAR);
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        NSMenu *edit = menu(@"Edit");
        NSInteger edit_items = edit.numberOfItems;
        int wake[2];
        pipe(wake);
        (void)fcntl(wake[0], F_SETFL, O_NONBLOCK);
        CHECK(g_host != 0 && ravine_mac_install_menus(wake[1]) == 1 && ravine_mac_install_menus(wake[1]) == 1);
        uint64_t arg;
        CHECK(ravine_mac_poll_event(&arg) == RAVINE_MAC_APPEARANCE);
#define RUN(test) if (argc < 4 || strstr(#test, argv[3])) do { @autoreleasepool { int was = g_failed; test; printf("%-4s %s\n", was == g_failed ? "ok" : "FAIL", #test); } } while (0)
        test_fonts(argv[1]);
        RUN(test_materials(argc > 2 ? argv[2] : NULL));
        RUN(test_materials_metallib());
        RUN(test_material_clips());
        RUN(test_material_fades());
        RUN(test_material_edges());
        RUN(test_material_raised());
        RUN(test_material_recess());
        RUN(test_material_small_plates());
        RUN(test_material_ridge());
        RUN(test_material_ridge_on_surface());
        RUN(test_window());
        RUN(test_menus(edit, edit_items));
        RUN(test_power_and_activation());
        RUN(test_wake(wake[0]));
        RUN(test_quit());
        RUN(test_secret());
        RUN(test_secret_placeholder());
        RUN(test_secret_window_goes());
        RUN(test_pane());
        RUN(test_pane_is_opaque());
        RUN(test_pane_json_highlight());
        RUN(test_deck());
        RUN(test_deck_outside_click());
        RUN(test_mac_answers());
        RUN(test_dst_local_time());
        RUN(test_unconnected_engine_stop());
        RUN(test_client_wrappers());
        RUN(test_recipe());
        RUN(test_recipe_stop());
        RUN(test_recipe_ends());
        RUN(test_recipe_group());
        RUN(test_recipe_fork_race());
        RUN(test_recipe_limit());
        RUN(test_recipe_starved());
        RUN(test_recipe_says_why());
        RUN(test_leaves_nothing());
        RUN(test_signal());
        RUN(test_trace_mask());
        RUN(test_trace_stream());
        RUN(test_trace_secret());
        RUN(test_trace_dump());
        RUN(test_trace_dump_each_invariant());
        RUN(test_trace_orphan());
        RUN(test_trace_queue());
        RUN(test_trace_crash());
        RUN(test_trace_crash_raised_again());
        RUN(test_trace_crash_before_events());
        RUN(test_trace_debug_default());
        RUN(test_preview_policy());
        RUN(test_preview_ui_delegate());
        RUN(test_preview());
        RUN(test_preview_guards());
        RUN(test_preview_sweep());
        RUN(test_preview_reopened());
        RUN(test_wave_c_mac_regressions());
        RUN(test_open_events());
        blood_ui_close(g_host);
        NSString *name = NSProcessInfo.processInfo.processName;
        [NSUserDefaults.standardUserDefaults removePersistentDomainForName:name];
        for (NSString *kept in @[@"WebKit", @"Caches", @"HTTPStorages"]) {
            if (argc > 3 || ![name isEqualToString:@"shim_tests"]) break;
            [NSFileManager.defaultManager removeItemAtPath:[NSString stringWithFormat:@"%@/Library/%@/shim_tests", NSHomeDirectory(), kept] error:nil];
        }
        printf("%d checks, %d failed\n", g_checks, g_failed);
    }
    return g_failed != 0;
}
