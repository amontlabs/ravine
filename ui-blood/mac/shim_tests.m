// The shim, judged on Blood's real Mac host and real Metal, with no window shown. From this folder, with
// BLOOD at pkg/ui of the Blood checkout:
//
//   xcrun clang -std=c23 -fobjc-arc -Wall -Wextra -Werror -I$BLOOD/mac shim_tests.m shell_shim.m text_pane.m \
//     $BLOOD/mac/{shell,metal,a11y}_mac.m -Wl,-framework,{Cocoa,Metal,QuartzCore,CoreText,ImageIO,Carbon} \
//     -Wl,-framework,{UniformTypeIdentifiers,CoreVideo,IOSurface,Network,WebKit} -o "$OUT/shim_tests"
//   "$OUT/shim_tests" ../../app/Sources/RavineAppUI/Resources/Fonts [materials.png [test_name]]
//
// It answers 0 when every check holds, and names each one that does not. secret_field.m and
// preview_window.m are included, so that what they keep to themselves can be checked. A whole run ends by
// emptying this program's preferences and removing its web data.
#define __STDC_WANT_LIB_EXT1__ 1
#include "secret_field.m"
#include "preview_window.m"
#include "ui_abi.h"
#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <math.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>

static int g_checks, g_failed;
#define CHECK(...) (g_checks++, (__VA_ARGS__) ? (void)0 : (g_failed++, (void)printf("  FAILED %s:%d: %s\n", __func__, __LINE__, #__VA_ARGS__)))

// A sanitizer reserves far more memory than can be searched.
enum { SANITIZED = __has_feature(address_sanitizer) };

static uint64_t g_host;
static NSWindow *window(void) { return (__bridge NSWindow *)blood_mac_nswindow(g_host); }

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

static void test_fonts(const char *dir) {
    uint32_t files = ravine_mac_register_fonts((const uint8_t *)dir, strlen(dir));
    CHECK(files >= 3 && ravine_mac_register_fonts((const uint8_t *)dir, strlen(dir)) == files);
    CHECK(ravine_mac_register_fonts(NULL, 0) == 0);
    // By family and weight, as Blood asks: never the Thin face a variable font has first.
    NSArray *faces = @[@"IBMPlexSans-Regular", @"IBMPlexSans-Medium", @"IBMPlexSans-SemiBold"];
    NSArray *weights = @[@(NSFontWeightRegular), @(NSFontWeightMedium), @(NSFontWeightSemibold)];
    for (NSUInteger i = 0; i < faces.count; i++) {
        NSDictionary *traits = @{NSFontWeightTrait: weights[i]};
        NSFontDescriptor *asked = [NSFontDescriptor fontDescriptorWithFontAttributes:@{NSFontFamilyAttribute: @"IBM Plex Sans", NSFontTraitsAttribute: traits}];
        CHECK([[NSFont fontWithDescriptor:asked size:13].fontName isEqualToString:faces[i]]);
    }
    CHECK([rv_font(@"IBMPlexMono-Regular", 12).familyName isEqualToString:@"IBM Plex Mono"]);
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
    CHECK(AT(35, 10.5) > AT(35, 25) + 60);                         // the light along the top of rv_raised
    CHECK(AT(35, 39) == AT(35, 25) && AT(10, 10) == 0);            // none at its bottom, and a round corner
    CHECK(AT(95, 11.5) < AT(95, 25) && AT(95, 10) != AT(95, 25));  // the shadow in rv_recess, and its ring
    int contours = 0;
    for (int y = 17 * 2; y < 50 * 2; y++) contours += px[y][155 * 2][1] > 120 && px[y - 1][155 * 2][1] <= 120;
    CHECK(contours == 8 && AT(155, 14) == 0);                      // the eight lines of rv_ridge, and nothing above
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
    CHECK(menu(@"Edit") == edit && [edit itemAtIndex:0].action == @selector(undo:) && edit.numberOfItems == edit_items + 4);
    NSMutableArray *titles = [NSMutableArray new];
    for (NSMenuItem *item in NSApp.mainMenu.itemArray) [titles addObject:item.submenu.title];
    [titles removeObjectAtIndex:0];
    CHECK([titles isEqual:@[@"File", @"Edit", @"View", @"Go", @"Window"]]);
    CHECK([menu(@"View") indexOfItemWithTitle:@"Enter Full Screen"] > 0);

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
    ravine_mac_set_menus(ids, 0, NULL, 0, RAVINE_MAC_CAN_RECONNECT | RAVINE_MAC_QUIT_STOPS);
    CHECK(menu(@"Go").numberOfItems == 5);
    CHECK(press(kVK_ANSI_R, kCGEventFlagMaskCommand) && next_is(RAVINE_MAC_RECONNECT, 0));
    NSMenu *app = [NSApp.mainMenu itemAtIndex:0].submenu;
    [app update];
    CHECK([app indexOfItemWithTitle:@"Quit and Keep Running"] == app.numberOfItems - 1);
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
}

static void test_window(void) {
    CHECK(ravine_mac_configure_main_window(g_host) == 1 && ravine_mac_configure_main_window(0) == 0);
    [window() layoutIfNeeded];
    NSView *close = [window() standardWindowButton:NSWindowCloseButton];
    CGFloat top = NSHeight(window().frame), center = NSMidY([close convertRect:close.bounds toView:nil]);
    CHECK(top - NSHeight(window().contentLayoutRect) == 40 && fabs(top - center - 20) <= 0.5);
    CHECK([window().frameAutosaveName isEqualToString:@"ravine.main"]);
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

static void test_secret(void) {
    ravine_mac_secret_show(g_host, 500, 60, 200, 28, true);
    RavineSecretField *field = field_of(g_host);
    NSRect frame = field.frame;
    NSView *root = window().contentView;
    CGFloat top = NSHeight(root.bounds) - NSMaxY(frame);
    CHECK(field.superview == root && top == 60 + round((28 - NSHeight(frame)) / 2) && NSMinX(frame) == 500 && NSWidth(frame) == 200);
    NSRect was = window().frame;
    [window() setFrame:NSInsetRect(was, -50, -30) display:NO];
    CHECK(NSMinX(field.frame) == 600 && NSHeight(root.bounds) - NSMaxY(field.frame) == top);
    [window() setFrame:was display:NO];

    drain();
    ravine_mac_secret_focus(g_host);
    CHECK(field.currentEditor && next_is(RAVINE_MAC_SECRET_FOCUS, 1));
    NSTextView *editor = (NSTextView *)field.currentEditor;
    CHECK(!editor.allowsUndo && !editor.richText && !editor.continuousSpellCheckingEnabled && !editor.automaticSpellingCorrectionEnabled);
    CHECK(!editor.automaticTextCompletionEnabled && !editor.automaticTextReplacementEnabled);

    uint8_t masked[40], out[64];
    size_t len = 0;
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

    ravine_mac_secret_hide(g_host);
    CHECK(!field_of(g_host) && field.stringValue.length == 0);
    ravine_mac_secret_hide(g_host);
    CHECK(ravine_mac_secret_take(g_host, out, sizeof out, &len) == 0);
}

static void draw(NSView *view) {
    [view cacheDisplayInRect:view.bounds toBitmapImageRep:[view bitmapImageRepForCachingDisplayInRect:view.bounds]];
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
    draw(pane);
    CHECK(NSWidth(view.frame) > 1000 && NSHeight(view.frame) > 4000);
    view.selectedRange = NSMakeRange(5, 7);
    ravine_mac_text_pane_show(g_host, 440, 120, 340, 380, text, log.length, true, true);
    CHECK(NSEqualRanges(view.selectedRange, NSMakeRange(5, 7)) && NSHeight(pane.frame) == 380);

    ravine_mac_text_pane_show(g_host, 440, 100, 340, 400, (const uint8_t *)"cut \xe2\x82", 6, false, false);
    CHECK(rv_overlay(g_host, kind) == pane && [view.string hasPrefix:@"cut "] && view.textContainer.widthTracksTextView);
    draw(pane);
    CHECK(NSWidth(view.frame) <= 340 && [view.font.familyName isEqualToString:@"IBM Plex Sans"]);
    drain();
    [window() makeFirstResponder:view];
    [view performTextFinderAction:[menu(@"Edit") itemWithTitle:@"Find…"]];
    CHECK(pane.findBarVisible);
    [window() makeFirstResponder:view];
    [view doCommandBySelector:@selector(cancelOperation:)];
    CHECK(next_is(RAVINE_MAC_PANE_KEY, 27) && window().firstResponder != view);
    [window() makeFirstResponder:view];
    ravine_mac_secret_resign(g_host);
    CHECK(window().firstResponder != view);
    ravine_mac_text_pane_hide(g_host);
    ravine_mac_text_pane_hide(g_host);
    CHECK(!rv_overlay(g_host, kind));
}

static void test_deck(void) {
    ravine_mac_set_status_item(3, true);
    CHECK(ravine_mac_configure_deck(g_host) == 1 && ravine_mac_configure_deck(0) == 0);
    CALayer *layer = window().contentView.layer;
    CHECK(layer.cornerRadius == 10 && layer.masksToBounds);
    layer.cornerRadius = 0;
    NSStatusItem *item = nil;
    for (NSWindow *it in NSApp.windows) if ([it.className isEqualToString:@"NSStatusBarWindow"]) item = [it valueForKey:@"statusItem"];
    NSStatusBarButton *button = item.button;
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
                            @"http://[::1]:49152/", @"ws://3000.c7.localhost:49152/", @"about:blank", @""]) {
        bool allowed = allows_main_frame([NSURL URLWithString:url], 7, ports);
        if (allowed) printf("  allowed %s\n", url.UTF8String);
        CHECK(!allowed);
    }
    for (NSString *url in @[@"https://cdn.example/x.js", @"HTTP://a/", @"about:blank", @"data:text/html,x", @"blob:http://a/1"]) CHECK(allows_subframe([NSURL URLWithString:url]));
    for (NSString *url in @[@"file:///etc/hosts", @"mailto:a@b.c", @"vscode://open", @"httpx://a", @""]) CHECK(!allows_subframe([NSURL URLWithString:url]));
}

// A preview proxy: it asks for the key, and answers every request it carries with a page that looks for a
// port of the Mac, then puts what it has of WebRTC in its title. `asked` gets what it was asked for.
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
                        NSString *page = [NSString stringWithFormat:
                            @"<img src='http://127.0.0.1:%u/x' onerror=\"document.title = 'rtc ' + typeof RTCPeerConnection\">", ntohs(at.sin_port)];
                        answer = [NSString stringWithFormat:@"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: %lu\r\n\r\n%@", page.length, page];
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

static uint32_t open_preview(uint64_t preview, uint16_t proxy, const char *key, const char *url) {
    const char *store = STORE.UTF8String;
    uint32_t ports[] = {3000u << 16 | 49152, 5173u << 16 | 49153};
    return ravine_mac_preview_open(preview, 7, (const uint8_t *)store, strlen(store), proxy, (const uint8_t *)key, strlen(key),
        ports, 2, (const uint8_t *)"api", 3, (const uint8_t *)url, strlen(url));
}

static void test_preview(void) {
    const char *key = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const char *url = "http://3000.c7.localhost:49152/";
    NSMutableArray *asked = [NSMutableArray new];
    uint16_t proxy = start_proxy(key, asked);
    CHECK(open_preview(1, proxy, "not a key", url) == 0);
    CHECK(open_preview(1, proxy, key, url) == 1);
    RavinePreview *first = find(1);
    CHECK(first->_notices.count == 0); // both ways around the proxy are off in this WebKit
    CHECK(!nw_proxy_config_get_failover_allowed(first->_web.configuration.websiteDataStore.proxyConfigurations[0]));
    CHECK(wait_for(^bool { return first->_web.title.length > 0; }) && [first->_web.title isEqualToString:@"rtc undefined"]);
    CHECK([[NSSet setWithArray:asked] isEqual:[NSSet setWithObjects:@"3000.c7.localhost:49152", @"/", nil]]); // not the port of the Mac
    CHECK(first->_shows && !first->_failure && [first->_window.title isEqualToString:@"api · Preview in Ravine"]);
    CHECK([first->_window.subtitle isEqualToString:@"3000.c7.localhost"]);

    // Another computer's address does not load, and the page that is there stays.
    CHECK(open_preview(1, proxy, key, "http://3000.c2.localhost:49152/") == 1 && find(1) == first);
    CHECK(wait_for(^bool { return first->_ready && !first->_web.loading; }));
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

    CHECK(open_preview(3, proxy, "", url) == 1 && find(3)->_notices.count == 1);
    ravine_mac_preview_close_all();
    CHECK(!find(3) && next_is(RAVINE_MAC_NONE, 0));
    CHECK([stores() containsObject:STORE]);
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

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc == 4 && !strcmp(argv[1], "--ask")) return ask(atoi(argv[2]), (AEEventID)strtoul(argv[3], NULL, 10));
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
        RUN(test_window());
        RUN(test_menus(edit, edit_items));
        RUN(test_wake(wake[0]));
        RUN(test_quit());
        RUN(test_secret());
        RUN(test_pane());
        RUN(test_deck());
        RUN(test_preview_policy());
        RUN(test_preview());
        RUN(test_preview_sweep());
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
