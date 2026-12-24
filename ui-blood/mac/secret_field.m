// The field a secret is typed in. AppKit holds the text in the field and in its editor; both are
// overwritten and emptied as soon as the bytes are taken, and whenever the field leaves the window.
#if !__has_feature(objc_arc)
#error "ui-blood/mac requires -fobjc-arc"
#endif
#define __STDC_WANT_LIB_EXT1__ 1
#include "ravine_mac.h"
#include <string.h>

@interface RavineSecretField : NSSecureTextField
@end

// Overwrites the characters of `text` where Core Foundation keeps them. A string short enough to be held
// in its own pointer has no place to overwrite, and goes with the pointer.
static void wipe_text(NSString *text) {
    CFStringRef string = (__bridge CFStringRef)text;
    size_t length = text.length;
    void *wide = (void *)CFStringGetCharactersPtr(string);
    void *bytes = wide ? NULL : (void *)CFStringGetCStringPtr(string, kCFStringEncodingASCII);
    if (wide) memset_s(wide, length * sizeof(UniChar), 0, length * sizeof(UniChar));
    if (bytes) memset_s(bytes, length, 0, length);
}

@implementation RavineSecretField
- (NSTextView *)editor { return (NSTextView *)self.currentEditor; }

// The cell keeps what was typed before the field last lost the keyboard, and asking the field for its
// text would copy the editor's into it: the cell goes first, and the field only once the editor is empty.
- (void)wipe {
    wipe_text([self.cell objectValue]);
    NSTextView *editor = self.editor;
    NSTextStorage *storage = editor.textStorage;
    [editor.undoManager removeAllActionsWithTarget:storage];
    [editor.undoManager removeAllActionsWithTarget:editor];
    NSString *blank = [@"" stringByPaddingToLength:storage.length withString:@"\0" startingAtIndex:0];
    [storage.mutableString replaceCharactersInRange:NSMakeRange(0, storage.length) withString:blank];
    editor.string = @"";
    self.stringValue = @"";
}

- (void)viewWillMoveToWindow:(NSWindow *)window {
    if (!window) [self wipe];
    [super viewWillMoveToWindow:window];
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
    [self harden];
    rv_push(RAVINE_MAC_SECRET_FOCUS, 1);
    return YES;
}

- (void)textDidBeginEditing:(NSNotification *)note {
    [super textDidBeginEditing:note];
    [self harden];
}

- (void)textDidEndEditing:(NSNotification *)note {
    [super textDidEndEditing:note];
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

// One newline at the end of what is pasted ends the copied line and is not part of the secret. Text of
// several lines is left out whole: AppKit would put spaces where nobody can see them.
- (BOOL)textView:(NSTextView *)editor shouldChangeTextInRange:(NSRange)range replacementString:(NSString *)text {
    NSUInteger at = [text rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location;
    if (!text || at == NSNotFound) return YES;
    NSString *line = [text substringToIndex:at], *rest = [text substringFromIndex:at];
    if ([@[@"\n", @"\r", @"\r\n"] containsObject:rest]) {
        [editor insertText:line replacementRange:range];
    } else {
        rv_push(RAVINE_MAC_SECRET_LINES, 0);
        NSBeep();
    }
    wipe_text(line);
    wipe_text(rest);
    return NO;
}
@end

static RavineSecretField *field_of(uint64_t host) { return rv_overlay(host, RavineSecretField.class); }

void ravine_mac_secret_show(uint64_t host, float x, float y, float w, float h, bool dark) {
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
        NSDictionary *faint = @{NSForegroundColorAttributeName: rv_color(0x616976, 0x848c9b), NSFontAttributeName: field.font};
        field.placeholderAttributedString = [[NSAttributedString alloc] initWithString:@"Paste the value" attributes:faint];
        field.accessibilityLabel = @"Paste the value";
        field.accessibilityIdentifier = @"ravine.panel.secrets.valueField";
    }
    CGFloat line = field.intrinsicContentSize.height;
    rv_place(host, field, NSMakeRect(x, y + round((h - line) / 2), w, line), dark, NSViewMinYMargin);
}

void ravine_mac_secret_focus(uint64_t host) {
    RavineSecretField *field = field_of(host);
    if (!field.currentEditor) [field.window makeFirstResponder:field];
}

void ravine_mac_secret_resign(uint64_t host) { rv_resign((__bridge NSWindow *)blood_mac_nswindow(host)); }

void ravine_mac_secret_hide(uint64_t host) {
    RavineSecretField *field = field_of(host);
    [field wipe];
    rv_remove(field);
}

uint32_t ravine_mac_secret_take(uint64_t host, uint8_t *out, size_t cap, size_t *out_len) {
    RavineSecretField *field = field_of(host);
    NSString *text = field.editor.textStorage.mutableString ?: field.stringValue;
    NSRange left = NSMakeRange(0, text.length);
    NSUInteger used = 0;
    bool whole = out && cap > 0 && text.length > 0
        && [text getBytes:out maxLength:cap usedLength:&used encoding:NSUTF8StringEncoding options:0 range:left remainingRange:&left]
        && left.length == 0;
    [field wipe];
    if (!whole && out) memset_s(out, cap, 0, cap);
    *out_len = whole ? used : 0;
    return whole;
}
