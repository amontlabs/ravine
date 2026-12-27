// The one pane where long text can be selected, searched and read by VoiceOver: raw JSON, the files of an
// extension, a receipt, a log.
#if !__has_feature(objc_arc)
#error "ui-blood/mac requires -fobjc-arc"
#endif
#include "ravine_mac.h"

@interface RavineTextPane : NSScrollView <NSTextViewDelegate>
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
    NSTextView *view = [NSTextView textViewUsingTextLayoutManager:YES];
    pane.documentView = view;
    pane.drawsBackground = view.drawsBackground = NO;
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

void ravine_mac_text_pane_show(
    uint64_t host, float x, float y, float w, float h,
    const uint8_t *text, size_t text_len, bool mono, bool dark) {
    @autoreleasepool {
        if (!blood_mac_nswindow(host)) return;
        RavineTextPane *pane = rv_overlay(host, RavineTextPane.class) ?: make_pane();
        NSTextView *view = pane.text;
        rv_place(host, pane, NSMakeRect(x, y, w, h), dark, NSViewHeightSizable);
        view.font = mono ? rv_font(@"IBMPlexMono-Regular", 12) : rv_font(@"IBMPlexSans-Regular", 13);
        view.horizontallyResizable = mono;
        view.textContainer.widthTracksTextView = !mono;
        view.textContainer.size = NSMakeSize(mono ? CGFLOAT_MAX : pane.contentSize.width, CGFLOAT_MAX);
        view.autoresizingMask = mono ? NSViewNotSizable : NSViewWidthSizable;
        // Lines that scrolled sideways left the view as wide as the longest of them.
        if (!mono) [view setFrameSize:NSMakeSize(pane.contentSize.width, NSHeight(view.frame))];
        // The same text keeps its selection and its place.
        NSString *string = readable(text, text_len);
        if ([string isEqualToString:view.string]) return;
        // TextKit lays out what is in sight, so nothing in a view that has no size yet.
        view.frame = (NSRect){.size = pane.contentSize};
        view.string = string;
        [view scrollPoint:NSZeroPoint];
    }
}

void ravine_mac_text_pane_hide(uint64_t host) {
    @autoreleasepool {
        rv_remove(rv_overlay(host, RavineTextPane.class));
    }
}
