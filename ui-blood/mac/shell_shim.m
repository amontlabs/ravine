// Fonts, materials, the main window's chrome, the menus, the menu bar item and its panel, and what macOS says to
// the app, each event kept in one queue that Blood polls; what the app says of itself on SIGUSR1; and what the
// window asks of the Mac beside: its clock, its keyboard, the app's folders and the start of the engine.
// Each function that Blood calls has an autorelease pool of its own, so that what it makes ends with the call.
#if !__has_feature(objc_arc)
#error "ui-blood/mac requires -fobjc-arc"
#endif
#include "ravine_mac.h"
#import <CoreServices/CoreServices.h>
#import <CoreText/CoreText.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include <errno.h>
#include <fcntl.h>
#include <float.h>
#include <limits.h>
#include <math.h>
#include <os/lock.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

// MARK: Events

enum { EVENT_CAP = 256 };
static os_unfair_lock g_lock = OS_UNFAIR_LOCK_INIT;
static struct { uint32_t kind; uint64_t arg; } g_events[EVENT_CAP];
static uint32_t g_first, g_count;
static int g_wake = -1, g_waited_on = -1;
static bool g_installed;

static void wake_locked(void) {
    while (g_wake >= 0 && write(g_wake, "\1", 1) < 0 && errno == EINTR) {}
}

// An appearance replaces a trailing appearance, and consecutive sleep/wake/active notices coalesce,
// so a queue nobody reads does not fill with duplicates. On overflow: critical events (quit, closed
// preview, finished recipe) and sleep/wake/active events evict the oldest ordinary event first, and
// fall back to evicting the oldest sleep/wake/active event so neither critical events nor fresh
// sleep/wake/active transitions are dropped while never starving a quit.
static bool must_arrive(uint32_t kind) {
    return kind == RAVINE_MAC_QUIT || kind == RAVINE_MAC_PREVIEW_CLOSED || kind == RAVINE_MAC_RECIPE_DONE;
}

static bool is_lifecycle(uint32_t kind) {
    return kind == RAVINE_MAC_WILL_SLEEP || kind == RAVINE_MAC_DID_WAKE || kind == RAVINE_MAC_BECAME_ACTIVE;
}

static bool evict_matching_locked(bool include_lifecycle) {
    uint32_t gone = 0;
    while (gone < g_count) {
        uint32_t k = g_events[(g_first + gone) % EVENT_CAP].kind;
        if (!must_arrive(k) && (include_lifecycle || !is_lifecycle(k))) break;
        gone++;
    }
    if (gone == g_count) return false;
    for (uint32_t i = gone; i + 1 < g_count; i++) {
        g_events[(g_first + i) % EVENT_CAP] = g_events[(g_first + i + 1) % EVENT_CAP];
    }
    g_count--;
    return true;
}

static bool push_locked(uint32_t kind, uint64_t arg) {
    if (g_count > 0) {
        uint32_t last = (g_first + g_count + EVENT_CAP - 1) % EVENT_CAP;
        if (g_events[last].kind == kind && (kind == RAVINE_MAC_APPEARANCE || is_lifecycle(kind))) {
            g_events[last].arg = arg;
            return true;
        }
    }
    if (g_count == EVENT_CAP && (must_arrive(kind) || is_lifecycle(kind))) {
        if (!evict_matching_locked(false)) (void)evict_matching_locked(true);
    }
    if (g_count < EVENT_CAP) {
        uint32_t at = (g_first + g_count++) % EVENT_CAP;
        g_events[at].kind = kind;
        g_events[at].arg = arg;
        if (g_count == 1) wake_locked();
        return true;
    }
    return false;
}

bool rv_push(uint32_t kind, uint64_t arg) {
    os_unfair_lock_lock(&g_lock);
    bool queued = push_locked(kind, arg);
    os_unfair_lock_unlock(&g_lock);
    return queued;
}

uint32_t ravine_mac_poll_event(uint64_t *arg) {
    @autoreleasepool {
        os_unfair_lock_lock(&g_lock);
        // Under the lock, so that no byte is taken of an event this does not see.
        char bytes[16];
        while (g_waited_on >= 0 && read(g_waited_on, bytes, sizeof bytes) > 0) {}
        uint32_t kind = g_count > 0 ? g_events[g_first].kind : RAVINE_MAC_NONE;
        if (arg) *arg = g_count > 0 ? g_events[g_first].arg : 0;
        if (g_count > 0) {
            g_first = (g_first + 1) % EVENT_CAP;
            g_count--;
        }
        os_unfair_lock_unlock(&g_lock);
        return kind;
    }
}

// MARK: Shared by the views laid over Blood's

NSString *rv_text(const uint8_t *bytes, size_t len) {
    if (!bytes || len == 0) return @"";
    return [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding] ?: @"";
}

uint64_t rv_put(NSString *text, uint8_t *out, size_t cap) {
    NSData *bytes NS_VALID_UNTIL_END_OF_SCOPE = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (!out || bytes.length > cap) return 0;
    if (bytes.length > 0) memcpy(out, bytes.bytes, bytes.length);
    return bytes.length;
}

NSData *rv_json(id object) { return [NSJSONSerialization dataWithJSONObject:object options:0 error:nil]; }

RavineStr rv_str(NSData *text) { return (RavineStr){ .ptr = text.bytes, .len = text.length }; }

NSDictionary *rv_answer(RavineStatus status, RavineBuf *out) {
    id answer = nil;
    if (status.code == 0 && out->ptr) {
        answer = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:out->ptr length:out->len] options:0 error:nil];
    }
    ravine_buf_free(out);
    ravine_buf_free(&status.message);
    return [answer isKindOfClass:NSDictionary.class] ? answer : nil;
}

static NSColor *opaque(uint32_t rgb) {
    return [NSColor colorWithSRGBRed:(rgb >> 16 & 255) / 255.0 green:(rgb >> 8 & 255) / 255.0 blue:(rgb & 255) / 255.0 alpha:1];
}

static bool is_dark(NSAppearance *appearance) {
    NSArray *names = @[NSAppearanceNameAqua, NSAppearanceNameDarkAqua];
    return [[appearance bestMatchFromAppearancesWithNames:names] isEqualToString:NSAppearanceNameDarkAqua];
}

NSColor *rv_color(uint32_t light, uint32_t dark) {
    return [NSColor colorWithName:nil dynamicProvider:^(NSAppearance *a) { return opaque(is_dark(a) ? dark : light); }];
}

NSFont *rv_font(NSString *face, CGFloat size) {
    return [NSFont fontWithName:face size:size] ?: [NSFont systemFontOfSize:size];
}

uint32_t rv_key(SEL command) {
    if (command == @selector(insertNewline:)) return NSCarriageReturnCharacter;
    if (command == @selector(cancelOperation:)) return 27;
    if (command == @selector(insertTab:)) return NSTabCharacter;
    return command == @selector(insertBacktab:) ? NSBackTabCharacter : 0;
}

static NSWindow *window_of(uint64_t host) { return (__bridge NSWindow *)blood_mac_nswindow(host); }

__kindof NSView *rv_overlay(uint64_t host, Class kind) {
    for (NSView *view in window_of(host).contentView.subviews) {
        if ([view isKindOfClass:kind]) return view;
    }
    return nil;
}

void rv_place(uint64_t host, NSView *view, NSRect rect, bool dark, NSAutoresizingMaskOptions sizing) {
    NSView *root = window_of(host).contentView;
    if (!root) return;
    rect.origin.y = NSHeight(root.bounds) - NSMaxY(rect);
    view.appearance = [NSAppearance appearanceNamed:dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
    view.autoresizingMask = NSViewMinXMargin | sizing;
    if (!NSEqualRects(view.frame, rect)) view.frame = rect;
    if (view.superview != root) [root addSubview:view];
}

static bool is_laid_over(NSResponder *responder) {
    Class field = NSClassFromString(@"RavineSecretField"), pane = NSClassFromString(@"RavineTextPane");
    NSView *view = [responder isKindOfClass:NSView.class] ? (NSView *)responder : nil;
    while (view && ![view isKindOfClass:field] && ![view isKindOfClass:pane]) view = view.superview;
    return view != nil;
}

// Blood's own view is the first that takes the keyboard. It must have it back, not the window: the
// input methods and dead keys of Blood's fields go through the view that has the keyboard.
void rv_resign(NSWindow *window) {
    NSResponder *typing = window.firstResponder;
    if (![typing isKindOfClass:NSTextView.class] && !is_laid_over(typing)) return;
    for (NSView *view in window.contentView.subviews) {
        if (view.acceptsFirstResponder && [window makeFirstResponder:view]) return;
    }
}

void rv_remove(NSView *view) {
    NSResponder *typing = view.window.firstResponder;
    if ([typing isKindOfClass:NSView.class] && [(NSView *)typing isDescendantOf:view]) rv_resign(view.window);
    [view removeFromSuperview];
}

// MARK: Fonts and materials

// A face the process already has, registered before or installed on the Mac, counts as registered.
uint32_t ravine_mac_register_fonts(const uint8_t *dir, size_t dir_len) {
    @autoreleasepool {
        NSString *folder = rv_text(dir, dir_len);
        uint32_t registered = 0;
        for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:folder error:nil]) {
            if (![@[@"ttf", @"otf", @"woff2"] containsObject:name.pathExtension.lowercaseString]) continue;
            NSURL *file = [NSURL fileURLWithPath:[folder stringByAppendingPathComponent:name]];
            CFErrorRef error = NULL;
            bool ok = CTFontManagerRegisterFontsForURL((__bridge CFURLRef)file, kCTFontManagerScopeProcess, &error);
            CFIndex code = error ? CFErrorGetCode(error) : 0;
            if (error) CFRelease(error);
            registered += ok || code == kCTFontManagerErrorAlreadyRegistered || code == kCTFontManagerErrorDuplicatedName;
        }
        return registered;
    }
}

// Fragment functions over Blood's quads, each cut to the quad's clip as Blood cuts its own. rv_raised: a
// fill, a ring of one point in `second_ink`, and a top light of strength `border.x` that follows the
// corners. rv_recess: the same ring over a shadow of strength `border.x` inside the edge. The light and the
// shadow are as opaque as the fill, so they fade with it. rv_ridge: one column of the timeline, whose crest
// runs from `radii.x` to `border.x` points above the bottom, drawn as eight contours over a faint fill: the
// crest is the strongest, and the ones below it grow stronger toward the rail. Given the color it
// stands on in `second_ink`, it blends its ink over that in sRGB, as Core Graphics does, and draws the
// result as opaque as the fill. Without one it is a translucent ink, which Blood blends in linear light.
#define RV_MAT_COMMON \
    "static float cover(float d, float aa) { return clamp(0.5f - d / (2 * aa), 0.0f, 1.0f); }\n" \
    "static float clip_of(device const QuadInst &q, device const ClipRect *clips, float2 pt, float aa) {\n" \
    "  if ((q.flags & 32u) == 0u) return clip_reject(q.clip, pt) ? 0.0f : 1.0f;\n" \
    "  uint slot = q.flags >> 16u;\n" \
    "  return slot < 16384u ? clip_coverage(clips[slot], pt, aa) : 0.0f;\n" \
    "}\n"

#define RV_MAT_SLAB \
    "struct Slab { float2 p, h; float r, aa, d, cov, clip; };\n" \
    "static Slab slab_of(float4 pos, device const QuadInst &q, constant FrameUniforms &u,\n" \
    "                    device const ClipRect *clips, float2 target_px) {\n" \
    "  Slab s;\n" \
    "  if (!(q.rect.z > 0.0f && q.rect.w > 0.0f)) {\n" \
    "    s.p = float2(0.0f); s.h = float2(0.0f); s.r = 0.0f; s.aa = 1.0f; s.d = 1.0f; s.cov = 0.0f; s.clip = 0.0f;\n" \
    "    return s;\n" \
    "  }\n" \
    "  float2 pt = frag_pt(pos, u.viewport_pt, target_px, u.scale), end = q.rect.xy + q.rect.zw;\n" \
    "  s.aa = 0.5f / max(u.scale, 1.0f); s.clip = clip_of(q, clips, pt, s.aa);\n" \
    "  s.h = q.rect.zw * 0.5f; s.p = pt - (q.rect.xy + s.h); s.r = max(float(q.radii.x), 0.0f);\n" \
    "  s.d = sdf_rrect(s.p, s.h, s.r, false);\n" \
    "  s.cov = s.r > 0.01f ? cover(s.d, s.aa) : float(all(pt >= q.rect.xy) && all(pt < end));\n" \
    "  return s;\n" \
    "}\n" \
    "static QuadFOut ringed(Slab s, float4 c, float4 ink) {\n" \
    "  float4 k = ink * clamp(s.cov - cover(s.d + 1, s.aa), 0.0f, 1.0f);\n" \
    "  return quad_over((k + c * max(s.cov - k.a, 0.0f)) * s.clip);\n" \
    "}\n"

static const char MAT_ALL[] =
    RV_MAT_COMMON RV_MAT_SLAB
    "static float3 rv_lin_to_srgb(float3 c) {\n"
    "  c = clamp(c, 0.0f, 1.0f);\n"
    "  return select(1.055f * pow(max(c, 0.0031308f), 1.0f / 2.4f) - 0.055f, c * 12.92f, c <= 0.0031308f);\n"
    "}\n"
    "static float3 rv_srgb_to_lin(float3 c) {\n"
    "  c = clamp(c, 0.0f, 1.0f);\n"
    "  return select(pow(max(c + 0.055f, 0.09545f) / 1.055f, 2.4f), c / 12.92f, c <= 0.04045f);\n"
    "}\n"
    "fragment QuadFOut rv_raised(QuadVOut in [[stage_in]], device const QuadInst *qs [[buffer(0)]],\n"
    "                            constant FrameUniforms &u [[buffer(1)]], device const ClipRect *clips [[buffer(2)]],\n"
    "                            constant float2 &target_px [[buffer(4)]]) {\n"
    "  device const QuadInst &q = qs[in.iid]; Slab s = slab_of(in.pos, q, u, clips, target_px);\n"
    "  if (s.cov * s.clip <= 0.0005f) discard_fragment();\n"
    "  float lip = cover(-sdf_rrect(s.p - float2(0, 1), s.h, s.r, false), s.aa) * float(q.border.x);\n"
    "  float4 c = float4(q.fill);\n"
    "  return ringed(s, float4(c.rgb * (1 - lip) + lip * c.a, c.a), float4(q.second_ink));\n"
    "}\n"
    "fragment QuadFOut rv_recess(QuadVOut in [[stage_in]], device const QuadInst *qs [[buffer(0)]],\n"
    "                            constant FrameUniforms &u [[buffer(1)]], device const ClipRect *clips [[buffer(2)]],\n"
    "                            constant float2 &target_px [[buffer(4)]]) {\n"
    "  device const QuadInst &q = qs[in.iid]; Slab s = slab_of(in.pos, q, u, clips, target_px);\n"
    "  if (s.cov * s.clip <= 0.0005f) discard_fragment();\n"
    "  float dim = (1 - shadow_rounded_box(s.p - float2(0, 1), s.h, s.r, 1, s.r <= 0.01f)) * float(q.border.x);\n"
    "  float4 c = float4(q.fill);\n"
    "  return ringed(s, float4(c.rgb * (1 - dim), c.a), float4(q.second_ink));\n"
    "}\n"
    "fragment QuadFOut rv_ridge(QuadVOut in [[stage_in]], device const QuadInst *qs [[buffer(0)]],\n"
    "                           constant FrameUniforms &u [[buffer(1)]], device const ClipRect *clips [[buffer(2)]],\n"
    "                           constant float2 &target_px [[buffer(4)]]) {\n"
    "  device const QuadInst &q = qs[in.iid]; float2 pt = frag_pt(in.pos, u.viewport_pt, target_px, u.scale);\n"
    "  float w = q.rect.z, y = q.rect.y + q.rect.w - pt.y;\n"
    "  if (!(w > 0.0f && q.rect.w > 0.0f) || pt.x < q.rect.x || pt.x >= q.rect.x + w || y < -1 || y > q.rect.w) discard_fragment();\n"
    "  float aa = 0.5f / max(u.scale, 1.0f), clip = clip_of(q, clips, pt, aa);\n"
    "  float h0 = float(q.radii.x), h1 = float(q.border.x), h = mix(h0, h1, (pt.x - q.rect.x) / w), m = (h1 - h0) / w;\n"
    "  if (clip <= 0.0005f || h < 0.05f) discard_fragment();\n"
    "  float a = 0.09f * cover(y - h, aa) * step(0.0f, y);\n"
    "  for (int k = 1; k <= 8; k++) {\n"
    "    float f = k / 8.0f, away = abs(y - h * f) / sqrt(1 + m * m * f * f);\n"
    "    float c = cover(away - 0.46f, aa) * (k == 8 ? 0.96f : 0.32f + 0.056f * (8 - k));\n"
    "    a = c + a * (1 - c);\n"
    "  }\n"
    "  float4 ink = float4(q.fill), under = float4(q.second_ink);\n"
    "  if (under.a <= 0.0005f) return quad_over(ink * (a * clip));\n"
    "  float fade = clamp(ink.a, 0.0f, 1.0f);\n"
    "  if (a <= 0.0005f || fade <= 0.0005f) discard_fragment();\n"
    "  float3 fg = rv_lin_to_srgb(ink.rgb / max(ink.a, 0.0005f)), bg = rv_lin_to_srgb(under.rgb / under.a);\n"
    "  return quad_over(float4(rv_srgb_to_lin(mix(bg, fg, a)) * (fade * clip), fade * clip));\n"
    "}\n";

static const char *const RV_MAT_NAMES[3] = { "rv_raised", "rv_recess", "rv_ridge" };
static bool g_materials_used_metallib;

bool rv_materials_used_metallib(void) { return g_materials_used_metallib; }

uint32_t rv_register_materials_metallib(uint64_t host, const uint8_t *data, size_t len) {
    @autoreleasepool {
        if (!host || !data || len == 0) return 0;
        for (uint32_t i = 0; i < 3; i++) {
            if (!blood_mac_register_material_metallib(host, i + 1, data, len, RV_MAT_NAMES[i], strlen(RV_MAT_NAMES[i]))) {
                return 0;
            }
        }
        g_materials_used_metallib = true;
        return 1;
    }
}

uint32_t rv_register_materials_msl(uint64_t host) {
    @autoreleasepool {
        if (!host) return 0;
        for (uint32_t i = 0; i < 3; i++) {
            if (!blood_mac_register_material(host, i + 1, MAT_ALL, sizeof(MAT_ALL) - 1, RV_MAT_NAMES[i], strlen(RV_MAT_NAMES[i]))) {
                return 0;
            }
        }
        g_materials_used_metallib = false;
        return 1;
    }
}

static NSURL *bundled_materials_metallib_url(void) {
    NSURL *url = [NSBundle.mainBundle URLForResource:@"ravine_materials" withExtension:@"metallib"];
    if (url && [NSFileManager.defaultManager isReadableFileAtPath:url.path]) return url;
    NSString *exe = NSBundle.mainBundle.executablePath;
    if (exe.length > 0) {
        NSString *res = [[exe.stringByDeletingLastPathComponent stringByDeletingLastPathComponent]
            stringByAppendingPathComponent:@"Resources/ravine_materials.metallib"];
        if ([NSFileManager.defaultManager isReadableFileAtPath:res]) return [NSURL fileURLWithPath:res];
    }
    return nil;
}

uint32_t ravine_mac_register_materials(uint64_t host) {
    @autoreleasepool {
        if (!host) return 0;
        NSURL *url = bundled_materials_metallib_url();
        if (url) {
            NSData *bytes NS_VALID_UNTIL_END_OF_SCOPE = [NSData dataWithContentsOfURL:url];
            if (bytes.length > 0 && rv_register_materials_metallib(host, bytes.bytes, bytes.length)) return 1;
        }
        return rv_register_materials_msl(host);
    }
}

// MARK: What macOS says to the app

static NSString *const LOOK_KEY = @"ravine.appearance";
static NSArray<NSString *> *g_look_names;
static uint32_t g_look, g_menu_state, g_status_waiting;
static bool g_status_connected;
static NSMenu *g_go;
static NSStatusItem *g_status;
static __weak NSWindow *g_main, *g_deck, *g_status_click_window;
static NSHashTable<NSWindow *> *g_closed_decks;
static char kAppearanceKVO, kDeckGuardKey;
static NSMutableArray<NSValue *> *g_quits;
// Blood posts it for its window: AppKit tells only the window's delegate.
static NSNotificationName const FULL_SCREEN_FAILED = @"BloodUiWindowDidFailToEnterFullScreenNotification";

static uint64_t appearance(void) {
    NSWorkspace *mac = NSWorkspace.sharedWorkspace;
    return (is_dark(NSApp.effectiveAppearance) ? RAVINE_MAC_DARK : 0)
        | (mac.accessibilityDisplayShouldIncreaseContrast ? RAVINE_MAC_MORE_CONTRAST : 0)
        | (mac.accessibilityDisplayShouldReduceMotion ? RAVINE_MAC_LESS_MOTION : 0) | (uint64_t)g_look << 8;
}

static void push_appearance(void) { rv_push(RAVINE_MAC_APPEARANCE, appearance()); }

static void follow_deck(NSWindow *window);
static void watch_clicks(void);

@interface RavineShim : NSObject <NSMenuItemValidation>
@end

@implementation RavineShim
- (void)observeValueForKeyPath:(NSString *)path ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if (context == &kAppearanceKVO) {
        push_appearance();
    } else {
        [super observeValueForKeyPath:path ofObject:object change:change context:context];
    }
}
- (void)deckCloses:(NSNotification *)note {
    NSWindow *closing = note.object;
    if (closing) {
        if (!g_closed_decks) {
            g_closed_decks = [NSHashTable hashTableWithOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality];
        }
        [g_closed_decks addObject:closing];
    }
    if (!closing || closing == g_deck) follow_deck(nil);
}
- (void)appWillHide:(NSNotification *)note {
    (void)note;
    NSWindow *deck = g_deck;
    if (deck) {
        [deck close];
        if (g_deck == deck) follow_deck(nil);
    } else {
        watch_clicks();
    }
}
- (void)displayOptionsChanged:(NSNotification *)note {
    (void)note;
    push_appearance();
}
- (void)willSleep:(NSNotification *)note {
    (void)note;
    rv_push(RAVINE_MAC_WILL_SLEEP, 0);
}
- (void)didWake:(NSNotification *)note {
    (void)note;
    rv_push(RAVINE_MAC_DID_WAKE, 0);
}
- (void)didBecomeActive:(NSNotification *)note {
    (void)note;
    rv_push(RAVINE_MAC_BECAME_ACTIVE, 0);
}
// A toolbar would lay a band of its own over the top bar of a full-screen window.
- (void)fullScreenChanged:(NSNotification *)note {
    ((NSWindow *)note.object).toolbar.visible = ![note.name isEqualToString:NSWindowWillEnterFullScreenNotification];
}
- (void)reopen:(NSAppleEventDescriptor *)event reply:(NSAppleEventDescriptor *)reply {
    (void)event, (void)reply;
    rv_push(RAVINE_MAC_REOPEN, 0);
}
// The sender, the login window for a logout, waits for the reply until ravine_mac_answer_quit. AppKit's
// own handler would ask Blood's delegate, which says no at once, and a no calls off the logout. A quit
// that Ravine will never hear of is answered no at once, so that its sender does not wait for nothing.
- (void)quit:(NSAppleEventDescriptor *)event reply:(NSAppleEventDescriptor *)reply {
    NSAppleEventDescriptor *given = [event attributeDescriptorForKeyword:kAEQuitReason] ?: [event paramDescriptorForKeyword:kAEQuitReason];
    OSType why = given.enumCodeValue ?: given.typeCodeValue;
    if (!rv_push(RAVINE_MAC_QUIT, why == kAEReallyLogOut || why == kAEShutDown || why == kAERestart)) {
        [reply setParamDescriptor:[NSAppleEventDescriptor descriptorWithInt32:userCanceledErr] forKeyword:keyErrorNumber];
        return;
    }
    NSAppleEventManagerSuspensionID waiting = [NSAppleEventManager.sharedAppleEventManager suspendCurrentAppleEvent];
    if (waiting) [g_quits addObject:[NSValue valueWithPointer:waiting]];
}
- (void)statusItem:(id)sender {
    (void)sender;
    NSWindow *clicked_win = NSApp.currentEvent.window;
    NSWindow *item = g_status.button.window;
    // Pressed from the keyboard, it comes with an event of whatever window has the keyboard: only one of the item's own
    // class is its window on a display.
    bool is_item_window = item && [clicked_win isKindOfClass:item.class] && !NSIsEmptyRect(clicked_win.frame);
    if (is_item_window) {
        g_status_click_window = clicked_win;
    } else {
        g_status_click_window = item;
    }
    rv_push(RAVINE_MAC_STATUS_ITEM, 0);
}
- (void)look:(NSMenuItem *)item { ravine_mac_set_appearance((uint32_t)item.tag); }
- (void)command:(NSMenuItem *)item { rv_push((uint32_t)item.tag, [item.representedObject unsignedLongLongValue]); }
- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item.action == @selector(look:)) item.state = item.tag == g_look ? NSControlStateValueOn : NSControlStateValueOff;
    if (item.tag == RAVINE_MAC_QUIT_OTHER) {
        item.title = g_menu_state & RAVINE_MAC_QUIT_STOPS ? @"Quit and Keep Running" : @"Stop Computers and Quit";
    }
    if (item.tag == RAVINE_MAC_INSPECTOR) return (g_menu_state & RAVINE_MAC_CAN_INSPECT) != 0;
    return item.tag != RAVINE_MAC_RECONNECT || (g_menu_state & RAVINE_MAC_CAN_RECONNECT) != 0;
}
@end

static RavineShim *shim(void) {
    static RavineShim *one;
    return one ?: (one = [RavineShim new]);
}

void ravine_mac_set_appearance(uint32_t look) {
    @autoreleasepool {
        if (look >= g_look_names.count) return;
        g_look = look;
        [NSUserDefaults.standardUserDefaults setObject:g_look_names[look] forKey:LOOK_KEY];
        NSAppearanceName name = look == RAVINE_MAC_LOOK_DARK ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua;
        NSApp.appearance = look == RAVINE_MAC_LOOK_SYSTEM ? nil : [NSAppearance appearanceNamed:name];
        push_appearance();
    }
}

uint32_t ravine_mac_answer_quit(bool quit) {
    @autoreleasepool {
        NSAppleEventManager *events = NSAppleEventManager.sharedAppleEventManager;
        // Resuming one can bring in another, which waits for an answer of its own.
        NSArray<NSValue *> *pending = [g_quits copy];
        [g_quits removeAllObjects];
        for (NSValue *value in pending) {
            NSAppleEventManagerSuspensionID waiting = value.pointerValue;
            NSAppleEventDescriptor *no = [NSAppleEventDescriptor descriptorWithInt32:userCanceledErr];
            if (!quit) [[events replyAppleEventForSuspensionID:waiting] setParamDescriptor:no forKeyword:keyErrorNumber];
            [events resumeWithSuspensionID:waiting];
        }
        return (uint32_t)pending.count;
    }
}

// MARK: What the app says of itself

static id place_of(NSWindow *window) {
    if (!window) return NSNull.null;
    NSRect at = window.frame;
    return @{ @"visible": @(window.visible), @"frame": @[@(NSMinX(at)), @(NSMinY(at)), @(NSWidth(at)), @(NSHeight(at))] };
}

static const uint64_t SIGNAL_DUMP_INTERVAL_NS = 1000000000ULL;
static uint64_t g_last_signal_dump_ns;

// Matches app/Scripts/launch-traced.sh and AppTracer.TracerConfig.fromEnvironment: unset or
// 0/off/false/no/disabled leaves tracing off; presets or valid comma-separated categories turn it on.
static bool trace_enabled(NSString *raw) {
    NSString *mode = [[raw ?: @"" stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] lowercaseString];
    if (mode.length == 0) return false;
    if ([@[@"0", @"off", @"false", @"no", @"disabled"] containsObject:mode]) return false;
    if ([@[@"1", @"on", @"true", @"yes", @"debug", @"full", @"all"] containsObject:mode]) return true;
    NSSet<NSString *> *known = [NSSet setWithObjects:@"input", @"hittest", @"focus", @"panel", @"store", @"invariants", @"all", nil];
    bool any = false;
    for (NSString *part in [mode componentsSeparatedByString:@","]) {
        NSString *token = [part stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (token.length == 0) continue;
        if (![known containsObject:token]) return false;
        any = true;
    }
    return any;
}

// One line of JSON, with nothing in it that a person typed or that a computer answered. Only written when
// RAVINE_TRACE enables tracing and at most once per second. When RAVINE_TRACE_FILE is set, it must be a
// single-link regular file owned by this user with no group/other permissions; rejected paths are refused
// without falling back to standard error. What cannot be written at once is dropped: the main thread waits for no reader.
static void dump(void) {
    NSDictionary<NSString *, NSString *> *environment = NSProcessInfo.processInfo.environment;
    if (!trace_enabled(environment[@"RAVINE_TRACE"])) return;
    uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    if (g_last_signal_dump_ns != 0 && now - g_last_signal_dump_ns < SIGNAL_DUMP_INTERVAL_NS) return;
    g_last_signal_dump_ns = now;

    NSString *file NS_VALID_UNTIL_END_OF_SCOPE =
        [environment[@"RAVINE_TRACE_FILE"] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    int fd = -1, flags = -1;
    if (file.length > 0) {
        fd = open(file.fileSystemRepresentation, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0600);
        if (fd < 0) return;
        struct stat st;
        if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != geteuid() || (st.st_mode & 0077) != 0 || st.st_nlink != 1) {
            close(fd);
            return;
        }
    } else {
        fd = fcntl(STDERR_FILENO, F_DUPFD_CLOEXEC, 0);
        if (fd < 0) return;
        flags = fcntl(fd, F_GETFL);
    }

    os_unfair_lock_lock(&g_lock);
    uint32_t events = g_count;
    os_unfair_lock_unlock(&g_lock);
    uint64_t looks = appearance();
    NSMutableArray<NSString *> *computers = [NSMutableArray new];
    for (NSMenuItem *item in g_go.itemArray) {
        if (item.tag == RAVINE_MAC_COMPUTER && !item.isSeparatorItem) {
            [computers addObject:item.title ?: @""];
        }
    }
    NSMutableData *line NS_VALID_UNTIL_END_OF_SCOPE = [[NSJSONSerialization dataWithJSONObject:@{
        @"event": @"ravine_mac.sigusr1", @"pid": @(getpid()), @"main": place_of(g_main), @"deck": place_of(g_deck),
        @"previews": @(rv_preview_count()), @"events": @(events), @"look": g_look_names[g_look],
        @"dark": @((looks & RAVINE_MAC_DARK) != 0), @"more_contrast": @((looks & RAVINE_MAC_MORE_CONTRAST) != 0),
        @"less_motion": @((looks & RAVINE_MAC_LESS_MOTION) != 0),
        @"connected": @((BOOL)g_status_connected), @"waiting": @(g_status_waiting), @"computers": computers,
        @"materials": g_materials_used_metallib ? @"metallib" : @"msl",
    } options:NSJSONWritingSortedKeys error:nil] mutableCopy];
    if (!line) {
        close(fd);
        return;
    }
    [line appendBytes:"\n" length:1];

    (void)fcntl(fd, F_SETNOSIGPIPE, 1);
    // A copy of a descriptor shares its flags with every process that has the same standard error, such as the shell
    // Ravine was started from: they are put back once the line is written.
    if (flags >= 0) (void)fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    const uint8_t *p = line.bytes;
    size_t left = line.length;
    while (left > 0) {
        ssize_t n = write(fd, p, left);
        if (n > 0) {
            p += (size_t)n;
            left -= (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
    if (flags >= 0) (void)fcntl(fd, F_SETFL, flags);
    close(fd);
}

// Ignore SIGUSR1 from process startup before main() runs so an early `kill -USR1` probe never
// terminates the process before `ravine_mac_configure_main_window` installs the dispatch source.
__attribute__((constructor))
static void ravine_ignore_sigusr1_early(void) {
    signal(SIGUSR1, SIG_IGN);
}

// The signal itself is ignored, so it does not end the app, and the source hears of it all the same. The line is
// written on the main thread, between two events, where every call is allowed.
static void answer_signal(void) {
    static dispatch_source_t asked;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        asked = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGUSR1, 0, dispatch_get_main_queue());
        if (!asked) return;
        signal(SIGUSR1, SIG_IGN);
        dispatch_source_set_event_handler(asked, ^{
            @autoreleasepool { dump(); }
        });
        dispatch_resume(asked);
    });
}

// MARK: Menus

static NSMenuItem *add(NSMenu *menu, NSInteger at, uint32_t event, NSString *title, NSString *key) {
    NSMenuItem *item = [menu insertItemWithTitle:title action:@selector(command:) keyEquivalent:key atIndex:at];
    item.target = shim();
    item.tag = event;
    return item;
}

static NSMenu *add_menu(NSMenu *bar, NSInteger at, NSString *title) {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:title];
    [bar insertItemWithTitle:title action:nil keyEquivalent:@"" atIndex:at].submenu = menu;
    return menu;
}

static NSMenuItem *add_find(NSMenu *edit, NSString *title, NSString *key, NSTextFinderAction action) {
    NSMenuItem *item = [edit addItemWithTitle:title action:@selector(performTextFinderAction:) keyEquivalent:key];
    item.tag = action;
    return item;
}

// Blood's bar is App, Edit, View, Window, and it tells its Edit menu by the pointer to keep ⌘C and its
// like for its own fields, so items go into the menus that are there and none is replaced.
static bool build_menus(NSMenu *bar) {
    NSInteger edit_at = -1, view_at = -1, win_at = -1;
    for (NSInteger i = 0; i < bar.numberOfItems; i++) {
        NSString *title = [bar itemAtIndex:i].submenu.title;
        if ([title isEqualToString:@"Edit"]) edit_at = i;
        if ([title isEqualToString:@"View"]) view_at = i;
        if ([title isEqualToString:@"Window"]) win_at = i;
    }
    if (edit_at < 1 || view_at < 0) return false;

    NSMenu *app = [bar itemAtIndex:0].submenu, *edit = [bar itemAtIndex:edit_at].submenu, *view = [bar itemAtIndex:view_at].submenu;
    NSMenu *win = win_at >= 0 ? [bar itemAtIndex:win_at].submenu : nil;

    NSMenu *services = [[NSMenu alloc] initWithTitle:@"Services"];
    [app insertItemWithTitle:@"About Ravine" action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@"" atIndex:0];
    [app insertItem:NSMenuItem.separatorItem atIndex:1];
    add(app, 2, RAVINE_MAC_SETTINGS, @"Settings…", @",");
    [app insertItem:NSMenuItem.separatorItem atIndex:3];
    [app insertItemWithTitle:@"Services" action:nil keyEquivalent:@"" atIndex:4].submenu = services;
    [NSApp setServicesMenu:services];
    [app insertItem:NSMenuItem.separatorItem atIndex:5];
    add(app, app.numberOfItems, RAVINE_MAC_QUIT_OTHER, @"Stop Computers and Quit", @"q").keyEquivalentModifierMask =
        NSEventModifierFlagCommand | NSEventModifierFlagOption;

    bool has_delete = false;
    NSInteger paste_at = -1;
    for (NSInteger i = 0; i < edit.numberOfItems; i++) {
        SEL act = [edit itemAtIndex:i].action;
        if (act == @selector(delete:)) has_delete = true;
        if (act == @selector(paste:)) paste_at = i;
    }
    if (!has_delete) {
        NSInteger delete_at = paste_at >= 0 ? paste_at + 1 : edit.numberOfItems;
        [edit insertItemWithTitle:@"Delete" action:@selector(delete:) keyEquivalent:@"" atIndex:delete_at];
    }
    [edit addItem:NSMenuItem.separatorItem];
    add_find(edit, @"Find…", @"f", NSTextFinderActionShowFindInterface);
    add_find(edit, @"Find Next", @"g", NSTextFinderActionNextMatch);
    add_find(edit, @"Find Previous", @"G", NSTextFinderActionPreviousMatch).keyEquivalentModifierMask =
        NSEventModifierFlagCommand | NSEventModifierFlagShift;

    add(view, 0, RAVINE_MAC_INSPECTOR, @"Toggle Inspector", @"i");
    [view insertItem:NSMenuItem.separatorItem atIndex:1];
    NSMenu *looks = add_menu(view, 2, @"Appearance");
    for (NSString *name in g_look_names) {
        add(looks, looks.numberOfItems, (uint32_t)looks.numberOfItems, name.capitalizedString, @"").action = @selector(look:);
    }
    [view insertItem:NSMenuItem.separatorItem atIndex:3];

    if (win) {
        [win addItem:NSMenuItem.separatorItem];
        add(win, win.numberOfItems, RAVINE_MAC_REOPEN, @"Ravine", @"");
        [win addItemWithTitle:@"Bring All to Front" action:@selector(arrangeInFront:) keyEquivalent:@""];
    }

    g_go = add_menu(bar, view_at + 1, @"Go");
    add(g_go, 0, RAVINE_MAC_OVERVIEW, @"Overview", @"1");
    [g_go addItem:NSMenuItem.separatorItem];
    add(g_go, 2, RAVINE_MAC_JUMP_TO, @"Jump To…", @"k");
    add(g_go, 3, RAVINE_MAC_SECRETS, @"Secrets", @"5");
    add(g_go, 4, RAVINE_MAC_RECONNECT, @"Reconnect Now", @"r");

    NSMenu *file = add_menu(bar, edit_at, @"File");
    add(file, 0, RAVINE_MAC_NEW_COMPUTER, @"New Computer…", @"n");
    add(file, 1, RAVINE_MAC_SERVERS, @"Servers…", @"");
    return true;
}

uint32_t ravine_mac_install_menus(int32_t wake_fd) {
    @autoreleasepool {
        // A write must neither wait on a full pipe nor end the app when the other end is gone.
        int next = wake_fd < 0 ? -1 : fcntl(wake_fd, F_DUPFD_CLOEXEC, 0);
        if (next >= 0) {
            int flags = fcntl(next, F_GETFL);
            if (flags < 0 || fcntl(next, F_SETFL, flags | O_NONBLOCK) < 0) {
                close(next);
                next = -1;
            } else {
                (void)fcntl(next, F_SETNOSIGPIPE, 1);
            }
        }
        if (wake_fd >= 0 && next < 0) return 0;
        if (!g_go) {
            g_quits = [NSMutableArray new];
            g_look_names = @[@"system", @"dark", @"light"];
            if (!build_menus(NSApp.mainMenu)) {
                if (next >= 0) close(next);
                return 0;
            }
        }
        os_unfair_lock_lock(&g_lock);
        int old = g_wake;
        g_wake = next;
        if (g_count > 0) wake_locked();
        os_unfair_lock_unlock(&g_lock);
        if (old >= 0) close(old);
        if (g_installed) return 1;
        g_installed = true;

        answer_signal();
        [NSApp addObserver:shim() forKeyPath:@"effectiveAppearance" options:0 context:&kAppearanceKVO];
        NSNotificationCenter *workspace = NSWorkspace.sharedWorkspace.notificationCenter;
        [workspace addObserver:shim() selector:@selector(displayOptionsChanged:)
            name:NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification object:nil];
        [workspace addObserver:shim() selector:@selector(willSleep:)
            name:NSWorkspaceWillSleepNotification object:nil];
        [workspace addObserver:shim() selector:@selector(didWake:)
            name:NSWorkspaceDidWakeNotification object:nil];
        [NSNotificationCenter.defaultCenter addObserver:shim() selector:@selector(didBecomeActive:)
            name:NSApplicationDidBecomeActiveNotification object:NSApp];
        NSAppleEventManager *events = NSAppleEventManager.sharedAppleEventManager;
        [events setEventHandler:shim() andSelector:@selector(reopen:reply:) forEventClass:kCoreEventClass andEventID:kAEReopenApplication];
        [events setEventHandler:shim() andSelector:@selector(quit:reply:) forEventClass:kCoreEventClass andEventID:kAEQuitApplication];
        NSUInteger saved = [g_look_names indexOfObject:[NSUserDefaults.standardUserDefaults stringForKey:LOOK_KEY] ?: @""];
        ravine_mac_set_appearance(saved == NSNotFound ? RAVINE_MAC_LOOK_SYSTEM : (uint32_t)saved);
        return 1;
    }
}

int32_t ravine_mac_open_events(void) {
    @autoreleasepool {
        int ends[2];
        if (g_waited_on >= 0) return g_waited_on;
        if (pipe(ends) != 0) return -1;
        (void)fcntl(ends[0], F_SETFD, FD_CLOEXEC);
        bool made = fcntl(ends[0], F_SETFL, O_NONBLOCK) == 0 && ravine_mac_install_menus(ends[1]) != 0;
        // The shim writes to a copy of its own.
        close(ends[1]);
        if (made) g_waited_on = ends[0];
        else close(ends[0]);
        return made ? ends[0] : -1;
    }
}

// The first seven computers have a key: ⌘2 to ⌘4, then ⌘6 to ⌘9, since ⌘5 is Secrets.
void ravine_mac_set_menus(const uint64_t *ids, size_t count, const uint8_t *names, size_t names_len, uint32_t state) {
    @autoreleasepool {
        g_menu_state = state;
        if (!ids || !names || names_len == 0) count = 0;
        for (NSMenuItem *item in g_go.itemArray) {
            if (item.tag == RAVINE_MAC_COMPUTER) [g_go removeItem:item];
        }
        // Split at the character itself: searched for as text, a newline before a combining mark is not found.
        NSCharacterSet *newline = [NSCharacterSet characterSetWithCharactersInString:@"\n"];
        NSArray<NSString *> *lines = [rv_text(names, names_len) componentsSeparatedByCharactersInSet:newline];
        NSUInteger shown = g_go ? MIN(count, lines.count) : 0;
        for (NSUInteger i = 0; i < shown; i++) {
            NSString *key = i < 7 ? [NSString stringWithFormat:@"%lu", i + (i < 3 ? 2 : 3)] : @"";
            add(g_go, (NSInteger)i + 2, RAVINE_MAC_COMPUTER, lines[i], key).representedObject = @(ids[i]);
        }
        if (shown == 0) return;
        NSMenuItem *line = NSMenuItem.separatorItem;
        line.tag = RAVINE_MAC_COMPUTER;
        [g_go insertItem:line atIndex:(NSInteger)shown + 2];
    }
}

// MARK: The main window, the menu bar item and its panel

uint32_t ravine_mac_configure_main_window(uint64_t host) {
    @autoreleasepool {
        NSWindow *window = window_of(host);
        if (!window) return 0;
        g_main = window;
        if (!window.toolbar) {
            window.toolbar = [[NSToolbar alloc] initWithIdentifier:@"ravine.main"];
            window.toolbar.displayMode = NSToolbarDisplayModeIconOnly;
            window.toolbar.allowsUserCustomization = NO;
        }
        window.toolbarStyle = NSWindowToolbarStyleUnifiedCompact;
        window.titlebarSeparatorStyle = NSTitlebarSeparatorStyleNone;
        // Observed once however often this is called.
        for (NSNotificationName name in @[NSWindowWillEnterFullScreenNotification, NSWindowDidExitFullScreenNotification, FULL_SCREEN_FAILED]) {
            [NSNotificationCenter.defaultCenter removeObserver:shim() name:name object:window];
            [NSNotificationCenter.defaultCenter addObserver:shim() selector:@selector(fullScreenChanged:) name:name object:window];
        }
        return [window setFrameAutosaveName:@"ravine.main"];
    }
}

// The mark of design/geometry.json with half a point around it. A template: the menu bar colors it.
static NSImage *brand_mark(void) {
    static const char svg[] =
        "<svg xmlns='http://www.w3.org/2000/svg' width='18' height='18' viewBox='-1.88 -1.88 67.76 67.76'>"
        "<path d='M11.2 29.2C11.2 16.8 19.6 10.4 32 10.4H50.8C51.8 10.4 52.4 11 52.4 12V20.4C52.4 21.4 51.8 22 50.8 22H33.2"
        "C26.4 22 22.8 25.2 22.8 31.6V52C22.8 53 22.2 53.6 21.2 53.6H12.8C11.8 53.6 11.2 53 11.2 52V29.2Z'/>"
        "<path d='M30 35.2C30 31.6 32.4 29.2 36 29.2H50.8C51.8 29.2 52.4 29.8 52.4 30.8V52C52.4 53 51.8 53.6 50.8 53.6H31.6"
        "C30.6 53.6 30 53 30 52V35.2Z'/></svg>";
    NSImage *image = [[NSImage alloc] initWithData:[NSData dataWithBytes:svg length:sizeof(svg) - 1]];
    image.template = YES;
    return image;
}

void ravine_mac_set_status_item(uint32_t waiting_count, bool connected) {
    @autoreleasepool {
        g_status_waiting = waiting_count;
        g_status_connected = connected;
        if (!g_status) {
            g_status = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
            g_status.button.image = brand_mark();
            g_status.button.imagePosition = NSImageLeading;
            g_status.button.target = shim();
            g_status.button.action = @selector(statusItem:);
        }
        NSStatusBarButton *button = g_status.button;
        button.title = waiting_count > 0 ? [NSString stringWithFormat:@"%u", waiting_count] : @"";
        button.appearsDisabled = !connected;
        button.accessibilityLabel = waiting_count > 0 ? [NSString stringWithFormat:@"Ravine, %u waiting", waiting_count] : @"Ravine";
    }
}

static bool is_status_item_click(NSEvent *event, NSPoint at) {
    NSWindow *primary = g_status.button.window;
    NSWindow *clicked_win = g_status_click_window;
    Class status_class = primary.class ?: clicked_win.class;
    if (event.window) {
        if (event.window == primary || event.window == clicked_win) return true;
        if (status_class && [event.window isKindOfClass:status_class]) return true;
    }
    if (primary && !NSIsEmptyRect(primary.frame) && NSPointInRect(at, primary.frame)) return true;
    if (clicked_win && !NSIsEmptyRect(clicked_win.frame) && NSPointInRect(at, clicked_win.frame)) return true;
    if (status_class) {
        for (NSWindow *win in NSApp.windows) {
            if ([win isKindOfClass:status_class] && !NSIsEmptyRect(win.frame) && NSPointInRect(at, win.frame)) {
                return true;
            }
        }
    }
    return false;
}

// A click on the deck is for it, and one on the menu bar item has Ravine put it away: the item has a window of the
// same class on each display. Any other closes the deck as AppKit would, so Blood says so to Shell.on_close;
// `performClose:` does nothing to a window with no close button.
static void clicked(NSEvent *event) {
    NSWindow *deck = g_deck;
    if (!deck) return;
    NSPoint at = event.window ? [event.window convertPointToScreen:event.locationInWindow] : event.locationInWindow;
    if (is_status_item_click(event, at) || NSPointInRect(at, deck.frame)) return;
    [deck close];
}

// Two monitors while the deck is on screen, for the clicks on Ravine's own windows and for those on every other
// app's, and none while it is not.
static void watch_clicks(void) {
    static NSMutableArray *monitors;
    for (id monitor in monitors) [NSEvent removeMonitor:monitor];
    monitors = [NSMutableArray new];
    if (!g_deck.visible) return;
    NSEventMask down = NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskOtherMouseDown;
    id own = [NSEvent addLocalMonitorForEventsMatchingMask:down handler:^NSEvent *(NSEvent *event) {
        clicked(event);
        return event;
    }];
    id others = [NSEvent addGlobalMonitorForEventsMatchingMask:down handler:^(NSEvent *event) { clicked(event); }];
    if (own) [monitors addObject:own];
    if (others) [monitors addObject:others];
}

// Attached to the currently tracked deck window so that even if a deck deallocates without
// NSWindowWillCloseNotification, NSEvent monitors are cleaned up with zero KVO dealloc hazard.
@interface RavineDeckDeallocGuard : NSObject {
@public
    bool _armed;
}
@end

@implementation RavineDeckDeallocGuard
- (void)dealloc {
    if (!_armed) return;
    if (NSThread.isMainThread) {
        watch_clicks();
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{ watch_clicks(); });
    }
}
@end

static void install_deck_order_hooks_once(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Method order_m = class_getInstanceMethod(NSWindow.class, @selector(orderWindow:relativeTo:));
        if (order_m) {
            void (*orig_order)(id, SEL, NSWindowOrderingMode, NSInteger) =
                (void (*)(id, SEL, NSWindowOrderingMode, NSInteger))method_getImplementation(order_m);
            method_setImplementation(order_m, imp_implementationWithBlock(^(id self, NSWindowOrderingMode place, NSInteger other) {
                orig_order(self, @selector(orderWindow:relativeTo:), place, other);
                if (self == g_deck) watch_clicks();
            }));
        }
        Method front_m = class_getInstanceMethod(NSWindow.class, @selector(orderFrontRegardless));
        if (front_m) {
            void (*orig_front)(id, SEL) = (void (*)(id, SEL))method_getImplementation(front_m);
            method_setImplementation(front_m, imp_implementationWithBlock(^(id self) {
                orig_front(self, @selector(orderFrontRegardless));
                if (self == g_deck) watch_clicks();
            }));
        }
    });
}

// Follows whether `window` is on screen until it closes, in the place of the deck that was followed before.
static void follow_deck(NSWindow *window) {
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    NSWindow *before = g_deck;
    if (before) {
        RavineDeckDeallocGuard *old_guard = objc_getAssociatedObject(before, &kDeckGuardKey);
        if (old_guard) old_guard->_armed = false;
        objc_setAssociatedObject(before, &kDeckGuardKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [center removeObserver:shim() name:NSWindowWillCloseNotification object:before];
        [center removeObserver:shim() name:NSApplicationWillHideNotification object:NSApp];
    }
    g_deck = window;
    if (window) {
        install_deck_order_hooks_once();
        RavineDeckDeallocGuard *guard = [RavineDeckDeallocGuard new];
        guard->_armed = true;
        objc_setAssociatedObject(window, &kDeckGuardKey, guard, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [center addObserver:shim() selector:@selector(deckCloses:) name:NSWindowWillCloseNotification object:window];
        [center addObserver:shim() selector:@selector(appWillHide:) name:NSApplicationWillHideNotification object:NSApp];
    }
    watch_clicks();
}

uint32_t ravine_mac_configure_deck(uint64_t host) {
    @autoreleasepool {
        NSWindow *window = window_of(host);
        if (!window) return 0;
        if (g_closed_decks && [g_closed_decks containsObject:window]) {
            if (!window.visible) return 0;
            [g_closed_decks removeObject:window];
        }
        CALayer *layer = window.contentView.layer;
        layer.cornerRadius = 10;
        layer.cornerCurve = kCACornerCurveContinuous;
        layer.masksToBounds = YES;
        window.hasShadow = YES;
        window.level = NSPopUpMenuWindowLevel;
        window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces
            | NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorIgnoresCycle;
        NSWindow *item = g_status_click_window;
        if (!item || NSIsEmptyRect(item.frame) || !item.screen) item = g_status.button.window;
        if (item && !NSIsEmptyRect(item.frame) && item.screen) {
            NSRect screen = item.screen.visibleFrame;
            CGFloat x = MIN(NSMidX(item.frame) - NSWidth(window.frame) / 2, NSMaxX(screen) - NSWidth(window.frame) - 8);
            [window setFrameTopLeftPoint:NSMakePoint(MAX(x, NSMinX(screen) + 8), NSMinY(item.frame) - 4)];
        }
        [window invalidateShadow];
        follow_deck(window);
        return 1;
    }
}

// MARK: The clock, the keyboard, the app's folders and what it keeps

// Historical local UTC offset (seconds east of UTC) at a specific Unix epoch second, using POSIX
// `localtime_r` so timestamps across DST transitions format with their own historical offset rather
// than reusing today's offset.
int64_t ravine_mac_utc_offset_at(int64_t epoch_s);
uint64_t ravine_mac_format_local_time(int64_t ns, uint32_t with_millis, uint8_t *out, size_t cap);

int64_t ravine_mac_utc_offset_at(int64_t epoch_s) {
    time_t secs = (time_t)epoch_s;
    struct tm broken;
    if (!localtime_r(&secs, &broken)) return 0;
    return (int64_t)broken.tm_gmtoff;
}

uint64_t ravine_mac_format_local_time(int64_t ns, uint32_t with_millis, uint8_t *out, size_t cap) {
    const int64_t NS_PER_SEC = 1000000000LL;
    int64_t secs = ns / NS_PER_SEC;
    int64_t rem = ns % NS_PER_SEC;
    if (rem < 0) { rem += NS_PER_SEC; secs -= 1; }
    time_t t = (time_t)secs;
    struct tm broken;
    if (!localtime_r(&t, &broken)) return 0;
    char buf[16];
    int len = 0;
    if (with_millis) {
        int ms = (int)(rem / 1000000LL);
        len = snprintf(buf, sizeof buf, "%02d:%02d:%02d.%03d", broken.tm_hour, broken.tm_min, broken.tm_sec, ms);
    } else {
        len = snprintf(buf, sizeof buf, "%02d:%02d:%02d", broken.tm_hour, broken.tm_min, broken.tm_sec);
    }
    if (len <= 0 || !out || (size_t)len > cap) return 0;
    memcpy(out, buf, (size_t)len);
    return (uint64_t)len;
}

int64_t ravine_mac_clock(int64_t *utc_offset_s) {
    int64_t now_ns = (int64_t)clock_gettime_nsec_np(CLOCK_REALTIME);
    if (utc_offset_s) {
        const int64_t NS_PER_SEC = 1000000000LL;
        int64_t secs = now_ns / NS_PER_SEC;
        if (now_ns < 0 && (now_ns % NS_PER_SEC) != 0) secs -= 1;
        *utc_offset_s = ravine_mac_utc_offset_at(secs);
    }
    return now_ns;
}

uint32_t ravine_mac_key_char(uint32_t code) {
    @autoreleasepool {
        if (code > 0xFFFFu) return 0;
        CGEventRef press = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)code, true);
        if (!press) return 0;
        CGEventSetFlags(press, 0);
        UniChar typed[4];
        UniCharCount count = 0;
        CGEventKeyboardGetUnicodeString(press, 4, &count, typed);
        CFRelease(press);
        return count == 1 ? typed[0] : 0;
    }
}

static NSString *home(void) {
    NSString *named = NSProcessInfo.processInfo.environment[@"HOME"];
    return named.length > 0 ? named : NSHomeDirectory();
}

uint64_t ravine_mac_folder(uint32_t which, uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSString *data = NSProcessInfo.processInfo.environment[@"RAVINE_DATA"], *path = nil;
        if (which == RAVINE_MAC_FOLDER_DATA) path = data.length > 0 ? data : [home() stringByAppendingPathComponent:@"Library/Application Support/Ravine"];
        if (which == RAVINE_MAC_FOLDER_RESOURCES) path = NSBundle.mainBundle.resourcePath;
        if (which == RAVINE_MAC_FOLDER_PROGRAMS) path = NSBundle.mainBundle.executablePath.stringByDeletingLastPathComponent;
        return rv_put(path, out, cap);
    }
}

static NSString *const QUIT_KEY = @"ravine.quitBehavior";
static NSArray<NSString *> *quit_names(void) { return @[@"ask", @"keep_running", @"stop_computers"]; }

uint32_t ravine_mac_quit_choice(void) {
    @autoreleasepool {
        NSUInteger kept = [quit_names() indexOfObject:[NSUserDefaults.standardUserDefaults stringForKey:QUIT_KEY] ?: @""];
        return kept == NSNotFound ? 0 : (uint32_t)kept;
    }
}

void ravine_mac_keep_quit_choice(uint32_t choice) {
    @autoreleasepool {
        if (choice < quit_names().count) [NSUserDefaults.standardUserDefaults setObject:quit_names()[choice] forKey:QUIT_KEY];
    }
}

static NSString *const HISTORY_HEIGHT_KEY = @"ravine.overview.historyHeight";
static NSString *const HISTORY_AUTO_KEY = @"ravine.overview.historyAuto";

float ravine_mac_history_height(float fallback) {
    @autoreleasepool {
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        // Match OverviewView.swift: an absent or non-false ravine.overview.historyAuto means automatic sizing.
        id auto_val = [defaults objectForKey:HISTORY_AUTO_KEY];
        if (![auto_val isKindOfClass:NSNumber.class] || ((NSNumber *)auto_val).boolValue) return fallback;
        id value = [defaults objectForKey:HISTORY_HEIGHT_KEY];
        if (![value isKindOfClass:NSNumber.class]) return fallback;
        if (CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) return fallback;
        double h = ((NSNumber *)value).doubleValue;
        if (!isfinite(h) || h <= 0.0 || h > (double)FLT_MAX) return fallback;
        float f = (float)h;
        return isfinite(f) && f > 0.0f ? f : fallback;
    }
}

void ravine_mac_set_history_height(float h) {
    @autoreleasepool {
        if (!isfinite(h) || h <= 0.0f) return;
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        [defaults setDouble:(double)h forKey:HISTORY_HEIGHT_KEY];
        [defaults setBool:NO forKey:HISTORY_AUTO_KEY];
    }
}

// MARK: The engine

@interface RavineEngineChild : NSObject {
@public
    pid_t _pid;
    bool _reaped;
    dispatch_source_t _source;
}
@end

@implementation RavineEngineChild
@end

static os_unfair_lock g_engine_lock = OS_UNFAIR_LOCK_INIT;
static RavineEngineChild *g_launched_engine;

// Must be called with g_engine_lock held. Returns true when box is reaped (or invalid), false if still alive.
// Moves any dispatch source to cancel into *cancel_out so the caller cancels after unlocking.
static bool reap_engine_child_locked(RavineEngineChild *box, dispatch_source_t *cancel_out) {
    *cancel_out = nil;
    if (!box || box->_reaped || box->_pid <= 0) return true;
    pid_t rc;
    do { rc = waitpid(box->_pid, NULL, WNOHANG); } while (rc < 0 && errno == EINTR);
    if (rc == 0) return false;
    if (rc > 0 || (rc < 0 && errno == ECHILD)) {
        box->_reaped = true;
        if (g_launched_engine == box) g_launched_engine = nil;
        *cancel_out = box->_source;
        box->_source = nil;
        return true;
    }
    return false;
}

uint32_t ravine_mac_start_engine(const uint8_t *data_dir, size_t data_dir_len) {
    @autoreleasepool {
        dispatch_source_t stale_src = nil;
        os_unfair_lock_lock(&g_engine_lock);
        bool already_running = g_launched_engine != nil && !reap_engine_child_locked(g_launched_engine, &stale_src);
        os_unfair_lock_unlock(&g_engine_lock);
        if (stale_src) dispatch_source_cancel(stale_src);
        if (already_running) return 0;

        NSString *data = rv_text(data_dir, data_dir_len);
        bool is_free = false;
        RavineStatus asked = ravine_launcher_lock_free((RavineStr){ .ptr = (const char *)data_dir, .len = data_dir_len }, &is_free);
        ravine_buf_free(&asked.message);
        if (asked.code != 0 || !is_free) return 0;

        NSMutableDictionary *environment = [NSProcessInfo.processInfo.environment mutableCopy];
        environment[@"HOME"] = home();
        NSString *log = [home() stringByAppendingPathComponent:@"Library/Logs/Ravine/engine.log"];
        NSString *programs = NSBundle.mainBundle.executablePath.stringByDeletingLastPathComponent;
        NSData *config NS_VALID_UNTIL_END_OF_SCOPE = rv_json(@{
            @"data_dir": data, @"executable_dir": programs ?: NSNull.null, @"environment": environment, @"keychain_in_memory": @NO, @"log_path": log,
        });
        RavineBuf out = { 0 };
        NSDictionary *plan = rv_answer(ravine_launcher_resolve(rv_str(config), &out), &out)[@"plan"];
        if (![plan isKindOfClass:NSDictionary.class]) return 0;
        id plan_exe = plan[@"executable"];
        id plan_args = plan[@"arguments"];
        if (![plan_exe isKindOfClass:NSString.class] || ![plan_args isKindOfClass:NSArray.class]) return 0;

        NSData *command NS_VALID_UNTIL_END_OF_SCOPE = rv_json(@{ @"executable": plan_exe, @"arguments": plan_args });
        if (!command) return 0;
        id plan_log = plan[@"log_path"];
        NSData *errors NS_VALID_UNTIL_END_OF_SCOPE = [plan_log isKindOfClass:NSString.class] ? [(NSString *)plan_log dataUsingEncoding:NSUTF8StringEncoding] : nil;
        NSData *given NS_VALID_UNTIL_END_OF_SCOPE = rv_json(environment);
        int32_t pid = 0;
        RavineStatus started = ravine_launcher_spawn(
            rv_str(command), errors ? rv_str(errors) : (RavineStr){ .ptr = NULL, .len = 0 }, rv_str(given), &pid);
        ravine_buf_free(&started.message);
        if (started.code != 0 || pid <= 0) return 0;

        // It is this process's child for as long as both run, and one that ended is waited for.
        // Wrapped in RavineEngineChild under g_engine_lock so waitpid runs once and stop never signals a reused PID.
        dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
        dispatch_source_t ended = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)pid, DISPATCH_PROC_EXIT, queue);
        if (ended) {
            RavineEngineChild *box = [RavineEngineChild new];
            box->_pid = (pid_t)pid;
            box->_reaped = false;
            box->_source = ended;
            os_unfair_lock_lock(&g_engine_lock);
            g_launched_engine = box;
            os_unfair_lock_unlock(&g_engine_lock);

            void (^reap)(void) = ^{
                dispatch_source_t src = nil;
                os_unfair_lock_lock(&g_engine_lock);
                reap_engine_child_locked(box, &src);
                os_unfair_lock_unlock(&g_engine_lock);
                if (src) dispatch_source_cancel(src);
            };
            dispatch_source_set_event_handler(ended, reap);
            dispatch_resume(ended);
            // Reap immediately in case the child exited before the kqueue filter attached.
            dispatch_async(queue, reap);
        } else {
            // Fallback without kqueue source: do not expose g_launched_engine so blocking waitpid never races kill().
            dispatch_async(queue, ^{
                while (waitpid((pid_t)pid, NULL, 0) < 0 && errno == EINTR) {}
            });
        }
        return 1;
    }
}

void ravine_mac_engine_answered(void) {
    @autoreleasepool {
        os_unfair_lock_lock(&g_engine_lock);
        g_launched_engine = nil;
        os_unfair_lock_unlock(&g_engine_lock);
    }
}

uint32_t ravine_mac_stop_unconnected_engine(void) {
    @autoreleasepool {
        bool sent = false;
        dispatch_source_t src = nil;
        os_unfair_lock_lock(&g_engine_lock);
        RavineEngineChild *box = g_launched_engine;
        g_launched_engine = nil;
        if (box && !reap_engine_child_locked(box, &src)) {
            // Still holding g_engine_lock so the reaper cannot concurrently reap and release this PID.
            sent = (kill(box->_pid, SIGTERM) == 0);
        }
        os_unfair_lock_unlock(&g_engine_lock);
        if (src) dispatch_source_cancel(src);
        return sent ? 1u : 0u;
    }
}

// MARK: Recipes

enum {
    RECIPE_ERROR_CAP = 4096,
    // Policy, for the owner to tune. `ravine` allows up to 30 minutes for a local commit check (`recipe.zig`) plus
    // 80 minutes for each of the two steps of a setup on a server (`build_ms` in engine/src/command/calls.zig):
    // 200 minutes is 10 minutes past all three, so that only a hung run is stopped here.
    RECIPE_TIMEOUT_MS = (30 + 2 * 80 + 10) * 60 * 1000,
    // How long `ravine` and what it started have to end once asked to, before they are killed: a build has a helper of
    // its own to end first.
    RECIPE_STOP_MS = 10 * 1000,
    // How long its output is still read once it has ended, when a program it started has it open.
    RECIPE_DRAIN_MS = 250,
};
static bool g_recipe_running;
static bool g_recipe_stop_requested;
static int g_recipe_wake_fd = -1;
static uint8_t g_recipe_error[RECIPE_ERROR_CAP];
static size_t g_recipe_error_len;

static size_t trim_utf8_tail(const uint8_t *buf, size_t len) {
    if (len == 0) return 0;
    size_t i = len - 1;
    while (i > 0 && (buf[i] & 0xC0) == 0x80 && len - i < 4) i--;
    uint8_t lead = buf[i];
    size_t want = (lead & 0x80) == 0 ? 1 : (lead & 0xE0) == 0xC0 ? 2 : (lead & 0xF0) == 0xE0 ? 3 : (lead & 0xF8) == 0xF0 ? 4 : 0;
    return (want == 0 || len - i < want) ? i : len;
}

static bool is_ascii_space(uint8_t c) { return c == ' ' || c == '\t' || c == '\r' || c == '\n'; }

// How many bytes the UTF-8 character at `p` has, of the `left` there are: 0 when it is none.
static size_t utf8_char(const uint8_t *p, size_t left) {
    uint8_t lead = p[0];
    if (lead < 0x80) return 1;
    size_t want = lead >= 0xC2 && lead <= 0xDF ? 2 : lead >= 0xE0 && lead <= 0xEF ? 3 : lead >= 0xF0 && lead <= 0xF4 ? 4 : 0;
    if (want == 0 || want > left) return 0;
    for (size_t i = 1; i < want; i++) if ((p[i] & 0xC0) != 0x80) return 0;
    // One written longer than it need be, half of a surrogate pair, and one past the last there is.
    if ((lead == 0xE0 && p[1] < 0xA0) || (lead == 0xED && p[1] > 0x9F) || (lead == 0xF0 && p[1] < 0x90) || (lead == 0xF4 && p[1] > 0x8F)) return 0;
    return want;
}

// The last RECIPE_ERROR_CAP bytes of what a run printed: why it failed is at the end.
typedef struct { uint8_t bytes[RECIPE_ERROR_CAP]; size_t len; } Tail;

// `len` is RECIPE_ERROR_CAP at most.
static void tail_add(Tail *tail, const uint8_t *bytes, size_t len) {
    size_t room = sizeof tail->bytes - len, kept = tail->len < room ? tail->len : room;
    memmove(tail->bytes, tail->bytes + tail->len - kept, kept);
    memcpy(tail->bytes + kept, bytes, len);
    tail->len = kept + len;
}

// The last `most` bytes of `tail` as text, with no space around it: a character cut at either end is left out, and `?` is
// each other byte that is none.
static NSData *tail_text(Tail *tail, size_t most) {
    size_t end = trim_utf8_tail(tail->bytes, tail->len), start = end > most ? end - most : 0;
    while (start < end && (is_ascii_space(tail->bytes[start]) || (tail->bytes[start] & 0xC0) == 0x80)) start++;
    while (end > start && is_ascii_space(tail->bytes[end - 1])) end--;
    for (size_t at = start; at < end;) {
        size_t len = utf8_char(tail->bytes + at, end - at);
        if (len == 0) tail->bytes[at] = '?';
        at += len ?: 1;
    }
    return [NSData dataWithBytes:tail->bytes + start length:end - start];
}

// Time that passes while the Mac is awake: a recipe is not out of time for a lid that was shut.
static uint64_t awake_ms(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000; }

// How long a recipe may take: RAVINE_RECIPE_TIMEOUT_MS when it is a number from 1 to INT_MAX.
static int recipe_limit_ms(void) {
    NSString *given = NSProcessInfo.processInfo.environment[@"RAVINE_RECIPE_TIMEOUT_MS"];
    NSScanner *scanner = given ? [NSScanner scannerWithString:given] : nil;
    int limit = 0;
    return [scanner scanInt:&limit] && scanner.atEnd && limit > 0 ? limit : RECIPE_TIMEOUT_MS;
}

// What is said of a recipe that was stopped after `limit_ms`: that, and the end of what it printed, RECIPE_ERROR_CAP bytes
// at most.
static NSData *timed_out_text(int limit_ms, Tail *tail) {
    enum { MINUTE_MS = 60 * 1000, SECOND_MS = 1000 };
    NSString *limit = nil;
    if (limit_ms % MINUTE_MS == 0) {
        int minutes = limit_ms / MINUTE_MS;
        limit = minutes == 1 ? @"1 minute" : [NSString stringWithFormat:@"%d minutes", minutes];
    } else if (limit_ms % SECOND_MS == 0) {
        int seconds = limit_ms / SECOND_MS;
        limit = seconds == 1 ? @"1 second" : [NSString stringWithFormat:@"%d seconds", seconds];
    } else {
        int whole = limit_ms / SECOND_MS, frac = limit_ms % SECOND_MS;
        char frac_buf[4];
        snprintf(frac_buf, sizeof frac_buf, "%03d", frac);
        size_t flen = 3;
        while (flen > 1 && frac_buf[flen - 1] == '0') frac_buf[--flen] = '\0';
        limit = [NSString stringWithFormat:@"%d.%s seconds", whole, frac_buf];
    }
    NSString *stopped = [NSString stringWithFormat:@"ravine had not finished after %@, and was stopped.", limit];
    NSMutableData *text = [[stopped stringByAppendingString:@" It last said:\n"] dataUsingEncoding:NSUTF8StringEncoding].mutableCopy;
    NSData *said = tail_text(tail, RECIPE_ERROR_CAP - text.length);
    if (said.length == 0) return [stopped dataUsingEncoding:NSUTF8StringEncoding];
    [text appendData:said];
    return text;
}

typedef enum { RECIPE_ENDED, RECIPE_TIMED_OUT, RECIPE_STOPPED, RECIPE_NOT_STARTED } RecipeEnd;

enum { RECIPE_POLL_SLICE_MS = 25 };

// Non-destructive check whether child `pid` has exited, keeping it as a zombie (WNOWAIT) so its
// PID/PGID cannot be reused while the process group is still being swept.
static bool has_exited_info(pid_t pid, siginfo_t *out_info, bool *out_lost) {
    siginfo_t info = { 0 };
    int rc = waitid(P_PID, (id_t)pid, &info, WEXITED | WNOHANG | WNOWAIT);
    if (out_info) *out_info = info;
    if (out_lost) *out_lost = (rc < 0 && errno == ECHILD);
    return rc == 0 ? (info.si_pid == pid) : (errno == ECHILD);
}

static bool recipe_stop_pending(void) {
    os_unfair_lock_lock(&g_lock);
    bool stop = g_recipe_stop_requested;
    os_unfair_lock_unlock(&g_lock);
    return stop;
}

static void close_fd_if_open(int *fd) {
    if (fd && *fd >= 0) {
        close(*fd);
        *fd = -1;
    }
}

static bool make_pipe_cloexec(int fds[2]) {
    fds[0] = -1;
    fds[1] = -1;
    if (pipe(fds) != 0) {
        fds[0] = -1;
        fds[1] = -1;
        return false;
    }
    if (fcntl(fds[0], F_SETFD, FD_CLOEXEC) != 0 || fcntl(fds[1], F_SETFD, FD_CLOEXEC) != 0) {
        close_fd_if_open(&fds[0]);
        close_fd_if_open(&fds[1]);
        return false;
    }
    return true;
}

static void set_nonblocking_nosigpipe(int fd, bool nosigpipe) {
    int flags = fcntl(fd, F_GETFL);
    if (flags >= 0) (void)fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    if (nosigpipe) (void)fcntl(fd, F_SETNOSIGPIPE, 1);
}

// Runs `exe` with `argv` via posix_spawn in its own process group (pgid == child pid) until it ends,
// is asked to stop by ravine_mac_stop_recipe, or `limit_ms` passes and the full process group is stopped.
// Holds the leader unwaited-for (waitid WNOWAIT) throughout the -pid signal sweep so PID reuse can never
// target an unrelated process group, reaping with waitpid(pid, &wstatus, 0) only at the very end.
static RecipeEnd run_bounded(const char *exe, char *const argv[], int limit_ms, Tail *tail, int *out_wstatus) {
    int out_pipe[2] = { -1, -1 };
    int stop_pipe[2] = { -1, -1 };
    *out_wstatus = 0;

    if (!make_pipe_cloexec(out_pipe) || !make_pipe_cloexec(stop_pipe)) {
        close_fd_if_open(&out_pipe[0]);
        close_fd_if_open(&out_pipe[1]);
        close_fd_if_open(&stop_pipe[0]);
        close_fd_if_open(&stop_pipe[1]);
        return RECIPE_NOT_STARTED;
    }
    if (recipe_stop_pending()) {
        close_fd_if_open(&out_pipe[0]);
        close_fd_if_open(&out_pipe[1]);
        close_fd_if_open(&stop_pipe[0]);
        close_fd_if_open(&stop_pipe[1]);
        return RECIPE_STOPPED;
    }

    set_nonblocking_nosigpipe(out_pipe[0], false);
    set_nonblocking_nosigpipe(stop_pipe[0], false);
    set_nonblocking_nosigpipe(stop_pipe[1], true);

    posix_spawnattr_t attr;
    posix_spawn_file_actions_t actions;
    if (posix_spawnattr_init(&attr) != 0) {
        close_fd_if_open(&out_pipe[0]);
        close_fd_if_open(&out_pipe[1]);
        close_fd_if_open(&stop_pipe[0]);
        close_fd_if_open(&stop_pipe[1]);
        return RECIPE_NOT_STARTED;
    }
    if (posix_spawn_file_actions_init(&actions) != 0) {
        posix_spawnattr_destroy(&attr);
        close_fd_if_open(&out_pipe[0]);
        close_fd_if_open(&out_pipe[1]);
        close_fd_if_open(&stop_pipe[0]);
        close_fd_if_open(&stop_pipe[1]);
        return RECIPE_NOT_STARTED;
    }

    sigset_t empty_mask, def_sigs;
    sigemptyset(&empty_mask);
    sigemptyset(&def_sigs);
    sigaddset(&def_sigs, SIGUSR1);
    sigaddset(&def_sigs, SIGPIPE);
    sigaddset(&def_sigs, SIGTERM);
    sigaddset(&def_sigs, SIGINT);

    bool cfg_ok = posix_spawnattr_setflags(&attr,
                      (short)(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)) == 0
               && posix_spawnattr_setpgroup(&attr, 0) == 0
               && posix_spawnattr_setsigmask(&attr, &empty_mask) == 0
               && posix_spawnattr_setsigdefault(&attr, &def_sigs) == 0
               && posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0
               && posix_spawn_file_actions_adddup2(&actions, out_pipe[1], STDOUT_FILENO) == 0
               && posix_spawn_file_actions_adddup2(&actions, out_pipe[1], STDERR_FILENO) == 0;

    pid_t pid = -1;
    int spawn_rc = cfg_ok ? posix_spawn(&pid, exe, &actions, &attr, argv, environ) : EINVAL;
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attr);
    close_fd_if_open(&out_pipe[1]);

    if (spawn_rc != 0 || pid <= 0) {
        close_fd_if_open(&out_pipe[0]);
        close_fd_if_open(&stop_pipe[0]);
        close_fd_if_open(&stop_pipe[1]);
        return RECIPE_NOT_STARTED;
    }

    int stop_ms = limit_ms < RECIPE_STOP_MS ? limit_ms : RECIPE_STOP_MS;
    uint64_t deadline = awake_ms() + (uint64_t)limit_ms, kill_at = 0;
    enum { RUNNING, ASKED_TO_END, KILLED } stage = RUNNING;
    bool has_ended = false, ended_before_stop = false, leader_exit_zero = false;
    bool is_ending = false, stopped_by_app = false, timed_out = false, child_lost = false;

    // Watch child exit via libdispatch's shared kqueue (0 extra FDs, does NOT reap pid).
    // Writes '\1' to stop_pipe[1] so poll() wakes immediately on exit without polling slices.
    int stop_w_fd = stop_pipe[1];
    dispatch_semaphore_t proc_cancelled = dispatch_semaphore_create(0);
    dispatch_source_t proc_src = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)pid, DISPATCH_PROC_EXIT,
        dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
    if (proc_src) {
        dispatch_source_set_event_handler(proc_src, ^{
            while (write(stop_w_fd, "\1", 1) < 0 && errno == EINTR) {}
        });
        dispatch_source_set_cancel_handler(proc_src, ^{
            dispatch_semaphore_signal(proc_cancelled);
        });
        dispatch_resume(proc_src);
    }

    os_unfair_lock_lock(&g_lock);
    g_recipe_wake_fd = stop_pipe[1];
    bool early_stop = g_recipe_stop_requested;
    os_unfair_lock_unlock(&g_lock);
    if (early_stop) {
        uint64_t now = awake_ms();
        stopped_by_app = true;
        stage = ASKED_TO_END;
        kill_at = now + (uint64_t)stop_ms;
        deadline = kill_at;
        (void)kill(-pid, SIGTERM);
    }

    // Check once before polling in case child exited before DISPATCH_PROC_EXIT attached.
    {
        siginfo_t si = { 0 };
        if (has_exited_info(pid, &si, &child_lost)) {
            has_ended = true;
            leader_exit_zero = !child_lost && si.si_code == CLD_EXITED && si.si_status == 0;
            if (stage == RUNNING) {
                ended_before_stop = true;
                deadline = awake_ms() + RECIPE_DRAIN_MS;
            }
        }
    }

    while (!has_ended || (out_pipe[0] >= 0 && stage == RUNNING)) {
        if (!has_ended && !proc_src) {
            siginfo_t si = { 0 };
            if (has_exited_info(pid, &si, &child_lost)) {
                has_ended = true;
                leader_exit_zero = !child_lost && si.si_code == CLD_EXITED && si.si_status == 0;
                if (stage == RUNNING) {
                    ended_before_stop = true;
                    deadline = awake_ms() + RECIPE_DRAIN_MS;
                }
                if (out_pipe[0] < 0 || stage != RUNNING) break;
            }
        }

        uint64_t now = awake_ms();
        if (stage == RUNNING && recipe_stop_pending()) {
            stopped_by_app = true;
            stage = ASKED_TO_END;
            kill_at = now + (uint64_t)stop_ms;
            deadline = kill_at;
            (void)kill(-pid, SIGTERM);
            continue;
        }
        if (now >= deadline) {
            if (has_ended || stage == KILLED) break;
            // One that ends as its time runs out is not stopped: its output closes a moment before its exit.
            if (stage == RUNNING && !is_ending) {
                siginfo_t si = { 0 };
                bool is_gone = has_exited_info(pid, &si, &child_lost);
                if (is_gone) {
                    has_ended = true;
                    leader_exit_zero = !child_lost && si.si_code == CLD_EXITED && si.si_status == 0;
                    ended_before_stop = true;
                    deadline = now + RECIPE_DRAIN_MS;
                    is_ending = true;
                    continue;
                }
                is_ending = out_pipe[0] < 0;
                deadline = now + RECIPE_DRAIN_MS;
                if (is_ending) continue;
            }
            if (stage == RUNNING) {
                timed_out = true;
                (void)kill(-pid, SIGTERM);
                kill_at = now + (uint64_t)stop_ms;
                stage = ASKED_TO_END;
                deadline = kill_at;
            } else {
                (void)kill(-pid, SIGKILL);
                kill_at = now;
                stage = KILLED;
                deadline = now + (uint64_t)stop_ms;
            }
            continue;
        }

        uint64_t left = deadline - now;
        int wait_ms = left > (uint64_t)INT_MAX ? INT_MAX : (int)left;
        if (!proc_src && wait_ms > RECIPE_POLL_SLICE_MS) wait_ms = RECIPE_POLL_SLICE_MS;
        if (wait_ms < 1) wait_ms = 1;

        struct pollfd on[2];
        nfds_t nfds = 0;
        int out_idx = -1;
        int stop_idx = (int)nfds;
        on[nfds++] = (struct pollfd){ .fd = stop_pipe[0], .events = POLLIN, .revents = 0 };
        if (out_pipe[0] >= 0) {
            out_idx = (int)nfds;
            on[nfds++] = (struct pollfd){ .fd = out_pipe[0], .events = POLLIN, .revents = 0 };
        }
        if (poll(on, nfds, wait_ms) <= 0) continue;

        if (out_idx >= 0 && on[out_idx].revents != 0) {
            uint8_t chunk[RECIPE_ERROR_CAP];
            ssize_t n = read(out_pipe[0], chunk, sizeof chunk);
            if (n > 0) tail_add(tail, chunk, (size_t)n);
            else if (n == 0 || (n < 0 && errno != EINTR && errno != EAGAIN)) close_fd_if_open(&out_pipe[0]);
        }
        if (on[stop_idx].revents != 0) {
            uint8_t woke[16];
            ssize_t n = read(stop_pipe[0], woke, sizeof woke);
            if (n > 0) {
                for (ssize_t i = 0; i < n; i++) {
                    if (woke[i] == 1 && !has_ended) {
                        siginfo_t si = { 0 };
                        if (has_exited_info(pid, &si, &child_lost)) {
                            has_ended = true;
                            leader_exit_zero = !child_lost && si.si_code == CLD_EXITED && si.si_status == 0;
                            if (stage == RUNNING) {
                                ended_before_stop = true;
                                deadline = awake_ms() + RECIPE_DRAIN_MS;
                            }
                        }
                    }
                }
            }
        }
    }

    // Drain any buffered final output flushed right before exit or SIGTERM.
    if (out_pipe[0] >= 0) {
        for (int tries = 0; tries < 64; tries++) {
            uint8_t chunk[RECIPE_ERROR_CAP];
            ssize_t n = read(out_pipe[0], chunk, sizeof chunk);
            if (n > 0) tail_add(tail, chunk, (size_t)n);
            else if (n < 0 && errno == EINTR) continue;
            else break;
        }
    }
    close_fd_if_open(&out_pipe[0]);

    os_unfair_lock_lock(&g_lock);
    if (g_recipe_wake_fd == stop_pipe[1]) g_recipe_wake_fd = -1;
    bool stop_was_asked = g_recipe_stop_requested;
    os_unfair_lock_unlock(&g_lock);
    if (proc_src) {
        dispatch_source_cancel(proc_src);
        dispatch_semaphore_wait(proc_cancelled, DISPATCH_TIME_FOREVER);
    }
    close_fd_if_open(&stop_pipe[0]);
    close_fd_if_open(&stop_pipe[1]);

    if (!has_ended) {
        siginfo_t si = { 0 };
        if (has_exited_info(pid, &si, &child_lost)) {
            has_ended = true;
            leader_exit_zero = !child_lost && si.si_code == CLD_EXITED && si.si_status == 0;
            if (stage == RUNNING) ended_before_stop = true;
        }
    }
    bool natural_exit_zero = ended_before_stop && leader_exit_zero;
    // If a stop arrived in the same poll batch as leader exit and the recipe did not naturally exit 0, still sweep the group.
    if (stage == RUNNING && stop_was_asked && !natural_exit_zero) {
        stopped_by_app = true;
        stage = ASKED_TO_END;
        kill_at = awake_ms() + (uint64_t)stop_ms;
    }

    int wstatus = 0;
    if (stage == RUNNING) {
        if (!child_lost) {
            while (waitpid(pid, &wstatus, 0) < 0 && errno == EINTR) {}
        }
        *out_wstatus = wstatus;
        return RECIPE_ENDED;
    }

    // Leader is still unwaited-for (running or zombie), pinning PGID == pid against PID reuse.
    // Re-signal the group once before the grace loop so a child forked concurrently with the first SIGTERM
    // does not sit through the entire stop grace; then repeat SIGKILL briefly for fork-racing survivors.
    if (!child_lost) {
        (void)kill(-pid, SIGTERM);
        uint64_t kill_end = 0;
        for (;;) {
            if (!has_ended && has_exited_info(pid, NULL, &child_lost)) {
                has_ended = true;
                if (child_lost) break;
            }
            // On macOS (XNU), kill(-pid, 0) returns 0 while any live member remains in group `pid`,
            // and returns -1 (EPERM/ESRCH) once only the unreaped zombie leader remains.
            if (has_ended && kill(-pid, 0) != 0) break;

            uint64_t now = awake_ms();
            if (now >= kill_at) {
                (void)kill(-pid, SIGKILL);
                if (!has_ended && has_exited_info(pid, NULL, &child_lost)) {
                    has_ended = true;
                    if (child_lost) break;
                }
                if (has_ended && kill(-pid, 0) != 0) break;
                if (kill_end == 0) kill_end = now + RECIPE_DRAIN_MS;
                else if (now >= kill_end) break;
            }
            usleep(20 * 1000);
        }
        if (!has_ended && !child_lost) {
            (void)kill(-pid, SIGKILL);
            (void)kill(pid, SIGKILL);
        }
        if (!child_lost) {
            while (waitpid(pid, &wstatus, 0) < 0 && errno == EINTR) {}
        }
    }
    *out_wstatus = wstatus;
    if (natural_exit_zero) return RECIPE_ENDED;
    if (timed_out) return RECIPE_TIMED_OUT;
    return stopped_by_app ? RECIPE_STOPPED : RECIPE_TIMED_OUT;
}

uint32_t ravine_mac_run_recipe(
    const uint8_t *ravine_path, size_t ravine_path_len,
    const uint8_t *data_dir, size_t data_dir_len,
    const uint8_t *recipe, size_t recipe_len,
    const uint8_t *server, size_t server_len,
    const uint8_t *name, size_t name_len,
    const uint8_t *mode, size_t mode_len) {
    @autoreleasepool {
        NSString *override = NSProcessInfo.processInfo.environment[@"RAVINE_CLI_BIN"];
        NSString *exe = override.length > 0 ? override : rv_text(ravine_path, ravine_path_len);
        NSString *data = rv_text(data_dir, data_dir_len);
        NSString *recipe_s = rv_text(recipe, recipe_len);
        NSString *server_s = rv_text(server, server_len);
        NSString *name_s = rv_text(name, name_len);
        NSString *mode_s = rv_text(mode, mode_len);
        if (exe.length == 0 || data.length == 0 || recipe_s.length == 0 || name_s.length == 0 || mode_s.length == 0) {
            return 0;
        }

        os_unfair_lock_lock(&g_lock);
        if (g_recipe_running) {
            os_unfair_lock_unlock(&g_lock);
            return 0;
        }
        g_recipe_running = true;
        g_recipe_stop_requested = false;
        g_recipe_wake_fd = -1;
        g_recipe_error_len = 0;
        os_unfair_lock_unlock(&g_lock);

        NSMutableArray<NSString *> *args = [NSMutableArray arrayWithObjects:
            exe, @"computers", @"setup", @"--recipe", recipe_s, @"--data", data, nil];
        if (server_s.length > 0) {
            [args addObject:@"--host"];
            [args addObject:server_s];
        }
        [args addObject:@"--"];
        [args addObject:name_s];
        [args addObject:mode_s];

        int limit_ms = recipe_limit_ms();
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                char *argv[13];
                size_t argc = 0;
                for (NSString *a in args) {
                    if (argc < 12) argv[argc++] = (char *)a.UTF8String;
                }
                argv[argc] = NULL;

                Tail tail = { .len = 0 };
                int wstatus = 0;
                RecipeEnd end = run_bounded(exe.UTF8String, argv, limit_ms, &tail, &wstatus);
                bool ok = end == RECIPE_ENDED && WIFEXITED(wstatus) && WEXITSTATUS(wstatus) == 0;

                NSData *why NS_VALID_UNTIL_END_OF_SCOPE = nil;
                if (!ok) {
                    NSString *text = nil;
                    if (end == RECIPE_TIMED_OUT) {
                        why = timed_out_text(limit_ms, &tail);
                    } else if (end == RECIPE_STOPPED) {
                        text = @"The recipe was stopped.";
                    } else if (end == RECIPE_NOT_STARTED) {
                        text = @"The ravine command could not be started.";
                    } else {
                        why = tail_text(&tail, RECIPE_ERROR_CAP);
                        if (why.length == 0) {
                            int code = WIFEXITED(wstatus) ? WEXITSTATUS(wstatus)
                                     : WIFSIGNALED(wstatus) ? (128 + WTERMSIG(wstatus))
                                     : 1;
                            text = [NSString stringWithFormat:@"ravine exited with %d", code];
                        }
                    }
                    if (text) why = [text dataUsingEncoding:NSUTF8StringEncoding];
                }
                size_t why_len = why.length <= RECIPE_ERROR_CAP ? why.length : trim_utf8_tail(why.bytes, RECIPE_ERROR_CAP);

                os_unfair_lock_lock(&g_lock);
                if (why_len > 0) memcpy(g_recipe_error, why.bytes, why_len);
                g_recipe_error_len = why_len;
                g_recipe_wake_fd = -1;
                g_recipe_stop_requested = false;
                g_recipe_running = false;
                push_locked(RAVINE_MAC_RECIPE_DONE, ok ? 1 : 0);
                os_unfair_lock_unlock(&g_lock);
            }
        });
        return 1;
    }
}

uint32_t ravine_mac_recipe_is_running(void) {
    os_unfair_lock_lock(&g_lock);
    bool running = g_recipe_running;
    os_unfair_lock_unlock(&g_lock);
    return running ? 1u : 0u;
}

void ravine_mac_stop_recipe(void) {
    @autoreleasepool {
        os_unfair_lock_lock(&g_lock);
        if (g_recipe_running && !g_recipe_stop_requested) {
            g_recipe_stop_requested = true;
            if (g_recipe_wake_fd >= 0) {
                while (write(g_recipe_wake_fd, "\2", 1) < 0 && errno == EINTR) {}
            }
        }
        os_unfair_lock_unlock(&g_lock);
    }
}

uint64_t ravine_mac_recipe_error(uint8_t *out, size_t cap) {
    @autoreleasepool {
        os_unfair_lock_lock(&g_lock);
        size_t len = g_recipe_error_len;
        bool fits = out && len > 0 && len <= cap;
        if (fits) memcpy(out, g_recipe_error, len);
        os_unfair_lock_unlock(&g_lock);
        return fits ? (uint64_t)len : 0;
    }
}

// MARK: Stateless libravine_client wrappers

static uint64_t rv_copy_buf(const RavineBuf *buf, uint8_t *out, size_t cap) {
    if (!out || !buf->ptr || buf->len == 0 || buf->len > cap) return 0;
    memcpy(out, buf->ptr, buf->len);
    return (uint64_t)buf->len;
}

uint64_t ravine_mac_text_check(uint32_t kind, const uint8_t *text, size_t len, uint8_t *out, size_t cap) {
    if (kind > (uint32_t)INT32_MAX || (!text && len > 0) || (!out && cap > 0)) return UINT64_MAX;
    RavineStatus st = ravine_text_check((int32_t)kind, (RavineStr){ .ptr = (const char *)text, .len = len });
    uint64_t result = 0;
    if (st.code == RAVINE_OK) {
        result = 0;
    } else if (st.code == (int32_t)RAVINE_INVALID_INPUT) {
        if (st.message.ptr && st.message.len > 0) {
            if (out && st.message.len <= cap) memcpy(out, st.message.ptr, st.message.len);
            result = (uint64_t)st.message.len;
        } else {
            result = UINT64_MAX;
        }
    } else {
        result = UINT64_MAX;
    }
    ravine_buf_free(&st.message);
    return result;
}

uint64_t ravine_mac_hosts_infer_name(const uint8_t *target, size_t len, uint8_t *out, size_t cap) {
    if ((!target && len > 0) || !out || cap == 0) return 0;
    RavineBuf name = { 0 };
    RavineStatus st = ravine_hosts_infer_name((RavineStr){ .ptr = (const char *)target, .len = len }, &name);
    uint64_t written = st.code == RAVINE_OK ? rv_copy_buf(&name, out, cap) : 0;
    ravine_buf_free(&name);
    ravine_buf_free(&st.message);
    return written;
}

uint64_t ravine_mac_version_info(uint8_t *out, size_t cap) {
    if (!out || cap == 0) return 0;
    RavineBuf info = { 0 };
    RavineStatus st = ravine_version_info(&info);
    uint64_t written = st.code == RAVINE_OK ? rv_copy_buf(&info, out, cap) : 0;
    ravine_buf_free(&info);
    ravine_buf_free(&st.message);
    return written;
}

uint64_t ravine_mac_extension_files_check(
    const uint8_t *manifest_path, size_t path_len,
    const uint8_t *manifest_json, size_t json_len,
    uint8_t *out, size_t cap) {
    if ((!manifest_path && path_len > 0) || (!manifest_json && json_len > 0) || (!out && cap > 0)) {
        return UINT64_MAX;
    }
    RavineStatus st = ravine_extension_files_check(
        (RavineStr){ .ptr = (const char *)manifest_path, .len = path_len },
        (RavineStr){ .ptr = (const char *)manifest_json, .len = json_len });
    uint64_t result = 0;
    if (st.code == RAVINE_OK) {
        result = 0;
    } else if (st.code == (int32_t)RAVINE_INVALID_INPUT) {
        if (st.message.ptr && st.message.len > 0) {
            if (out && st.message.len <= cap) memcpy(out, st.message.ptr, st.message.len);
            result = (uint64_t)st.message.len;
        } else {
            result = UINT64_MAX;
        }
    } else {
        result = UINT64_MAX;
    }
    ravine_buf_free(&st.message);
    return result;
}

uint64_t ravine_mac_extension_refusal_about(
    const uint8_t *manifest_path, size_t path_len,
    const uint8_t *manifest_json, size_t json_len,
    const uint8_t *reason, size_t reason_len,
    const uint8_t *field, size_t field_len,
    uint8_t *out, size_t cap) {
    if ((!manifest_path && path_len > 0) || (!manifest_json && json_len > 0)
        || (!reason && reason_len > 0) || (!field && field_len > 0)
        || !out || cap == 0) return 0;
    RavineBuf about = { 0 };
    RavineStatus st = ravine_extension_refusal_about(
        (RavineStr){ .ptr = (const char *)manifest_path, .len = path_len },
        (RavineStr){ .ptr = (const char *)manifest_json, .len = json_len },
        (RavineStr){ .ptr = (const char *)reason, .len = reason_len },
        (RavineStr){ .ptr = (const char *)field, .len = field_len },
        &about);
    uint64_t written = st.code == RAVINE_OK ? rv_copy_buf(&about, out, cap) : 0;
    ravine_buf_free(&about);
    ravine_buf_free(&st.message);
    return written;
}
