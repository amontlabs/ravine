// The field a secret is typed in. AppKit holds the text in the field and in its editor; both are
// overwritten and emptied as soon as the bytes are taken, whenever the field leaves the window, and when the
// window closes or the app hides.
#if !__has_feature(objc_arc)
#error "ui-blood/mac requires -fobjc-arc"
#endif
#define __STDC_WANT_LIB_EXT1__ 1
#include "ravine_mac.h"
#include <limits.h>
#include <stdatomic.h>
#include <string.h>

@interface RavineSecretField : NSSecureTextField
@end

// The field that has the keyboard, never followed: only whether there is one is asked, and from any thread.
static _Atomic(const void *) g_typed_in;

// Overwrites the characters of `text` where Core Foundation keeps them. A string short enough to be held
// in its own pointer has no place to overwrite, and goes with the pointer. A constant of the program is in
// memory that cannot be written: Core Foundation counts its owners as LONG_MAX >> 3 or more.
static void wipe_text(NSString *text) {
    if (![text isKindOfClass:NSString.class] || text.length == 0) return;
    CFStringRef string = (__bridge CFStringRef)text;
    if ((uint64_t)CFGetRetainCount(string) >= LONG_MAX >> 3) return;
    size_t length = text.length;
    void *wide = (void *)CFStringGetCharactersPtr(string);
    void *bytes = NULL;
    // Core Foundation gives the bytes only for an encoding they can be read in, and each has one a character.
    static const CFStringEncoding narrow[] = {kCFStringEncodingASCII, kCFStringEncodingMacRoman, kCFStringEncodingISOLatin1};
    for (size_t i = 0; !wide && !bytes && i < sizeof narrow / sizeof *narrow; i++) {
        bytes = (void *)CFStringGetCStringPtr(string, narrow[i]);
    }
    if (wide) memset_s(wide, length * sizeof(UniChar), 0, length * sizeof(UniChar));
    if (bytes) memset_s(bytes, length, 0, length);
}

// Overwrites the `length` characters an editor holds or has just let go of, and empties it. Emptied alone,
// it would keep them in its buffer.
static void wipe_editor(NSTextView *editor, NSUInteger length) {
    NSTextStorage *storage = editor.textStorage;
    [editor.undoManager removeAllActionsWithTarget:storage];
    [editor.undoManager removeAllActionsWithTarget:editor];
    NSString *blank = [@"" stringByPaddingToLength:length withString:@"\0" startingAtIndex:0];
    [storage.mutableString replaceCharactersInRange:NSMakeRange(0, storage.length) withString:blank];
    editor.string = @"";
}

@implementation RavineSecretField
- (NSTextView *)editor { return (NSTextView *)self.currentEditor; }

// Blood draws its glyphs without font smoothing, which thickens them: with it, the words that stand in this field
// would look brighter than those in the fields beside it, in the same color.
- (void)drawRect:(NSRect)dirty {
    CGContextSetAllowsFontSmoothing(NSGraphicsContext.currentContext.CGContext, false);
    [super drawRect:dirty];
}

// The cell keeps what was typed before the field last lost the keyboard, and asking the field for its
// text would copy the editor's into it: the cell goes first, and the field only once the editor is empty.
- (void)wipe {
    wipe_text([self.cell objectValue]);
    NSTextView *editor = self.editor;
    wipe_editor(editor, editor.textStorage.length);
    self.stringValue = @"";
}

- (void)letsKeyboardGo {
    const void *here = (__bridge const void *)self;
    atomic_compare_exchange_strong(&g_typed_in, &here, NULL);
}

- (void)stopWatching {
    for (NSNotificationName name in @[NSWindowWillCloseNotification, NSApplicationWillHideNotification]) {
        [NSNotificationCenter.defaultCenter removeObserver:self name:name object:nil];
    }
}

// A window that closes and an app that hides keep their views where they are, and tell them nothing.
- (void)viewWillMoveToWindow:(NSWindow *)window {
    [self letsKeyboardGo];
    [self stopWatching];
    if (window) {
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserver:self selector:@selector(goesAway:) name:NSWindowWillCloseNotification object:window];
        [center addObserver:self selector:@selector(goesAway:) name:NSApplicationWillHideNotification object:NSApp];
    } else {
        [self wipe];
    }
    [super viewWillMoveToWindow:window];
}

- (void)goesAway:(NSNotification *)note {
    (void)note;
    [self wipe];
}

- (void)dealloc {
    [self letsKeyboardGo];
    [self stopWatching];
}

- (void)viewDidHide {
    [super viewDidHide];
    [self wipe];
}

// The window's editor takes back its defaults each time it moves to another field.
- (void)harden {
    NSTextView *editor = self.editor;
    editor.allowsUndo = editor.richText = editor.importsGraphics = NO;
    editor.automaticQuoteSubstitutionEnabled = editor.automaticDashSubstitutionEnabled = NO;
    editor.automaticTextReplacementEnabled = editor.automaticSpellingCorrectionEnabled = NO;
    editor.automaticLinkDetectionEnabled = editor.automaticDataDetectionEnabled = NO;
    editor.automaticTextCompletionEnabled = editor.continuousSpellCheckingEnabled = editor.grammarCheckingEnabled = NO;
    editor.inlinePredictionType = NSTextInputTraitTypeNo;
    editor.writingToolsBehavior = NSWritingToolsBehaviorNone;
    editor.insertionPointColor = self.textColor;
}

- (BOOL)becomeFirstResponder {
    if (![super becomeFirstResponder]) return NO;
    atomic_store(&g_typed_in, (__bridge const void *)self);
    [self harden];
    rv_push(RAVINE_MAC_SECRET_FOCUS, 1);
    return YES;
}

- (void)textDidBeginEditing:(NSNotification *)note {
    [super textDidBeginEditing:note];
    [self harden];
}

// The cell has the text now, and the window keeps the editor for its next field.
- (void)textDidEndEditing:(NSNotification *)note {
    NSTextView *editor = note.object;
    NSUInteger length = editor.textStorage.length;
    [super textDidEndEditing:note];
    wipe_editor(editor, length);
    [self letsKeyboardGo];
    rv_push(RAVINE_MAC_SECRET_FOCUS, 0);
}

// Blood moves its focus when it reads the event. Until then a key typed after Tab must not land here.
- (BOOL)textView:(NSTextView *)editor doCommandBySelector:(SEL)command {
    uint32_t key = rv_key(command);
    if (key == 0) return NO;
    if (key == NSTabCharacter || key == NSBackTabCharacter) rv_resign(editor.window);
    rv_push(RAVINE_MAC_SECRET_KEY, key);
    return YES;
}

// Strips a single trailing line ending (`\n`, `\r`, or `\r\n`). Rejects multi-line text so neither
// paste nor programmatic/VoiceOver AX value writes can inject hidden newlines or spaces.
static NSString *sanitize_secret_value(NSString *value, BOOL *rejected, BOOL *created) {
    *rejected = NO;
    *created = NO;
    if (!value) return @"";
    NSUInteger at = [value rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location;
    if (at == NSNotFound) return value;
    NSString *line = [value substringToIndex:at];
    NSString *rest = [value substringFromIndex:at];
    if ([@[@"\n", @"\r", @"\r\n"] containsObject:rest]) {
        wipe_text(rest);
        *created = YES;
        return line;
    }
    wipe_text(line);
    wipe_text(rest);
    *rejected = YES;
    return nil;
}

// One newline at the end of what is pasted ends the copied line and is not part of the secret. Text of
// several lines is left out whole: AppKit would put spaces where nobody can see them.
- (BOOL)textView:(NSTextView *)editor shouldChangeTextInRange:(NSRange)range replacementString:(NSString *)text {
    if (!text) return YES;
    BOOL rejected = NO, created = NO;
    NSString *clean = sanitize_secret_value(text, &rejected, &created);
    if (!rejected && !created) return YES;
    if (rejected) {
        rv_push(RAVINE_MAC_SECRET_LINES, 0);
        NSBeep();
    } else {
        [editor insertText:clean replacementRange:range];
        wipe_text(clean);
    }
    return NO;
}

- (void)setStringValue:(NSString *)stringValue {
    BOOL rejected = NO, created = NO;
    NSString *clean = sanitize_secret_value(stringValue, &rejected, &created);
    (void)created;
    if (rejected) {
        rv_push(RAVINE_MAC_SECRET_LINES, 0);
        NSBeep();
        return;
    }
    // NSSecureTextFieldCell retains `clean` directly; `wipe` overwrites it when taken or hidden.
    [super setStringValue:clean];
}

- (void)setAccessibilityValue:(id)accessibilityValue {
    if ([accessibilityValue isKindOfClass:NSString.class]) {
        BOOL rejected = NO, created = NO;
        NSString *clean = sanitize_secret_value((NSString *)accessibilityValue, &rejected, &created);
        (void)created;
        if (rejected) {
            rv_push(RAVINE_MAC_SECRET_LINES, 0);
            NSBeep();
            return;
        }
        [super setStringValue:clean];
        return;
    }
    [super setAccessibilityValue:accessibilityValue];
}
@end

static RavineSecretField *field_of(uint64_t host) { return rv_overlay(host, RavineSecretField.class); }

bool rv_secret_field_is_mounted(void) { return rv_is_mounted(RavineSecretField.class); }

// The main thread also looks at who has the keyboard in each window, so that a field whose notice was missed is
// still found.
bool rv_secret_field_is_focused(void) {
    if (atomic_load(&g_typed_in)) return true;
    if (!NSThread.isMainThread) return false;
    for (NSWindow *window in NSApp.windows) {
        NSResponder *typing = window.firstResponder;
        NSView *view = [typing isKindOfClass:NSView.class] ? (NSView *)typing : nil;
        while (view && ![view isKindOfClass:RavineSecretField.class]) view = view.superview;
        if (view) return true;
    }
    return false;
}

// `ink3` of theme.blood, the ink of the words that stand in an empty field, as Increase Contrast has it.
static NSColor *faint_ink(void) {
    bool more = NSWorkspace.sharedWorkspace.accessibilityDisplayShouldIncreaseContrast;
    return more ? rv_color(0x3f4654, 0xb4bbc8) : rv_color(0x5c6472, 0x848c9b);
}

// What a text cell keeps free on each side of its text.
static const CGFloat CELL_MARGIN = 2;

// Where Blood puts the baseline of a field's text: the font's ascent and descent are centred in the box, and the
// baseline is on a whole pixel.
static CGFloat baseline_in(NSFont *font, CGFloat y, CGFloat h, CGFloat scale) {
    return round((y + (h + font.ascender + font.descender) / 2) * scale) / scale;
}

void ravine_mac_secret_show(uint64_t host, float x, float y, float w, float h, bool dark) {
    @autoreleasepool {
        RavineSecretField *field = field_of(host);
        if (!field) {
            field = [RavineSecretField new];
            field.bordered = field.bezeled = field.drawsBackground = field.allowsEditingTextAttributes = NO;
            field.automaticTextCompletionEnabled = NO;
            field.focusRingType = NSFocusRingTypeNone;
            field.font = rv_font(@"IBMPlexSans-Regular", 13);
            field.textColor = rv_color(0x111318, 0xf3f5f8);
            field.lineBreakMode = NSLineBreakByClipping;
            field.cell.usesSingleLineMode = field.cell.scrollable = YES;
            NSDictionary *faint = @{NSForegroundColorAttributeName: faint_ink(), NSFontAttributeName: field.font};
            field.placeholderAttributedString = [[NSAttributedString alloc] initWithString:@"Paste the value" attributes:faint];
            field.accessibilityLabel = @"Paste the value";
            field.accessibilityIdentifier = @"ravine.panel.secrets.valueField";
        }
        CGFloat line = field.intrinsicContentSize.height;
        CGFloat scale = MAX(((__bridge NSWindow *)blood_mac_nswindow(host)).backingScaleFactor, 1);
        CGFloat top = baseline_in(field.font, y, h, scale) - field.firstBaselineOffsetFromTop;
        rv_place(host, field, NSMakeRect(x - CELL_MARGIN, top, w + 2 * CELL_MARGIN, line), dark, NSViewMinYMargin);
    }
}

void ravine_mac_secret_focus(uint64_t host) {
    @autoreleasepool {
        RavineSecretField *field = field_of(host);
        if (!field.currentEditor) [field.window makeFirstResponder:field];
    }
}

void ravine_mac_secret_resign(uint64_t host) {
    @autoreleasepool {
        rv_resign((__bridge NSWindow *)blood_mac_nswindow(host));
    }
}

void ravine_mac_secret_hide(uint64_t host) {
    @autoreleasepool {
        RavineSecretField *field = field_of(host);
        [field wipe];
        rv_remove(field);
    }
}

uint32_t ravine_mac_secret_take(uint64_t host, uint8_t *out, size_t cap, uint64_t *out_len) {
    @autoreleasepool {
        RavineSecretField *field = field_of(host);
        // Asking the field for its text would make a copy that nothing overwrites.
        id kept = [field.cell objectValue];
        NSString *text = field.editor.textStorage.mutableString ?: ([kept isKindOfClass:NSString.class] ? kept : nil);
        NSRange left = NSMakeRange(0, text.length);
        NSUInteger used = 0;
        bool whole = out && cap > 0 && text.length > 0
            && [text getBytes:out maxLength:cap usedLength:&used encoding:NSUTF8StringEncoding options:0 range:left remainingRange:&left]
            && left.length == 0;
        [field wipe];
        if (!whole && out) memset_s(out, cap, 0, cap);
        if (out_len) *out_len = whole ? used : 0;
        return whole;
    }
}
