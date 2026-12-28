// The one pane where long text can be selected, searched and read by VoiceOver: raw JSON, the files of an
// extension, a receipt, a log.
#if !__has_feature(objc_arc)
#error "ui-blood/mac requires -fobjc-arc"
#endif
#include "ravine_mac.h"
#include <stdlib.h>

enum { JSON_HIGHLIGHT_MAX = 16384 };

// Always copy plain text so copying syntax-highlighted dark-mode JSON never pastes pale RTF text.
@interface RavineTextView : NSTextView
@end

@implementation RavineTextView
- (NSArray<NSPasteboardType> *)writablePasteboardTypes {
    return @[NSPasteboardTypeString];
}

// AppKit's default NSTextView writeSelectionToPasteboard:type: expects NSStringPboardType when only
// NSPasteboardTypeString is declared, leaving the pasteboard empty unless we write the UTF-8 string explicitly.
- (BOOL)writeSelectionToPasteboard:(NSPasteboard *)pboard type:(NSPasteboardType)type {
    if (![type isEqualToString:NSPasteboardTypeString]) return NO;
    NSString *full = self.string;
    NSMutableString *copied = [NSMutableString new];
    for (NSValue *val in self.selectedRanges) {
        NSRange range = val.rangeValue;
        if (range.length == 0 || NSMaxRange(range) > full.length) continue;
        if (copied.length > 0) [copied appendString:@"\n"];
        [copied appendString:[full substringWithRange:range]];
    }
    if (copied.length == 0) return NO;
    return [pboard setString:copied forType:NSPasteboardTypeString];
}
@end

@interface RavineTextPane : NSScrollView <NSTextViewDelegate> {
@public
    uint32_t _style;
    bool _dark;
    bool _high_contrast;
    bool _highlighted;
    bool _has_content;
}
@end

@implementation RavineTextPane
- (NSTextView *)text { return self.documentView; }

- (BOOL)textView:(NSTextView *)view doCommandBySelector:(SEL)command {
    uint32_t key = rv_key(command);
    if (key == 0 || key == NSCarriageReturnCharacter) return NO;
    rv_resign(view.window);
    rv_push(RAVINE_MAC_PANE_KEY, key);
    return YES;
}
@end

static RavineTextPane *make_pane(void) {
    RavineTextPane *pane = [RavineTextPane new];
    RavineTextView *view = [RavineTextView textViewUsingTextLayoutManager:YES];
    pane.documentView = view;
    // The pane lies over what the window draws. Opaque, in the color of the well it fills (`e0`), it lets none of that
    // show through its text.
    pane.drawsBackground = view.drawsBackground = YES;
    pane.backgroundColor = view.backgroundColor = rv_color(0xeaebe8, 0x0b0c0e);
    pane.hasVerticalScroller = pane.hasHorizontalScroller = pane.autohidesScrollers = YES;
    view.editable = view.richText = NO;
    view.selectable = view.usesFindBar = view.incrementalSearchingEnabled = YES;
    view.textColor = rv_color(0x111318, 0xf3f5f8);
    view.textContainerInset = NSMakeSize(8, 8);
    view.maxSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
    view.verticallyResizable = YES;
    view.delegate = pane;
    view.accessibilityIdentifier = @"ravine.textPane";
    return pane;
}

// UTF-8 with the bytes that are none of it replaced: a log can be cut in the middle of a character.
static NSString *readable(const uint8_t *text, size_t len) {
    if (!text || len == 0) return @"";
    NSString *string = [[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding];
    if (string) return string;
    [NSString stringEncodingForData:[NSData dataWithBytes:text length:len] encodingOptions:@{
        NSStringEncodingDetectionSuggestedEncodingsKey: @[@(NSUTF8StringEncoding)],
        NSStringEncodingDetectionUseOnlySuggestedEncodingsKey: @YES,
        NSStringEncodingDetectionAllowLossyKey: @YES,
    } convertedString:&string usedLossyConversion:NULL];
    return string ?: @"";
}

static NSColor *srgb(uint32_t rgb) {
    return [NSColor colorWithSRGBRed:((rgb >> 16) & 255) / 255.0
                               green:((rgb >> 8) & 255) / 255.0
                                blue:(rgb & 255) / 255.0
                               alpha:1.0];
}

static bool is_json_letter(unichar u) {
    return (u >= 'A' && u <= 'Z') || (u >= 'a' && u <= 'z') || u == '_';
}

static bool is_json_digit(unichar u) { return u >= '0' && u <= '9'; }

static bool is_json_word(const unichar *u, NSUInteger start, NSUInteger end) {
    NSUInteger len = end - start;
    if (len == 4) {
        return (u[start] == 't' && u[start + 1] == 'r' && u[start + 2] == 'u' && u[start + 3] == 'e')
            || (u[start] == 'n' && u[start + 1] == 'u' && u[start + 2] == 'l' && u[start + 3] == 'l');
    }
    if (len == 5) {
        return u[start] == 'f' && u[start + 1] == 'a' && u[start + 2] == 'l' && u[start + 3] == 's' && u[start + 4] == 'e';
    }
    return false;
}

// Colors recorded JSON using Ravine's light/dark syntax palette (app/Sources/RavineAppUI/DesignSystem/Palette.swift):
//   punctuation / base (ink2):  light 0x525965 (HC 0x3F4654), dark 0xA1A8B5 (HC 0xB4BBC8)
//   key (synFn / jsonName):     light 0x1A46C4, dark 0x93C5FD
//   string (synStr / jsonStr):  light 0x15603A, dark 0x86EFAC
//   number (synNum / jsonNum):  light 0x9A3412, dark 0xFDBA74
//   bool/null (synKw / word):   light 0x9D174D, dark 0xF9A8D4
static NSAttributedString *highlight_json(NSString *string, NSFont *font, bool dark, bool high_contrast) {
    uint32_t punct_rgb = high_contrast ? (dark ? 0xB4BBC8 : 0x3F4654) : (dark ? 0xA1A8B5 : 0x525965);
    NSColor *c_punct = srgb(punct_rgb);
    NSMutableAttributedString *out = [[NSMutableAttributedString alloc]
        initWithString:string
            attributes:@{ NSFontAttributeName: font, NSForegroundColorAttributeName: c_punct }];
    NSUInteger n = string.length;
    if (n == 0) return out;

    unichar *units = (unichar *)malloc(n * sizeof(unichar));
    if (!units) return out;
    [string getCharacters:units range:NSMakeRange(0, n)];

    NSColor *c_key = srgb(dark ? 0x93C5FD : 0x1A46C4);
    NSColor *c_str = srgb(dark ? 0x86EFAC : 0x15603A);
    NSColor *c_num = srgb(dark ? 0xFDBA74 : 0x9A3412);
    NSColor *c_word = srgb(dark ? 0xF9A8D4 : 0x9D174D);

    [out beginEditing];
    for (NSUInteger i = 0; i < n;) {
        unichar u = units[i];
        NSUInteger end = i + 1;
        if (u == '"') {
            while (end < n && units[end] != '"') {
                end += (units[end] == '\\' && end + 1 < n) ? 2 : 1;
            }
            if (end < n) end++;
            NSUInteger after = end;
            while (after < n && (units[after] == ' ' || units[after] == '\t' || units[after] == '\r' || units[after] == '\n')) {
                after++;
            }
            NSColor *col = (after < n && units[after] == ':') ? c_key : c_str;
            [out addAttribute:NSForegroundColorAttributeName value:col range:NSMakeRange(i, end - i)];
        } else if (is_json_letter(u)) {
            while (end < n && (is_json_letter(units[end]) || is_json_digit(units[end]))) end++;
            if (is_json_word(units, i, end)) {
                [out addAttribute:NSForegroundColorAttributeName value:c_word range:NSMakeRange(i, end - i)];
            }
        } else if (is_json_digit(u) || (u == '-' && end < n && is_json_digit(units[end]))) {
            while (end < n && (is_json_digit(units[end]) || units[end] == '.' || units[end] == 'e'
                               || units[end] == 'E' || units[end] == '+' || units[end] == '-')) {
                end++;
            }
            [out addAttribute:NSForegroundColorAttributeName value:c_num range:NSMakeRange(i, end - i)];
        }
        i = end;
    }
    [out endEditing];
    free(units);
    return out;
}

void ravine_mac_text_pane_show_styled(
    uint64_t handle, float x, float y, float w, float h,
    const uint8_t *text, size_t len, uint32_t dark, uint32_t style) {
    @autoreleasepool {
        if (!blood_mac_nswindow(handle)) return;
        bool is_dark_mode = dark != 0;
        bool high_contrast = NSWorkspace.sharedWorkspace.accessibilityDisplayShouldIncreaseContrast;
        uint32_t norm_style = style <= RAVINE_MAC_PANE_JSON ? style : RAVINE_MAC_PANE_WRAP;
        bool mono = (norm_style == RAVINE_MAC_PANE_MONO || norm_style == RAVINE_MAC_PANE_JSON);
        bool highlight = (norm_style == RAVINE_MAC_PANE_JSON && text && len > 0 && len <= JSON_HIGHLIGHT_MAX);

        RavineTextPane *pane = rv_overlay(handle, RavineTextPane.class) ?: make_pane();
        NSTextView *view = pane.text;
        rv_place(handle, pane, NSMakeRect(x, y, w, h), is_dark_mode, NSViewMaxYMargin);
        NSFont *font = mono ? rv_font(@"IBMPlexMono-Regular", 12) : rv_font(@"IBMPlexSans-Regular", 13);
        view.horizontallyResizable = mono;
        view.textContainer.widthTracksTextView = !mono;
        view.textContainer.size = NSMakeSize(mono ? CGFLOAT_MAX : pane.contentSize.width, CGFLOAT_MAX);
        view.autoresizingMask = mono ? NSViewNotSizable : NSViewWidthSizable;
        // Lines that scrolled sideways left the view as wide as the longest of them.
        if (!mono) [view setFrameSize:NSMakeSize(pane.contentSize.width, NSHeight(view.frame))];

        NSString *string = readable(text, len);
        bool same_text = pane->_has_content && [string isEqualToString:view.string];
        if (same_text && pane->_style == norm_style && pane->_dark == is_dark_mode
            && pane->_high_contrast == high_contrast && pane->_highlighted == highlight) {
            return;
        }
        NSRange kept_sel = same_text ? view.selectedRange : NSMakeRange(0, 0);
        if (!same_text) view.frame = (NSRect){ .size = pane.contentSize };

        pane->_style = norm_style;
        pane->_dark = is_dark_mode;
        pane->_high_contrast = high_contrast;
        pane->_highlighted = highlight;
        pane->_has_content = true;

        if (highlight) {
            view.richText = YES;
            view.font = font;
            [view.textStorage setAttributedString:highlight_json(string, font, is_dark_mode, high_contrast)];
        } else {
            view.richText = NO;
            NSColor *plain = rv_color(0x111318, 0xf3f5f8);
            view.font = font;
            view.textColor = plain;
            [view.textStorage setAttributedString:[[NSAttributedString alloc]
                initWithString:string attributes:@{ NSFontAttributeName: font, NSForegroundColorAttributeName: plain }]];
        }
        if (same_text) {
            NSUInteger total = view.string.length;
            if (kept_sel.location > total) kept_sel = NSMakeRange(total, 0);
            else if (kept_sel.location + kept_sel.length > total) kept_sel.length = total - kept_sel.location;
            view.selectedRange = kept_sel;
        } else {
            [view scrollPoint:NSZeroPoint];
        }
    }
}

void ravine_mac_text_pane_show(
    uint64_t host, float x, float y, float w, float h,
    const uint8_t *text, size_t text_len, bool mono, bool dark) {
    ravine_mac_text_pane_show_styled(
        host, x, y, w, h, text, text_len,
        dark ? 1u : 0u, mono ? RAVINE_MAC_PANE_MONO : RAVINE_MAC_PANE_WRAP);
}

void ravine_mac_text_pane_hide(uint64_t host) {
    @autoreleasepool {
        rv_remove(rv_overlay(host, RavineTextPane.class));
    }
}
