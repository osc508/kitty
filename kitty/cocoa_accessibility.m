/*
 * cocoa_accessibility.m
 * Copyright (C) 2026 Kovid Goyal <kovid at kovidgoyal.net>
 *
 * Distributed under terms of the GPL3 license.
 */

// Presents the interfaces that programs describe using OSC 508, see
// semantic_tree.py, to VoiceOver and other assistive technology. Trees arrive
// from there already validated. Every kitty window that is visible and has a
// tree contributes one child to the view of its OS window.
// What is in a tree must never be logged.

#include "state.h"
#include "screen.h"
#include "cocoa_window.h"
#include <Accessibility/Accessibility.h>
#include <Carbon/Carbon.h>
#include <Cocoa/Cocoa.h>

@class SemanticTree;

typedef enum { LIVE_OFF, LIVE_POLITE, LIVE_ASSERTIVE } Liveness;

// One control in the interface of a program. It stays the same object for as
// long as the program keeps the node, so that assistive technology does not
// lose its place.
@interface SemanticElement : NSAccessibilityElement <AXCustomContentProvider> {
  @public
    SemanticTree *tree; // not retained, nil once the node is gone
    NSDictionary *node;
    unsigned parent_id;
}
- (instancetype)initWithTree:(SemanticTree *)t node:(NSDictionary *)n;
- (NSArray<SemanticElement *> *)rowElements;
- (bool)hasNamedRows;
@end

@interface SemanticTree : NSObject {
  @public
    id_type window_id;
    NSDictionary *data;
    NSMutableDictionary<NSNumber *, SemanticElement *> *elements;
    NSSet<NSNumber *> *shown; // all that the root leads to
    // What the user was last told about the nodes they are at
    NSDictionary<NSNumber *, NSDictionary *> *known_texts;
    NSString *last_item; // what the last item that had the focus says
    // When a new name was last said, and when the next one will be, if not zero
    CFTimeInterval renamed_at, rename_due;
    // When the text of the field that has the focus last changed, and when its
    // current item last became another one
    CFTimeInterval typed_at, suggested_at;
    bool waits_for_pause; // whether that item waits for the user to stop typing
    // The suggestion that was said last, and when VoiceOver may be done with it
    NSString *suggestion;
    CFTimeInterval suggestion_until;
    // The cell that has the focus, or had it last: the ids of its table and of
    // itself, its row and column, and the text of their headers
    NSDictionary *cell_place;
    // What to say about it besides what is in it, and how often that changed
    NSString *new_headers;
    unsigned header_moves;
    // How often the focus has moved, and what live regions said as it did, until
    // VoiceOver has begun on the focused element
    unsigned focus_moves;
    NSMutableDictionary<NSNumber *, NSString *> *held;
    // What else waits to be said: what the focused control did, the message about
    // what is wrong with it, and what the program asked for
    NSArray<NSString *> *opening;
    NSString *problem;
    // What the focused control says now that VoiceOver does not say by itself. Only the
    // latest counts, such as the last of the lines that a held key scrolls by.
    NSString *answer;
    NSArray<NSDictionary *> *requests;
    unsigned plans; // how often it was decided when to say them, only the latest counts
    bool joins_suggestion; // whether they go along with the suggestion that waits for a pause
    // VoiceOver is about to say something, which an announcement would cut off, or
    // which would cut off the announcement. After a focus move that goes for
    // alerts too.
    CFTimeInterval quiet_until;
    bool quiet_holds_alerts;
    NSMutableArray<NSNumber *> *live_at; // when live regions were announced in the last second
    // When something was last announced, or VoiceOver was given something to say
    // about the state of the focused element
    CFTimeInterval spoke_at;
    CFTimeInterval arrived_at; // when the focus last moved
    // The text with the focus as VoiceOver was last told about it, if its caret
    // has moved on since
    SemanticElement *told_element;
    NSDictionary *told_node;
    CFTimeInterval caret_moved_at;
    unsigned caret_moves; // how often the caret has moved or the text has changed, only the latest counts
    // The element that VoiceOver's cursor got to last, not retained and nil once it is
    // gone, whether the program was asked to show it, and when
    SemanticElement *reached;
    bool scrolled_to_reached;
    CFTimeInterval reached_at;
    NSDictionary<NSNumber *, NSArray<NSNumber *> *> *known_places; // what placesOutOfView found in this tree
}
- (NSString *)newHeadersOf:(NSDictionary *)node;
- (void)cursorReached:(SemanticElement *)e;
- (void)scrollTo:(SemanticElement *)e;
@end

// How long a program has to scroll to what VoiceOver's cursor got to
static const CFTimeInterval scroll_time = 1;

// How long typing has to stop before a suggestion is said, or the echo of the
// next letter cuts it off
static const CFTimeInterval typing_pause = 0.25;
// Roughly how long a character takes to say. Nothing tells when VoiceOver is done.
static const CFTimeInterval time_per_character = 0.05;
// How long VoiceOver needs to begin on something. An announcement that comes
// before that cuts it off or is lost, and one that comes later waits its turn.
static const CFTimeInterval begin_time = 0.15;
// The least time between two new names after a key press
static const CFTimeInterval gap_after_key = 0.5;
// Moves of the caret that come closer together than this are one, and it is told
// once the caret has rested. Otherwise VoiceOver gets a line for each repeat of a
// key that is held down, and can't say any of them.
static const CFTimeInterval quick_move = 0.25, caret_rest = 0.15;
// How many announcements of live regions there can be in a second, the rest are put together
static const NSUInteger max_live_per_second = 4;

// kitty window id -> tree
static NSMutableDictionary<NSNumber *, SemanticTree *> *trees = nil;
// OS window id -> what was last reported about it
static NSMutableDictionary<NSNumber *, id> *reported_focus = nil;
static NSMutableDictionary<NSNumber *, NSArray *> *reported_roots = nil;
static bool was_queried = false, layout_check_pending = false;
// What VoiceOver makes of the last key that was pressed in kitty
static enum { KEY_OTHER, KEY_MOVES, KEY_EDITS } last_key = KEY_OTHER;

// Reading nodes {{{
static bool
flag(NSDictionary *node, NSString *key) {
    return [node[key] boolValue];
}

static bool
same(id a, id b) {
    return a == b || [a isEqual:b];
}

static bool
role_is(NSDictionary *node, NSString *role) {
    return [node[@"role"] isEqualToString:role];
}

static bool
is_text_field(NSDictionary *node) {
    return role_is(node, @"textbox") || role_is(node, @"searchbox") || (role_is(node, @"combobox") && (node[@"value"] || node[@"sel"]) && !flag(node, @"readonly"));
}

// Programs that show a text to read or edit, rather than a field, say where the caret is in it.
// VoiceOver's own words from one of its files, in the user's language, or nil. Nothing
// should depend on these files: without them, the words are in English.
static NSDictionary *
voiceover_words(NSString *table) {
    NSURL *url = [[NSBundle bundleWithPath:@"/System/Library/PrivateFrameworks/ScreenReader.framework"] URLForResource:table withExtension:@"loctable"];
    NSDictionary *languages = url ? [NSDictionary dictionaryWithContentsOfURL:url] : nil;
    NSArray *names = [languages.allKeys sortedArrayUsingSelector:@selector(compare:)];
    NSString *language = names ? [NSBundle preferredLocalizationsFromArray:names forPreferences:NSLocale.preferredLanguages].firstObject : nil;
    NSDictionary *found = language ? languages[language] : nil;
    return [found isKindOfClass:[NSDictionary class]] ? found : nil;
}

static NSString *
word_in(NSDictionary *words, NSString *key, NSString *english) {
    NSString *word = words[key];
    return [word isKindOfClass:[NSString class]] ? word : english;
}

// The words that VoiceOver itself uses for a state
static NSDictionary *
general_words(void) {
    static NSDictionary *words = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ words = [voiceover_words(@"SCRGeneral") retain]; });
    return words;
}

static NSString *
state_word(NSString *english) {
    return word_in(general_words(), english, english);
}

// VoiceOver says by itself that a row opens or closes, but nothing for a button, not
// even with the notification that it gets from browsers. In a text field with a list,
// this would talk over what the user types.
static NSString *
opening_word(NSDictionary *before, NSDictionary *now) {
    if (!before[@"expanded"] || !now[@"expanded"] || flag(before, @"expanded") == flag(now, @"expanded")) return nil;
    if (is_text_field(now) || role_is(now, @"treeitem") || role_is(now, @"row")) return nil;
    return state_word(flag(now, @"expanded") ? @"expanded" : @"collapsed");
}

// The words for what is invalid or busy in a node and wasn't in the one before, if
// there is one, or nil
static NSString *
problem_words(NSDictionary *before, NSDictionary *now) {
    static NSString *invalid = nil, *busy = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        invalid = [word_in(general_words(), @"invalidStatusGeneral", @"invalid data") retain];
        busy = [word_in(voiceover_words(@"SCRBusyIndicator"), @"busy", @"busy") retain];
    });
    NSMutableArray<NSString *> *words = [NSMutableArray array];
    if (flag(now, @"invalid") && !flag(before, @"invalid")) [words addObject:invalid];
    if (flag(now, @"busy") && !flag(before, @"busy")) [words addObject:busy];
    return words.count ? [words componentsJoinedByString:@", "] : nil;
}

// Whether a row is checked. VoiceOver says it for a checkbox, but does not read the
// value of a row.
static NSString *
checked_word(NSDictionary *node) {
    id checked = node[@"checked"];
    if (!checked || !(role_is(node, @"treeitem") || role_is(node, @"row"))) return nil;
    if ([checked isKindOfClass:[NSString class]]) return word_in(general_words(), @"mixedChecked", @"mixed");
    return state_word([checked boolValue] ? @"checked" : @"unchecked");
}

// Whether the parts that VoiceOver says by itself when they change are the same
static bool
has_same_state(NSDictionary *a, NSDictionary *b) {
    return same(a[@"checked"], b[@"checked"]) && same(a[@"pressed"], b[@"pressed"]) && same(a[@"expanded"], b[@"expanded"]) && same(a[@"selected"], b[@"selected"]);
}

static bool
has_caret(NSDictionary *node) {
    return is_text_field(node) || (node[@"sel"] && (role_is(node, @"document") || role_is(node, @"code") || role_is(node, @"log")));
}

static bool
has_rows(NSDictionary *node) {
    return role_is(node, @"listbox") || role_is(node, @"tree") || role_is(node, @"table") || role_is(node, @"grid");
}

static bool
is_row_group(NSDictionary *node) {
    return role_is(node, @"group") || role_is(node, @"rowgroup");
}

static bool
is_table(NSDictionary *node) {
    return role_is(node, @"table") || role_is(node, @"grid");
}

static bool
is_dialog(NSDictionary *node) {
    return role_is(node, @"dialog") || role_is(node, @"alertdialog");
}

// Whether users think of it as a part of the interface that they can be in, so
// that its name helps when they get there
static bool
is_place(NSDictionary *node) {
    static NSSet *roles = nil;
    if (!roles) roles = [[NSSet alloc] initWithObjects:@"region", @"group", @"listbox", @"list", @"tree", @"table", @"grid", @"menu", @"toolbar", @"radiogroup", @"figure", @"tabpanel", nil];
    return [roles containsObject:node[@"role"]];
}

// Whether it is one of a list, which the focus goes through with the arrow keys
static bool
is_item(NSDictionary *node) {
    static NSSet *roles = nil;
    if (!roles) roles = [[NSSet alloc] initWithObjects:@"option", @"treeitem", @"row", @"menuitem", @"menuitemcheckbox", @"menuitemradio", nil];
    return [roles containsObject:node[@"role"]];
}

static bool
is_editable_combobox(NSDictionary *node) {
    return role_is(node, @"combobox") && is_text_field(node);
}

static Liveness
liveness(NSDictionary *node) {
    NSString *live = node[@"live"];
    if (live) return [live isEqualToString:@"assertive"] ? LIVE_ASSERTIVE : ([live isEqualToString:@"polite"] ? LIVE_POLITE : LIVE_OFF);
    if (role_is(node, @"alert")) return LIVE_ASSERTIVE;
    if (role_is(node, @"status")) return LIVE_POLITE;
    return LIVE_OFF;
}

// Whether it is a field to type in, and nothing else. In a combo box, VoiceOver
// says the name of the field instead of the item that the user gets to if its
// text can be set.
static bool
is_editable(NSDictionary *node) {
    return is_text_field(node) && !role_is(node, @"combobox") && !flag(node, @"readonly") && !flag(node, @"disabled");
}

// The value, where the platform's own value is a state or a level and so cannot say it
static NSString *
value_beside_state(NSDictionary *node) {
    if (!node[@"checked"] && !node[@"pressed"] && !role_is(node, @"tab") && !(role_is(node, @"heading") && node[@"level"])) return nil;
    return flag(node, @"protected") || [node[@"value"] isEqual:node[@"label"]] ? nil : node[@"value"];
}

// One text from several, without saying the same thing twice
static NSString *
joined(NSArray<NSString *> *parts) {
    NSMutableOrderedSet<NSString *> *ans = [NSMutableOrderedSet orderedSetWithArray:parts];
    [ans removeObject:@""];
    return [ans.array componentsJoinedByString:@", "];
}

// Whether it is a splitter or a scroll bar with a number. VoiceOver says neither the
// name nor the number of the platform's own splitters, and not the number of its
// scroll bars. It does for a slider, which these are but for what they are called.
static bool
is_settable(NSDictionary *node) {
    return (role_is(node, @"separator") || role_is(node, @"scrollbar")) && node[@"num"];
}

// Which way it goes. If the program does not say, the shape does for some. Cells are about twice as tall as they are wide.
static NSAccessibilityOrientation
orientation(NSDictionary *node) {
    if (node[@"orientation"]) return [node[@"orientation"] isEqual:@"vertical"] ? NSAccessibilityOrientationVertical : NSAccessibilityOrientationHorizontal;
    NSArray<NSNumber *> *b = node[@"bounds"];
    if (!b || !(role_is(node, @"separator") || role_is(node, @"scrollbar") || role_is(node, @"slider"))) return NSAccessibilityOrientationUnknown;
    return b[3].doubleValue * 2 > b[2].doubleValue ? NSAccessibilityOrientationVertical : NSAccessibilityOrientationHorizontal;
}

// The role and subrole on this platform. Those without a constant are the
// ones that WebKit and Chromium use, which VoiceOver knows.
static NSArray<NSString *> *
platform_role(NSDictionary *node) {
    static NSDictionary<NSString *, NSArray<NSString *> *> *map = nil;
    if (!map) {
        map = [@{
            @"region" : @[ NSAccessibilityGroupRole, @"AXLandmarkRegion" ],
            @"heading" : @[ @"AXHeading" ],
            @"text" : @[ NSAccessibilityStaticTextRole ],
            @"separator" : @[ NSAccessibilitySplitterRole ],
            @"toolbar" : @[ NSAccessibilityToolbarRole ],
            @"document" : @[ NSAccessibilityGroupRole, @"AXDocument" ],
            @"log" : @[ NSAccessibilityGroupRole, @"AXApplicationLog" ],
            @"status" : @[ NSAccessibilityGroupRole, @"AXApplicationStatus" ],
            @"alert" : @[ NSAccessibilityGroupRole, @"AXApplicationAlert" ],
            @"timer" : @[ NSAccessibilityGroupRole, @"AXApplicationTimer" ],
            @"note" : @[ NSAccessibilityGroupRole, @"AXDocumentNote" ],
            @"code" : @[ NSAccessibilityGroupRole, @"AXCodeStyleGroup" ],
            @"image" : @[ NSAccessibilityImageRole ],
            @"terminal" : @[ NSAccessibilityTextAreaRole ],
            @"button" : @[ NSAccessibilityButtonRole ],
            @"link" : @[ NSAccessibilityLinkRole ],
            @"checkbox" : @[ NSAccessibilityCheckBoxRole ],
            @"switch" : @[ NSAccessibilityCheckBoxRole, NSAccessibilitySwitchSubrole ],
            @"radio" : @[ NSAccessibilityRadioButtonRole ],
            @"radiogroup" : @[ NSAccessibilityRadioGroupRole ],
            @"textbox" : @[ NSAccessibilityTextFieldRole ],
            @"searchbox" : @[ NSAccessibilityTextFieldRole, NSAccessibilitySearchFieldSubrole ],
            @"combobox" : @[ NSAccessibilityPopUpButtonRole ],
            @"slider" : @[ NSAccessibilitySliderRole ],
            @"spinbutton" : @[ NSAccessibilityIncrementorRole ],
            @"progressbar" : @[ NSAccessibilityProgressIndicatorRole ],
            @"meter" : @[ NSAccessibilityLevelIndicatorRole ],
            @"scrollbar" : @[ NSAccessibilityScrollBarRole ],
            @"list" : @[ NSAccessibilityListRole ],
            @"listbox" : @[ NSAccessibilityListRole ],
            @"option" : @[ NSAccessibilityStaticTextRole ],
            @"menu" : @[ NSAccessibilityMenuRole ],
            @"menubar" : @[ NSAccessibilityMenuBarRole ],
            @"menuitem" : @[ NSAccessibilityMenuItemRole ],
            @"menuitemcheckbox" : @[ NSAccessibilityMenuItemRole ],
            @"menuitemradio" : @[ NSAccessibilityMenuItemRole ],
            @"tablist" : @[ NSAccessibilityTabGroupRole ],
            @"tab" : @[ NSAccessibilityRadioButtonRole, @"AXTabButton" ],
            @"tree" : @[ NSAccessibilityOutlineRole ],
            @"treeitem" : @[ NSAccessibilityRowRole, NSAccessibilityOutlineRowSubrole ],
            @"table" : @[ NSAccessibilityTableRole ],
            @"grid" : @[ NSAccessibilityTableRole ],
            @"row" : @[ NSAccessibilityRowRole, NSAccessibilityTableRowSubrole ],
            @"cell" : @[ NSAccessibilityCellRole ],
            @"gridcell" : @[ NSAccessibilityCellRole ],
            @"columnheader" : @[ NSAccessibilityCellRole ],
            @"rowheader" : @[ NSAccessibilityCellRole ],
            @"dialog" : @[ NSAccessibilityGroupRole, @"AXApplicationDialog" ],
            @"alertdialog" : @[ NSAccessibilityGroupRole, @"AXApplicationAlertDialog" ],
            @"tooltip" : @[ NSAccessibilityGroupRole, @"AXUserInterfaceTooltip" ],
        } retain];
    }
    if (is_settable(node)) return map[@"slider"];
    if (is_text_field(node)) {
        if (flag(node, @"protected")) return @[ NSAccessibilityTextFieldRole, NSAccessibilitySecureTextFieldSubrole ];
        if (role_is(node, @"combobox")) return @[ NSAccessibilityComboBoxRole ];
        if (role_is(node, @"textbox") && flag(node, @"multiline")) return @[ NSAccessibilityTextAreaRole ];
    }
    // Groups have no caret on this platform.
    if (has_caret(node) && !is_text_field(node)) return @[ NSAccessibilityTextAreaRole ];
    if (role_is(node, @"button") && node[@"pressed"]) return @[ NSAccessibilityCheckBoxRole, NSAccessibilityToggleSubrole ];
    if (role_is(node, @"button") && node[@"has_popup"]) return @[ NSAccessibilityPopUpButtonRole ];
    // A static text says its value, which cannot be both the name and whether
    // it is checked.
    if (role_is(node, @"option") && node[@"checked"]) return @[ NSAccessibilityCheckBoxRole ];
    NSArray<NSString *> *ans = map[node[@"role"]];
    return ans ? ans : @[ NSAccessibilityGroupRole ];
}

// Whether the platform reads this from its value rather than its label
static bool
reads_value(NSDictionary *node) {
    return !node[@"checked"] && (role_is(node, @"text") || role_is(node, @"option") || liveness(node) != LIVE_OFF);
}

static NSString *platform_text(NSDictionary *node);

static bool
is_text_group(NSDictionary *node) {
    return [@[ @"code", @"note", @"log", @"timer" ] containsObject:node[@"role"]];
}

// Whether it is a live region other than a plain text. VoiceOver's cursor passes over a
// group with a value and no name, so these need both.
static bool
is_live_element(NSDictionary *node) {
    return reads_value(node) && !role_is(node, @"text") && !role_is(node, @"option");
}

// A name with what a piece of code, a note, a log, a timer or a live region says after it. They are
// groups on this platform, and VoiceOver reads the name of a group rather than its text.
// With a caret, it reads the line that the caret is on.
static NSString *
with_text(NSDictionary *node, NSString *name) {
    const bool is_live = is_live_element(node);
    if (is_live && node[@"label"]) name = node[@"label"];
    if (!is_text_group(node) && !(is_live && [platform_role(node)[0] isEqualToString:NSAccessibilityGroupRole])) return name;
    if (node[@"sel"]) return name;
    NSString *text = platform_text(node);
    if (!text.length) return name;
    return !name.length || [name isEqualToString:text] ? text : [NSString stringWithFormat:@"%@, %@", name, text];
}

// The label without the text that may come after it
static NSString *
own_label(NSDictionary *node) {
    if ([node[@"role"] hasPrefix:@"menuitem"] && node[@"label"])
        return joined(@[ node[@"label"], node[@"value"] ? node[@"value"] : @"", node[@"description"] ? node[@"description"] : @"" ]);
    return !node[@"value"] && reads_value(node) ? nil : (NSString *)node[@"label"];
}

static NSString *
platform_label(NSDictionary *node) {
    return with_text(node, own_label(node));
}

// The character that a menu shows beside an item that can be checked, which is
// empty beside one that isn't. VoiceOver does not read a menu item's value.
static NSString *
menu_item_mark(NSDictionary *node) {
    id checked = node[@"checked"];
    if (!checked || ![node[@"role"] hasPrefix:@"menuitem"]) return nil;
    if ([checked isKindOfClass:[NSString class]]) return @"-";
    return [checked boolValue] ? @"\u2713" : @"";
}

static NSString *
platform_text(NSDictionary *node) {
    if (flag(node, @"protected")) return nil;
    NSString *value = node[@"value"];
    return value ? value : (reads_value(node) ? (NSString *)node[@"label"] : nil);
}

// 7 rather than 7.0, and 0.3 rather than 0.30000000000000004
static NSString *
plain_number(NSNumber *num) {
    static NSNumberFormatter *f = nil;
    if (!f) {
        f = [[NSNumberFormatter alloc] init];
        f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        f.numberStyle = NSNumberFormatterDecimalStyle;
        f.usesGroupingSeparator = NO;
        f.usesSignificantDigits = YES;
        f.minimumSignificantDigits = 1;
        f.maximumSignificantDigits = 15;
    }
    return [f stringFromNumber:num];
}

static id
platform_value(NSDictionary *node) {
    id checked = node[@"checked"];
    if (checked) return [checked isKindOfClass:[NSString class]] ? @2 : ([checked boolValue] ? @1 : @0);
    if (node[@"pressed"]) return flag(node, @"pressed") ? @1 : @0;
    // Tabs are radio buttons on this platform, so being selected is their value
    if (role_is(node, @"tab")) return flag(node, @"selected") ? @1 : @0;
    if (role_is(node, @"heading") && node[@"level"]) return node[@"level"];
    if (node[@"num"]) return node[@"num"];
    NSString *text = platform_text(node);
    return text ? text : (is_text_field(node) ? @"" : nil);
}
// }}}

// Offsets in the text of programs count code points and the platform counts UTF-16 code units {{{
static NSUInteger
utf16_offset(NSUInteger scalars, NSString *text) {
    NSUInteger i = 0, len = text.length;
    while (scalars-- && i < len) i += CFStringIsSurrogateHighCharacter([text characterAtIndex:i]) && i + 1 < len ? 2 : 1;
    return i;
}

static NSUInteger
scalar_offset(NSUInteger utf16, NSString *text) {
    NSUInteger i = 0, ans = 0, len = MIN(utf16, text.length);
    while (i < len) {
        i += CFStringIsSurrogateHighCharacter([text characterAtIndex:i]) && i + 1 < text.length ? 2 : 1;
        if (i <= len) ans++;
    }
    return ans;
}

// The lines of the text, each with the newline that ends it
static NSArray<NSValue *> *
lines_in(NSString *text) {
    NSMutableArray *ans = [NSMutableArray array];
    NSUInteger start = 0;
    while (true) {
        NSRange newline = [text rangeOfString:@"\n" options:NSLiteralSearch range:NSMakeRange(start, text.length - start)];
        if (newline.location == NSNotFound) break;
        [ans addObject:[NSValue valueWithRange:NSMakeRange(start, NSMaxRange(newline) - start)]];
        start = NSMaxRange(newline);
    }
    [ans addObject:[NSValue valueWithRange:NSMakeRange(start, text.length - start)]];
    return ans;
}

static NSInteger
line_at(NSUInteger offset, NSString *text) {
    NSArray<NSValue *> *lines = lines_in(text);
    for (NSUInteger i = 0; i < lines.count; i++) {
        if (offset < NSMaxRange(lines[i].rangeValue)) return i;
    }
    return lines.count - 1;
}
// }}}

// How the caret got from one place in a text to another. VoiceOver can only guess
// that from the offsets, and guesses wrong when it is further than a line {{{
typedef struct {
    bool found; // false if the text was edited
    NSInteger lines; // how many lines down, or up if it is negative
    NSInteger characters; // how many characters forward in the same line, or back if it is negative
    // Whether the program sent another part of a longer text, such as the lines
    // that are visible now. Nobody edited anything then.
    bool is_other_part;
} CaretMove;

static bool
is_blank(NSString *text) {
    return [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length == 0;
}

static NSArray<NSString *> *
parts_of(NSString *text) {
    NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\n"];
    return lines.lastObject.length ? lines : [lines subarrayWithRange:NSMakeRange(0, lines.count - 1)];
}

// How many lines of the first part are above the second, or 0 if the second does
// not start with the lines that the first ends with
static NSInteger
lines_before_overlap(NSArray<NSString *> *first, NSArray<NSString *> *second) {
    for (NSUInteger skip = 1; skip < first.count; skip++) {
        const NSUInteger common = first.count - skip;
        if (common >= second.count) continue;
        bool filled = false, equal = true;
        for (NSUInteger i = 0; i < common && equal; i++) {
            equal = [first[skip + i] isEqualToString:second[i]];
            if (!is_blank(second[i])) filled = true;
        }
        if (equal && filled) return skip;
    }
    return 0;
}

// How many lines further down the lines of one part are in another, or 0 if they
// are not parts of the same text. A part that only grew or shrank was edited.
static NSInteger
lines_scrolled(NSString *before, NSString *after) {
    NSArray<NSString *> *old = parts_of(before), *now = parts_of(after);
    NSInteger ans = lines_before_overlap(old, now);
    if (ans) return -ans;
    if ((ans = lines_before_overlap(now, old))) return ans;
    // Far enough away to have no line in common, so there is no telling which way.
    // In a short text, it is more likely that all of it was replaced.
    if (MIN(old.count, now.count) <= 3 || [[NSSet setWithArray:old] intersectsSet:[NSSet setWithArray:now]]) return 0;
    return -(NSInteger)old.count;
}

static bool
has_selection(NSDictionary *node) {
    NSDictionary *sel = node[@"sel"];
    return sel && ![sel[@"anchor"] isEqual:sel[@"focus"]];
}

// The line that the caret is on, without its end
static NSString *
caret_line(NSDictionary *node) {
    NSString *text = platform_text(node);
    if (!text) return @"";
    const NSUInteger caret = utf16_offset([node[@"sel"][@"focus"] unsignedIntegerValue], text);
    NSString *line = [text substringWithRange:lines_in(text)[line_at(caret, text)].rangeValue];
    return [line stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet];
}

static CaretMove
find_caret_move(NSDictionary *before, NSDictionary *now) {
    CaretMove ans = {0};
    if (!has_caret(now) || flag(now, @"protected") || !before[@"sel"] || !now[@"sel"]) return ans;
    NSString *old_text = platform_text(before), *text = platform_text(now);
    if (!old_text) old_text = @"";
    if (!text) text = @"";
    NSInteger shift = 0;
    if (![old_text isEqualToString:text]) {
        if (is_text_field(now) && !flag(now, @"multiline")) return ans;
        if (!(shift = lines_scrolled(old_text, text))) return ans;
        ans.is_other_part = true;
    }
    ans.found = true;
    const NSUInteger start = utf16_offset([before[@"sel"][@"focus"] unsignedIntegerValue], old_text);
    const NSUInteger end = utf16_offset([now[@"sel"][@"focus"] unsignedIntegerValue], text);
    const NSInteger line = line_at(end, text);
    ans.lines = line - line_at(start, old_text) - shift;
    if (ans.lines) return ans;
    // It is the same line, so count from where it starts, wherever that is now
    const NSRange whole = lines_in(text)[line].rangeValue;
    const NSUInteger column = start - lines_in(old_text)[line - shift].rangeValue.location, position = end - whole.location;
    const NSRange passed = NSMakeRange(whole.location + MIN(column, position), MAX(column, position) - MIN(column, position));
    if (NSMaxRange(passed) > NSMaxRange(whole)) return ans;
    for (NSUInteger i = passed.location; i < NSMaxRange(passed); i = NSMaxRange([text rangeOfComposedCharacterSequenceAtIndex:i])) ans.characters++;
    if (position < column) ans.characters = -ans.characters;
    return ans;
}

// What WebKit says about a move, in the values of its AXObjectCacheMac.mm
static NSDictionary *
caret_move_info(CaretMove move) {
    const bool is_back = move.lines < 0 || move.characters < 0;
    return @{
        @"AXTextStateChangeType" : @2, // the selection moved
        @"AXTextSelectionDirection" : is_back ? @3 : @4, // previous or next
        @"AXTextSelectionGranularity" : move.lines ? @3 : (labs(move.characters) == 1 ? @1 : @2), // line, character or word
    };
}
// }}}

// Where things are {{{
static NSWindow *
ns_window_for(OSWindow *osw) {
    return osw && osw->handle && glfwGetCocoaWindow ? (NSWindow *)glfwGetCocoaWindow(osw->handle) : nil;
}

static NSView *
view_for(id_type window_id) {
    OSWindow *osw = os_window_for_kitty_window(window_id);
    return osw && osw->handle && glfwGetCocoaView ? (NSView *)glfwGetCocoaView(osw->handle) : nil;
}

static Window *
active_window_in(OSWindow *osw) {
    if (!osw || osw->active_tab >= osw->num_tabs) return NULL;
    Tab *tab = osw->tabs + osw->active_tab;
    return tab->active_window < tab->num_windows ? tab->windows + tab->active_window : NULL;
}

// Whether what the user types goes to the OS window
static bool
has_keyboard(OSWindow *osw) {
    NSWindow *w = ns_window_for(osw);
    return w && w.isKeyWindow && NSApp.isActive && osw->handle && w.firstResponder == (NSView *)glfwGetCocoaView(osw->handle);
}

static bool
window_has_keyboard(id_type window_id) {
    OSWindow *osw = os_window_for_kitty_window(window_id);
    Window *w = active_window_in(osw);
    return w && w->id == window_id && has_keyboard(osw);
}

// A rectangle of cells in a kitty window, in the coordinates of the view
static NSRect
rect_for_cells(NSView *view, Window *w, OSWindow *osw, double col, double row, double cols, double rows) {
    const double cw = osw->fonts_data->fcm.cell_width, ch = osw->fonts_data->fcm.cell_height;
    const WindowGeometry *g = &w->render_data.geometry;
    NSRect r = [view convertRectFromBacking:NSMakeRect(g->left + col * cw, g->top + row * ch, cols * cw, rows * ch)];
    if (!view.isFlipped) r.origin.y = view.bounds.size.height - r.origin.y - r.size.height;
    return r;
}
// }}}

static CFTimeInterval
time_now(void) {
    return NSProcessInfo.processInfo.systemUptime;
}

// VoiceOver's own keys count too
static CFTimeInterval
time_since_key(void) {
    return CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateCombinedSessionState, kCGEventKeyDown);
}

static void
later(CFTimeInterval seconds, dispatch_block_t block) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), block);
}

@implementation SemanticTree

- (instancetype)initWithWindow:(id_type)wid {
    if ((self = [super init])) {
        window_id = wid;
        elements = [[NSMutableDictionary alloc] init];
    }
    return self;
}

- (void)dealloc {
    for (SemanticElement *e in elements.objectEnumerator) e->tree = nil;
    [elements release];
    [shown release];
    [known_texts release];
    [last_item release];
    [cell_place release];
    [new_headers release];
    [held release];
    [opening release];
    [problem release];
    [answer release];
    [requests release];
    [live_at release];
    [suggestion release];
    [told_element release];
    [told_node release];
    [known_places release];
    [data release];
    [super dealloc];
}

- (SemanticElement *)root {
    return elements[data[@"root"]];
}

// The node the user is at
- (SemanticElement *)focused {
    SemanticElement *e = elements[data[@"focus"]];
    if (!e) return nil;
    // A list that keeps the focus itself says which item is current. With a
    // text field it is the field that the user is typing in.
    if (!is_text_field(e->node) && e->node[@"active"] && [shown containsObject:e->node[@"active"]]) {
        SemanticElement *item = elements[e->node[@"active"]];
        if (item) return item;
    }
    return e;
}

// The item that is current while the user types in a text field, such as the
// selected result of a search
- (SemanticElement *)activeItemOf:(NSDictionary *)node {
    if (!is_text_field(node) || !node[@"active"]) return nil;
    return [shown containsObject:node[@"active"]] ? elements[node[@"active"]] : nil;
}

- (NSArray<SemanticElement *> *)childrenOf:(NSDictionary *)node {
    NSMutableArray *ans = [NSMutableArray array];
    for (NSNumber *child in node[@"children"]) {
        SemanticElement *e = elements[child];
        if (e) [ans addObject:e];
    }
    return ans;
}

// Whether a program can scroll to it, but it is not on the screen
- (bool)isOutOfView:(NSDictionary *)node {
    return !node[@"bounds"] && [self node:node accepts:@"scroll_into_view"];
}

- (bool)hasPartsOutOfView:(NSDictionary *)node {
    for (SemanticElement *child in [self childrenOf:node]) {
        if ([self isOutOfView:child->node] || [self hasPartsOutOfView:child->node]) return true;
    }
    return false;
}

// Adds what is below a node to the parts, in reading order, and gives those that are
// out of view a place next to the nearest thing around them that has one
- (void)findPlacesIn:(NSDictionary *)node area:(NSArray<NSNumber *> *)area parts:(NSMutableArray<NSDictionary *> *)parts places:(NSMutableDictionary *)places {
    const bool has_own_area = node[@"bounds"] || node == [self root]->node;
    if (node[@"bounds"]) area = node[@"bounds"];
    if (![node[@"children"] count] || ([self isOutOfView:node] && ![self hasPartsOutOfView:node])) {
        [parts addObject:node];
        return;
    }
    const NSInteger start = parts.count;
    for (SemanticElement *child in [self childrenOf:node]) [self findPlacesIn:child->node area:area parts:parts places:places];
    const NSInteger end = parts.count, above = area[1].integerValue, below = above + area[3].integerValue - 1;
    bool (^needs_place)(NSDictionary *) = ^bool(NSDictionary *part) { return [self isOutOfView:part] && !places[part[@"id"]]; };
    // Above the next one on the screen
    NSInteger on = -1;
    for (NSInteger i = end - 1; i >= start; i--) {
        NSArray<NSNumber *> *b = parts[i][@"bounds"];
        if (b) on = i;
        else if (on > -1 && needs_place(parts[i])) {
            b = parts[on][@"bounds"];
            places[parts[i][@"id"]] = @[ b[0], @(above - (on - i)), b[2], @(above) ];
        }
    }
    // The others are below the last one on the screen, or below the area if nothing in it is
    const bool is_empty = on == -1;
    if (is_empty && !has_own_area) return;
    on = start - 1;
    for (NSInteger i = start; i < end; i++) {
        NSArray<NSNumber *> *b = parts[i][@"bounds"];
        if (b) on = i;
        else if (needs_place(parts[i])) {
            b = is_empty ? area : parts[on][@"bounds"];
            places[parts[i][@"id"]] = @[ b[0], @(below + (i - on)), b[2], @(below) ];
        }
    }
}

// Where the parts are that a program can scroll to but that are not on the screen, as it
// can not say that itself. Each gets a row of its own above or below the view, in the
// order of the tree, as if the view went on. VoiceOver goes up and down by where things
// are, and would take them for something on the screen if they had the place of what is
// around them. These are the column, the row, the number of columns, and the row at the
// edge of the view that the part comes in at.
- (NSDictionary<NSNumber *, NSArray<NSNumber *> *> *)placesOutOfView {
    if (known_places) return known_places;
    NSMutableDictionary *places = [NSMutableDictionary dictionary];
    Window *w = window_for_window_id(window_id);
    SemanticElement *root = [self root];
    if (!root || !w || !w->render_data.screen) return places;
    Screen *screen = w->render_data.screen;
    [self findPlacesIn:root->node area:@[ @0, @0, @(screen->columns), @(screen->lines) ] parts:[NSMutableArray array] places:places];
    known_places = [places copy];
    return known_places;
}

- (NSRect)localFrameOf:(NSDictionary *)node {
    OSWindow *osw = os_window_for_kitty_window(window_id);
    Window *w = window_for_window_id(window_id);
    NSView *view = view_for(window_id);
    if (!osw || !w || !view || !w->render_data.screen || !osw->fonts_data) return NSZeroRect;
    Screen *screen = w->render_data.screen;
    const NSRect all = rect_for_cells(view, w, osw, 0, 0, screen->columns, screen->lines);
    double top = screen->scrolled_by;
    NSDictionary *region = data[@"region"];
    if (region[@"cursor"]) top += (double)screen->cursor->y - [region[@"cursor"] doubleValue];
    NSArray<NSNumber *> *b = node[@"bounds"];
    if (b) {
        return NSIntersectionRect(rect_for_cells(view, w, osw, b[0].doubleValue, top + b[1].doubleValue, b[2].doubleValue, b[3].doubleValue), all);
    }
    NSDictionary<NSNumber *, NSArray<NSNumber *> *> *places = [self placesOutOfView];
    NSArray<NSNumber *> *place = places[node[@"id"]];
    // This is not cut off at the edge of the window, where nothing would be left of it
    if (place) {
        // VoiceOver draws its outline as soon as its cursor gets there, before the program
        // has scrolled, so this is already where the program is about to put it
        const bool is_coming = scrolled_to_reached && reached && reached->node == node && time_now() - reached_at < scroll_time;
        return rect_for_cells(view, w, osw, place[0].doubleValue, top + place[is_coming ? 3 : 1].doubleValue, place[2].doubleValue, 1);
    }
    NSRect ans = NSZeroRect;
    for (SemanticElement *child in [self childrenOf:node]) {
        if (child->node[@"bounds"]) ans = NSUnionRect(ans, [self localFrameOf:child->node]);
    }
    if (!NSIsEmptyRect(ans)) return ans;
    // Something that is out of view as a whole is where its contents are
    for (SemanticElement *child in [self childrenOf:node]) {
        if (places[child->node[@"id"]] || [self hasPartsOutOfView:child->node]) ans = NSUnionRect(ans, [self localFrameOf:child->node]);
    }
    if (!NSIsEmptyRect(ans)) return ans;
    // Nothing in it says where it is, but what's around it may, such as the row of a table's cell
    SemanticElement *root = [self root];
    for (SemanticElement *e = elements[node[@"id"]]; e && e != root;) {
        e = elements[@(e->parent_id)];
        if (e && (e->node[@"bounds"] || places[e->node[@"id"]])) return [self localFrameOf:e->node];
    }
    return all;
}

// The part of the screen a node covers
- (NSRect)frameOf:(NSDictionary *)node {
    NSView *view = view_for(window_id);
    if (!view.window) return NSZeroRect;
    return [view.window convertRectToScreen:[view convertRect:[self localFrameOf:node] toView:nil]];
}

// The smallest node at a point on the screen
- (SemanticElement *)elementAt:(NSPoint)point {
    SemanticElement *ans = [self root];
    if (!ans || !NSPointInRect(point, [self frameOf:ans->node])) return nil;
    while (true) {
        SemanticElement *next = nil;
        for (SemanticElement *child in [self childrenOf:ans->node]) {
            if (child->node[@"bounds"] && NSPointInRect(point, [self frameOf:child->node])) next = child;
        }
        if (!next) return ans;
        ans = next;
    }
}

- (bool)node:(NSDictionary *)node accepts:(NSString *)action {
    if (flag(node, @"disabled")) return false;
    const bool needs_text = [action isEqualToString:@"set_value"] || [action isEqualToString:@"set_selection"];
    return flag(data, needs_text ? @"text_actions" : @"numeric_actions") && [node[@"actions"] containsObject:action];
}

- (bool)perform:(NSString *)action with:(NSDictionary *)args on:(NSDictionary *)node {
    if (!global_state.boss) return false;
    NSString *json = @"";
    if (args) {
        NSData *d = [NSJSONSerialization dataWithJSONObject:args options:0 error:nil];
        if (!d) return false;
        json = [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] autorelease];
    }
    RAII_PyObject(
        ret,
        PyObject_CallMethod(
            global_state.boss,
            "perform_semantic_tree_action",
            "KIss",
            (unsigned long long)window_id,
            [node[@"id"] unsignedIntValue],
            action.UTF8String,
            json.UTF8String));
    if (!ret) {
        PyErr_Print();
        return false;
    }
    return ret == Py_True;
}

// VoiceOver's cursor got to an element, which may be out of view in something that
// scrolls. The program is asked once to show it: scrolling sends a new tree, and VoiceOver
// may then set the focus on the same element again. Nor does a program that scrolls on by
// itself, or a user who does, get pulled back.
- (void)cursorReached:(SemanticElement *)e {
    if (e != reached) [self scrollTo:e];
}

// VoiceOver also asks for this as its cursor gets to an element, right before or after it
// sets the focus there. That is one landing, so the program is only asked once.
- (void)scrollTo:(SemanticElement *)e {
    if (e == reached && scrolled_to_reached && time_now() - reached_at < scroll_time) return;
    reached = e;
    scrolled_to_reached = [self node:e->node accepts:@"scroll_into_view"] && [self perform:@"scroll_into_view" with:nil on:e->node];
    reached_at = time_now();
}

// Updates {{{
- (NSString *)textOf:(NSDictionary *)node {
    return [self textOf:node withLive:true];
}

// With or without the live regions below it, which say what changes in them themselves
- (NSString *)textOf:(NSDictionary *)node withLive:(bool)with_live {
    NSMutableArray *parts = [NSMutableArray array];
    if ([node[@"label"] length]) [parts addObject:node[@"label"]];
    if ([node[@"value"] length] && !flag(node, @"protected")) [parts addObject:node[@"value"]];
    for (SemanticElement *child in [self childrenOf:node]) {
        if (!with_live && liveness(child->node) != LIVE_OFF) continue;
        NSString *text = [self textOf:child->node withLive:with_live];
        if (text.length) [parts addObject:text];
    }
    return [parts componentsJoinedByString:@", "];
}

// What each live region says
- (NSDictionary<NSNumber *, NSString *> *)liveText {
    NSMutableDictionary *ans = [NSMutableDictionary dictionary];
    for (NSNumber *key in elements) {
        NSDictionary *node = elements[key]->node;
        if (liveness(node) != LIVE_OFF && [shown containsObject:key]) ans[key] = [self textOf:node withLive:false];
    }
    return ans;
}

- (void)announce:(NSString *)text assertive:(bool)assertive {
    // Only the window in use gets to speak
    if (!text.length || !window_has_keyboard(window_id)) return;
    spoke_at = time_now();
    // VoiceOver would drop this one for another that comes right after it
    if (quiet_until <= spoke_at) quiet_holds_alerts = false;
    quiet_until = MAX(quiet_until, spoke_at + begin_time);
    NSAccessibilityPostNotificationWithUserInfo(view_for(window_id).window, NSAccessibilityAnnouncementRequestedNotification, @{
        NSAccessibilityAnnouncementKey : text,
        NSAccessibilityPriorityKey : @(assertive ? NSAccessibilityPriorityHigh : NSAccessibilityPriorityMedium),
    });
}

// The caret moving through a text {{{
// What the user did in the text, if anything. It is not found if the text was
// edited, or if the user isn't the one who does this.
- (CaretMove)moveFrom:(NSDictionary *)before to:(NSDictionary *)now {
    CaretMove ans = {0};
    if (time_since_key() >= 5) return ans;
    ans = find_caret_move(before, now);
    // A new line at the bottom looks like scrolling
    if (ans.is_other_part && last_key == KEY_EDITS) ans.found = false;
    return ans;
}

- (void)setToldElement:(SemanticElement *)e node:(NSDictionary *)node {
    [e retain];
    [told_element release];
    told_element = e;
    [node retain];
    [told_node release];
    told_node = node;
}

- (void)reportTextOf:(SemanticElement *)e from:(NSDictionary *)before isLeft:(bool)is_left {
    NSDictionary *now = e->node;
    if (same(platform_value(before), platform_value(now)) && same(before[@"sel"], now[@"sel"])) return;
    // Text that only shows an item of a list, say, has no caret
    if (!has_caret(now) || e != [self focused] || !window_has_keyboard(window_id)) {
        if (!same(platform_value(before), platform_value(now))) NSAccessibilityPostNotification(e, NSAccessibilityValueChangedNotification);
        // VoiceOver would read the line of the caret in a field that the user has just left
        if (has_caret(now) && !is_left && !same(before[@"sel"], now[@"sel"])) NSAccessibilityPostNotification(e, NSAccessibilitySelectedTextChangedNotification);
        return;
    }
    const unsigned moves = ++caret_moves;
    NSDictionary *told = [[(told_element == e ? told_node : before) retain] autorelease];
    const CaretMove step = [self moveFrom:before to:now];
    if (step.found && !has_selection(now)) {
        // The text went by under the caret, which is still on its line. The next
        // move is told from where VoiceOver thinks that it is.
        if (!step.lines && !step.characters) {
            [self setToldElement:e node:told];
            return;
        }
        const CFTimeInterval time = time_now();
        const bool is_quick = time - caret_moved_at < quick_move;
        caret_moved_at = time;
        if (is_quick && last_key != KEY_MOVES) {
            [self setToldElement:e node:told];
            later(caret_rest, ^{
                if (trees[@(window_id)] != self || caret_moves != moves || !told_element) return;
                SemanticElement *element = [[told_element retain] autorelease];
                NSDictionary *node = [[told_node retain] autorelease];
                [self setToldElement:nil node:nil];
                if (element == [self focused] && window_has_keyboard(window_id)) [self tellTextOf:element from:node];
            });
            return;
        }
    }
    [self setToldElement:nil node:nil];
    [self tellTextOf:e from:told];
}

- (void)tellTextOf:(SemanticElement *)e from:(NSDictionary *)before {
    NSDictionary *now = e->node;
    const bool is_changed = !same(platform_value(before), platform_value(now));
    const CaretMove move = [self moveFrom:before to:now];
    if (!move.found || (!move.lines && !move.characters) || has_selection(now) || (has_selection(before) && !move.lines)) {
        if (is_changed) NSAccessibilityPostNotification(e, NSAccessibilityValueChangedNotification);
        if (!same(before[@"sel"], now[@"sel"])) NSAccessibilityPostNotification(e, NSAccessibilitySelectedTextChangedNotification);
        return;
    }
    NSString *line = caret_line(now);
    const bool blank = is_blank(line);
    // VoiceOver only reads the line if an arrow key took the caret to the next one or
    // the one before, in the same text, and says nothing at all about an empty one.
    // After a letter it takes the move for typing, and reads the word at the caret.
    if (!move.is_other_part && labs(move.lines) <= 1 && (!move.lines || (!blank && last_key == KEY_MOVES))) {
        NSAccessibilityPostNotificationWithUserInfo(e, NSAccessibilitySelectedTextChangedNotification, caret_move_info(move));
        return;
    }
    // It compares the next move with the text and the caret that it was last told
    // about, so it needs both, although it reads the wrong thing for them. What was
    // moved to comes last, to cut that off.
    if (is_changed) NSAccessibilityPostNotification(e, NSAccessibilityValueChangedNotification);
    NSAccessibilityPostNotification(e, NSAccessibilitySelectedTextChangedNotification);
    // It makes no sound for a space.
    [self announce:blank ? state_word(@"blank") : line assertive:true];
}
// }}}

// Whether changes in an element are announced anyway
- (bool)isLive:(SemanticElement *)e {
    for (SemanticElement *root = [self root]; e; e = e == root ? nil : elements[@(e->parent_id)]) {
        if (liveness(e->node) != LIVE_OFF) return true;
    }
    return false;
}

// The dialogs that an element is in, innermost first
- (NSArray<SemanticElement *> *)dialogsAround:(SemanticElement *)e {
    NSMutableArray *ans = [NSMutableArray array];
    for (SemanticElement *root = [self root]; e; e = e == root ? nil : elements[@(e->parent_id)]) {
        if (is_dialog(e->node)) [ans addObject:e];
    }
    return ans;
}

// What the nodes that another one refers to say, with everything in them. Every
// node of a tree can refer to one that holds the whole tree, so this stops at a
// limit instead of reading all of it for each.
- (NSString *)textOfNodes:(NSArray<NSNumber *> *)ids {
    static const NSUInteger max_text = 4096, max_nodes = 1000;
    NSMutableString *ans = [NSMutableString string];
    NSMutableArray<SemanticElement *> *todo = [NSMutableArray array];
    for (NSNumber *key in ids.reverseObjectEnumerator) {
        if (elements[key]) [todo addObject:elements[key]];
    }
    for (NSUInteger left = max_nodes; left && todo.count && ans.length < max_text; left--) {
        NSDictionary *node = todo.lastObject->node;
        [todo removeLastObject];
        for (NSString *key in @[ @"label", @"value" ]) {
            NSString *part = node[key];
            if (!part.length || ans.length >= max_text || (key == (id)@"value" && flag(node, @"protected"))) continue;
            const NSUInteger room = max_text - ans.length;
            // Cut between characters
            if (part.length > room) part = [part substringToIndex:[part rangeOfComposedCharacterSequenceAtIndex:room].location];
            if (!part.length) continue;
            if (ans.length) [ans appendString:@", "];
            [ans appendString:part];
        }
        [todo addObjectsFromArray:[self childrenOf:node].reverseObjectEnumerator.allObjects];
    }
    return ans;
}

- (NSString *)nameOf:(NSDictionary *)node {
    return node[@"label"] ? node[@"label"] : [self textOfNodes:node[@"labelled_by"]];
}

- (NSString *)descriptionOf:(NSDictionary *)node {
    if (node[@"description"]) return node[@"description"];
    return node[@"described_by"] ? [self textOfNodes:node[@"described_by"]] : nil;
}

// The description and position, for announcements
- (NSString *)helpOf:(NSDictionary *)node {
    NSString *description = [self descriptionOf:node];
    if (!node[@"pos"] || !node[@"size"]) return description;
    // The platform cannot count the items of a list that is only partly there
    NSString *position = [NSString stringWithFormat:@"%@ of %@", node[@"pos"], node[@"size"]];
    return description.length ? [NSString stringWithFormat:@"%@, %@", description, position] : position;
}

// What the nodes that the user is at say: the focused one, and the current
// item of a text field
- (NSDictionary<NSNumber *, NSDictionary *> *)textsAtUser {
    NSMutableDictionary *ans = [NSMutableDictionary dictionary];
    SemanticElement *focus = [self focused], *item = focus ? [self activeItemOf:focus->node] : nil;
    for (SemanticElement *e in item ? @[ focus, item ] : (focus ? @[ focus ] : @[])) {
        if ([self isLive:e]) continue;
        NSDictionary *node = e->node;
        NSMutableDictionary *text = [NSMutableDictionary dictionaryWithObjectsAndKeys:node[@"role"], @"role", [self nameOf:node], @"name", nil];
        // The text of a log or a clock changes without being said, so it is not news along with a new name either
        if (!is_text_field(node) && !is_text_group(node) && !flag(node, @"protected") && !node[@"num"]) text[@"value"] = node[@"value"];
        text[@"description"] = [self descriptionOf:node];
        text[@"help"] = [self helpOf:node];
        ans[node[@"id"]] = text;
    }
    return ans;
}

- (void)setKnownTexts:(NSDictionary *)texts {
    [known_texts autorelease];
    known_texts = [texts copy];
}

- (void)know:(NSDictionary *)text of:(NSNumber *)key {
    NSMutableDictionary *known = [NSMutableDictionary dictionaryWithDictionary:known_texts];
    known[key] = text;
    [self setKnownTexts:known];
}

- (void)setSuggestion:(NSString *)name until:(CFTimeInterval)time {
    [suggestion autorelease];
    suggestion = [name copy];
    suggestion_until = time;
}

- (void)startsSaying:(NSDictionary *)text {
    const NSUInteger length = [text[@"name"] length] + [text[@"value"] length] + [text[@"help"] length];
    [self setSuggestion:text[@"name"] until:time_now() + length * time_per_character];
}

// Returns whether another item is current because of what the user typed. It is
// said like the same item with a new name, once they pause. Programs can update
// the items after the field, even after the next key, so what counts is whether
// the last key changed the text or came right after one that did. The arrow keys
// do not change it, or they fill in the item itself.
- (bool)followTypingFrom:(SemanticElement *)old_focus item:(SemanticElement *)old_item nodes:(NSDictionary<NSNumber *, NSDictionary *> *)old_nodes {
    SemanticElement *focus = [self focused], *item = focus ? [self activeItemOf:focus->node] : nil;
    const CFTimeInterval now = time_now();
    NSString *value = focus && focus->node[@"value"] ? focus->node[@"value"] : @"";
    bool edited = false;
    if (focus && is_text_field(focus->node)) {
        NSDictionary *before = old_nodes[focus->node[@"id"]];
        edited = before && ![before[@"value"] ? before[@"value"] : @"" isEqual:value];
        if (edited) typed_at = now;
    }
    if (!item || focus != old_focus) {
        waits_for_pause = false;
        return false;
    }
    NSNumber *key = item->node[@"id"];
    const bool is_new = item != old_item;
    const bool is_renamed = !is_new && old_nodes[key] && ![[self nameOf:old_nodes[key]] isEqual:[self nameOf:item->node]];
    if (is_new || is_renamed) suggested_at = now;
    NSDictionary *text = [self textsAtUser][key];
    if (typed_at <= 0 || typed_at < now - MAX(time_since_key(), typing_pause) || ![text[@"name"] length] || [text[@"name"] isEqual:value]) {
        // Another key made it current, so it does not have to wait
        if (is_new || is_renamed) waits_for_pause = false;
        return false;
    }
    NSDictionary *nothing = @{@"role" : text[@"role"], @"name" : @""};
    if (is_new) {
        NSDictionary *before = old_item ? known_texts[old_item->node[@"id"]] : nil;
        bool is_same = before != nil;
        for (NSString *part in @[ @"name", @"value", @"description" ]) is_same = is_same && (before[part] == text[part] || [before[part] isEqual:text[part]]);
        [self know:is_same ? text : nothing of:key];
    }
    // It is said again if it was still being said when the user typed
    const bool is_cut_off = edited && [suggestion isEqual:text[@"name"]] && now < suggestion_until;
    if (is_cut_off) [self know:nothing of:key];
    if (is_new || is_renamed || is_cut_off) waits_for_pause = true;
    return is_new;
}

// Say so when a node that the user is at gets another name. It stays the same
// element, so the platform does not read it again, and VoiceOver keeps quiet
// about a changed title.
- (void)announceRenames {
    NSDictionary<NSNumber *, NSDictionary *> *texts = [self textsAtUser];
    NSMutableDictionary *known = [NSMutableDictionary dictionary];
    bool renamed = false, moved = true;
    for (NSNumber *key in texts) {
        // The platform reads a node when the user gets to it
        NSDictionary *old = known_texts[key];
        if (old) moved = false;
        known[key] = [old[@"role"] isEqual:texts[key][@"role"]] ? old : texts[key];
        if (![known[key][@"name"] isEqual:texts[key][@"name"]]) renamed = true;
    }
    [self setKnownTexts:known];
    // The user went elsewhere, so what was said before is over
    if (moved) renamed_at = 0;
    if (!renamed) return;
    // Names that change by themselves, such as a percentage, would never stop
    // talking, so without a key press they have to wait longer. The least wait
    // lets VoiceOver begin on a focused element first, as with dialogs.
    const CFTimeInterval now = time_now(), key_at = now - time_since_key();
    const CFTimeInterval gap = key_at <= renamed_at ? 5 : waits_for_pause ? 0 : gap_after_key;
    const CFTimeInterval due = MAX(now + 0.15, renamed_at > 0 ? renamed_at + gap : 0);
    // A key press can bring it forward, and then the later call does nothing
    if (rename_due > 0 && rename_due <= due) return;
    [self sayRenamesAfter:due - now];
}

- (void)sayRenamesAfter:(CFTimeInterval)seconds {
    rename_due = time_now() + seconds;
    later(seconds, ^{
        if (trees[@(window_id)] == self) [self sayRenames];
    });
}

- (void)sayRenames {
    const CFTimeInterval now = time_now();
    // Timers may be a little early
    if (rename_due <= 0 || now < rename_due - 0.01) return;
    rename_due = 0;
    NSDictionary<NSNumber *, NSDictionary *> *texts = [self textsAtUser];
    SemanticElement *focus = [self focused], *item = focus ? [self activeItemOf:focus->node] : nil;
    NSDictionary *item_text = item ? texts[item->node[@"id"]] : nil, *item_known = item ? known_texts[item->node[@"id"]] : nil;
    if (item_text && item_known && [item_known[@"role"] isEqual:item_text[@"role"]] && ![item_known[@"name"] isEqual:item_text[@"name"]]) {
        const CFTimeInterval since_key = time_since_key(), key_at = now - since_key;
        if (waits_for_pause && typing_pause - since_key > 0.01) {
            [self sayRenamesAfter:typing_pause - since_key];
            return;
        }
        // A key that neither changed the text nor the item, such as Return,
        // means that the user is done with it, unless they type on
        if (waits_for_pause && typed_at < key_at && suggested_at < key_at) {
            [self know:item_text of:item->node[@"id"]];
            [self setSuggestion:item_text[@"name"] until:INFINITY];
        } else [self startsSaying:item_text];
        waits_for_pause = false;
    }
    bool interrupts = [self renameInterrupts];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSMutableDictionary *known = [NSMutableDictionary dictionaryWithDictionary:known_texts];
    for (NSNumber *key in [texts.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSDictionary *old = known_texts[key], *text = texts[key];
        if (![old[@"role"] isEqual:text[@"role"]] || [old[@"name"] isEqual:text[@"name"]]) continue;
        known[key] = text;
        // The name, and what else is new along with it
        NSMutableArray *parts = [NSMutableArray arrayWithObject:text[@"name"]];
        for (NSString *part in @[ @"value", @"help" ]) {
            if (text[part] && ![text[part] isEqual:old[part]]) [parts addObject:text[part]];
        }
        [parts removeObject:@""];
        if (!parts.count) continue;
        [names addObject:[parts componentsJoinedByString:@", "]];
        renamed_at = now;
    }
    [self setKnownTexts:known];
    // VoiceOver only says the last of two, so what waits goes into the same one,
    // unless it has yet to begin on another element
    if ((joins_suggestion || names.count) && !(quiet_holds_alerts && now < quiet_until)) {
        joins_suggestion = false;
        interrupts = interrupts || [self isUrgent];
        [names addObjectsFromArray:[self takeNews]];
    }
    [self announce:joined(names) assertive:interrupts];
}

// Whether a new name answers a key press, such as Play turning into Pause.
// VoiceOver would otherwise finish its hint about the button first, which takes
// seconds, and only say the last of the names that came meanwhile. It never cuts
// off what was said since the key, or the echo of typing.
- (bool)renameInterrupts {
    SemanticElement *focus = [self focused];
    if (!focus || is_text_field(focus->node)) return false;
    const CFTimeInterval elapsed = time_since_key();
    return elapsed < 1 && time_now() - elapsed > spoke_at;
}

// The innermost named part of the interface that an element is in, such as a
// panel or a list. The whole interface does not count.
- (SemanticElement *)placeAround:(SemanticElement *)e {
    SemanticElement *root = [self root];
    while (e && e != root) {
        e = elements[@(e->parent_id)];
        if (e && e != root && is_place(e->node) && [self nameOf:e->node].length) return e;
    }
    return nil;
}

- (NSString *)introductionOfDialog:(NSDictionary *)node {
    NSMutableArray *parts = [NSMutableArray arrayWithObject:[self nameOf:node]];
    if (role_is(node, @"alertdialog")) [parts addObject:node[@"description"] ? node[@"description"] : [self textOfNodes:node[@"described_by"]]];
    NSString *name = NSAccessibilityRoleDescription(NSAccessibilityWindowRole, NSAccessibilityDialogSubrole);
    [parts addObject:name ? name : @"dialog"];
    [parts removeObject:@""];
    return [parts componentsJoinedByString:@", "];
}

// Nothing says by itself that the focus is now in a dialog or in another panel,
// only that it is on one of its buttons or items. If the dialog has the focus
// itself, that says it.
- (void)introduceFrom:(SemanticElement *)old_focus hadItem:(bool)had_item dialogs:(NSArray<SemanticElement *> *)old_dialogs place:(SemanticElement *)old_place named:(NSString *)old_name {
    SemanticElement *focus = [self focused];
    if (!focus || is_dialog(focus->node)) return;
    const bool moved = focus != old_focus;
    // VoiceOver does not say an item of a combo box again if it was the last one
    // it said, not even when the user has typed in between.
    NSString *current = is_item(focus->node) ? [self textOf:focus->node] : nil;
    const bool repeats = moved && current && [current isEqualToString:last_item] && old_focus && role_is(old_focus->node, @"combobox");
    if (current) {
        [last_item release];
        last_item = [current copy];
    }
    SemanticElement *dialog = [self dialogsAround:focus].firstObject, *place = nil;
    if (!moved || [old_dialogs containsObject:dialog]) dialog = nil;
    if (moved && !dialog) {
        place = [self placeAround:focus];
        if (!place || place == old_place || [[self nameOf:place->node] isEqualToString:old_name]) place = nil;
    }
    // A search has its first result when it opens or soon after, and the focus
    // is in the field. From an item, the focus goes back to the field when the
    // user types, and then the item would talk over the echo.
    const bool opens = !had_item && [self activeItemOf:focus->node];
    if (!dialog && !place && !opens && !repeats) return;
    const unsigned moves = focus_moves;
    // VoiceOver cuts off an announcement when it starts on the element that
    // has the focus. One that comes once it has started waits its turn. After
    // 300 ms it sometimes says nothing.
    later(begin_time, ^{
        if (trees[@(window_id)] != self) return;
        SemanticElement *now = [self focused];
        NSMutableArray *parts = [NSMutableArray array];
        if (repeats && now == focus) {
            [parts addObject:[self textOf:focus->node]];
            if ([self helpOf:focus->node]) [parts addObject:[self helpOf:focus->node]];
        }
        if (dialog && [self dialogsAround:now].firstObject == dialog) [parts addObject:[self introductionOfDialog:dialog->node]];
        if (place && [self placeAround:now] == place) [parts addObject:[self nameOf:place->node]];
        SemanticElement *item = opens && now == focus ? [self activeItemOf:focus->node] : nil;
        if (item) {
            [parts addObject:[self textOf:item->node]];
            if ([self helpOf:item->node]) [parts addObject:[self helpOf:item->node]];
            NSDictionary *text = [self textsAtUser][item->node[@"id"]];
            if (text) {
                [self know:text of:item->node[@"id"]];
                [self startsSaying:text];
            }
        }
        if (focus_moves == moves) [parts addObjectsFromArray:[self takeNews]];
        // VoiceOver starts on its hint for the item, which would come first.
        [self announce:joined(parts) assertive:repeats];
    });
}

// Keep what live regions say that is new until there is a good moment for it.
// Returns whether there is any.
- (bool)holdChangesFrom:(NSDictionary<NSNumber *, NSString *> *)old_live_text {
    if (!held) held = [[NSMutableDictionary alloc] init];
    bool changed = false;
    NSDictionary<NSNumber *, NSString *> *live_text = [self liveText];
    for (NSNumber *key in live_text) {
        NSString *text = live_text[key];
        if (!text.length || [text isEqual:old_live_text[key]]) continue;
        held[key] = text;
        changed = true;
    }
    return changed;
}

// Whether an alert or an assertive announcement waits
- (bool)isUrgent {
    for (NSDictionary *request in requests) {
        if (flag(request, @"assertive")) return true;
    }
    for (NSNumber *key in held) {
        if (elements[key] && liveness(elements[key]->node) == LIVE_ASSERTIVE) return true;
    }
    return false;
}

- (void)setOpening:(NSArray<NSString *> *)words problem:(NSString *)message requests:(NSArray<NSDictionary *> *)announcements {
    [words retain];
    [opening release];
    opening = words;
    [message retain];
    [problem release];
    problem = message;
    [announcements retain];
    [requests release];
    requests = announcements;
}

- (void)setAnswer:(NSString *)text {
    [text retain];
    [answer release];
    answer = text;
}

// Whether a key was pressed since the focus came here, so that what changes now is
// likely to come of it
- (bool)hasAnsweredKey {
    const CFTimeInterval elapsed = time_since_key();
    return elapsed < 1 && time_now() - elapsed > arrived_at;
}

// Whether what waits is the answer to a key. VoiceOver would finish its hint first. It
// never cuts off what was said since the key.
- (bool)answerInterrupts {
    return answer && [self hasAnsweredKey] && time_now() - time_since_key() > spoke_at;
}

// What a key did to the focused element that VoiceOver does not say, if anything
- (NSString *)answerOf:(SemanticElement *)focus from:(NSDictionary *)before describedAs:(NSString *)description {
    NSDictionary *now = focus->node;
    if (!same(before[@"checked"], now[@"checked"])) {
        NSString *word = checked_word(now);
        if (word) return word;
    }
    if (![self hasAnsweredKey]) return nil;
    NSString *value = now[@"value"];
    const bool has_new_value = !same(before[@"value"], value);
    // The choice that an arrow key put in a combo box that can be typed in. VoiceOver
    // takes it for an edit, and only reads the letters that differ from the last one.
    // An item of its list is read by itself.
    if (is_editable_combobox(now) && !flag(now, @"protected") && has_new_value && value.length && last_key == KEY_MOVES && ![self activeItemOf:now])
        return value;
    // A new description is all that the key did, such as "lines 2 to 9 of 59" after
    // scrolling. VoiceOver is not told about descriptions, and says whatever else is
    // new. One that changes by itself, or while the user types, would be a nuisance.
    if (description.length && !has_caret(now) && !flag(now, @"invalid") && ![self isLive:focus] && has_same_state(before, now) && !has_new_value &&
        same(before[@"num"], now[@"num"]))
        return description;
    return nil;
}

// Everything that waits and is still true. Each is only said once.
- (NSArray<NSString *> *)takeNews {
    NSMutableArray<NSString *> *ans = [NSMutableArray arrayWithArray:opening ? opening : @[]], *messages = [NSMutableArray array];
    NSDictionary<NSNumber *, NSString *> *live_text = held.count ? [self liveText] : nil;
    for (NSNumber *key in [held.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        if ([held[key] isEqual:live_text[key]]) [messages addObject:held[key]];
    }
    if (messages.count) {
        if (!live_at) live_at = [[NSMutableArray alloc] init];
        [live_at addObject:@(time_now())];
    }
    for (NSDictionary *request in requests) [messages addObject:request[@"text"]];
    if (answer) [ans addObject:[[answer retain] autorelease]];
    [self setAnswer:nil];
    // An alert often says what is wrong as well
    bool is_said = !problem.length;
    for (NSString *message in messages) is_said = is_said || [message rangeOfString:problem].location != NSNotFound;
    if (!is_said) [ans addObject:[[problem retain] autorelease]];
    [ans addObjectsFromArray:messages];
    [held removeAllObjects];
    [self setOpening:nil problem:nil requests:nil];
    return ans;
}

// Decide when to say what waits. Of two announcements at once, VoiceOver only
// says the last, so all of it always goes into one.
//
// Choosing something in a menu closes it, so the focus moves in the same update
// as a status or an alert says what happened. VoiceOver would cut that off to say
// what has the focus now, so it waits until VoiceOver has begun on that. If the
// focus moves on before then, it waits again. introduceFrom: takes it along if it
// has something to say about the place that the focus is in now.
//
// Ticking an item often changes a count too, and a filter list has a new first
// result and a new count at once. If the count is announced right away, VoiceOver
// does not say "checked", or the result.
- (void)planNews:(bool)changed arrived:(bool)arrived waitsForItem:(bool)waits_for_item {
    const unsigned plan = ++plans;
    // Only the window in use gets to speak, and it is old news later on
    if (!window_has_keyboard(window_id)) {
        [held removeAllObjects];
        [self setOpening:nil problem:nil requests:nil];
        [self setAnswer:nil];
        return;
    }
    const CFTimeInterval now = time_now();
    const bool is_typing = waits_for_pause && rename_due > 0;
    if (arrived) {
        quiet_until = now + begin_time;
        quiet_holds_alerts = true;
    } else if (is_typing) quiet_until = MAX(quiet_until, now + typing_pause + 0.05);
    else if (waits_for_item) {
        // An alert would cut "checked" off too, so it waits as after a focus change
        quiet_until = MAX(quiet_until, now + begin_time);
        quiet_holds_alerts = true;
    }
    const bool has_more = requests.count || opening.count || problem || answer;
    if (!has_more && (!held.count || !(arrived || is_typing || changed))) {
        // What was planned before still goes
        plans = plan - 1;
        return;
    }

    CFTimeInterval due = now;
    const bool is_quiet = quiet_until > now && (quiet_holds_alerts || ![self isUrgent]);
    if (is_quiet) due = quiet_until;
    // A button turns from Pause into Start as a status says that the time is up. The new
    // name would cut that off, so it takes it along. This is only in case it does not.
    if (!is_typing && rename_due > 0 && rename_due - now <= gap_after_key) due = MAX(due, rename_due + 0.02);
    // Only when nothing else has to be said, as that comes with it otherwise
    while (live_at.count && now - live_at[0].doubleValue >= 1) [live_at removeObjectAtIndex:0];
    if (!has_more && live_at.count >= max_live_per_second) due = MAX(due, live_at[live_at.count - max_live_per_second].doubleValue + 1);
    // Whether something urgent may cut off what VoiceOver is saying
    const bool cuts_off = !(is_quiet && quiet_holds_alerts);
    if (due <= now) {
        [self sayNews:cuts_off];
        return;
    }
    later(due - now, ^{
        if (trees[@(window_id)] != self || plans != plan) return;
        // The suggestion takes it along
        if (waits_for_pause && rename_due > 0) joins_suggestion = true;
        else [self sayNews:cuts_off];
    });
}

- (void)sayNews:(bool)cuts_off {
    const bool assertive = (cuts_off && [self isUrgent]) || [self answerInterrupts];
    [self announce:joined([self takeNews]) assertive:assertive];
}

// The headers of the column or row that a cell is in, which can be its own
- (NSString *)textOfHeaders:(NSString *)kind for:(NSString *)role at:(NSNumber *)index in:(NSNumber *)table {
    NSMutableArray *ans = [NSMutableArray array];
    for (NSNumber *key in data[@"tables"][table.stringValue][kind][index.stringValue]) {
        SemanticElement *e = elements[key];
        if (!e || !role_is(e->node, role)) continue;
        NSString *text = [self nameOf:e->node];
        if (!text.length) text = [self textOfNodes:@[ key ]];
        if (text.length) [ans addObject:text];
    }
    return [ans componentsJoinedByString:@", "];
}

// The headers to say with a cell that the focus moved to: those of the column if
// that is another one than before, those of the row if that is, and both for the
// first cell. VoiceOver only says them by itself when its own cursor moves.
- (NSString *)newHeadersOf:(NSDictionary *)node {
    return new_headers && [cell_place[@"id"] isEqual:node[@"id"]] ? new_headers : nil;
}

- (void)setNewHeaders:(NSString *)text at:(NSDictionary *)place {
    [new_headers autorelease];
    new_headers = [text retain];
    [cell_place autorelease];
    cell_place = [place retain];
}

- (void)updateNewHeaders {
    SemanticElement *focus = window_has_keyboard(window_id) ? [self focused] : nil;
    NSDictionary *node = focus ? focus->node : nil;
    if (!node[@"place"]) {
        [self setNewHeaders:nil at:nil];
        return;
    }
    NSNumber *row = node[@"place"][0], *col = node[@"place"][1], *table = node[@"table"];
    NSDictionary *now = @{
        @"table" : table, @"id" : node[@"id"], @"row" : row, @"col" : col,
        @"column_headers" : [self textOfHeaders:@"column_headers" for:@"columnheader" at:col in:table],
        @"row_headers" : [self textOfHeaders:@"row_headers" for:@"rowheader" at:row in:table],
    };
    bool new_column = true, new_row = true;
    if ([cell_place[@"table"] isEqual:table]) {
        // Rows that come or go can move the cell that the focus was on
        SemanticElement *before = elements[cell_place[@"id"]];
        NSArray *old = before && [before->node[@"table"] isEqual:table] ? before->node[@"place"] : @[ cell_place[@"row"], cell_place[@"col"] ];
        const bool moved = ![cell_place[@"id"] isEqual:node[@"id"]];
        new_column = (moved && ![old[1] isEqual:col]) || ![cell_place[@"column_headers"] isEqual:now[@"column_headers"]];
        new_row = (moved && ![old[0] isEqual:row]) || ![cell_place[@"row_headers"] isEqual:now[@"row_headers"]];
        if (!moved && !new_column && !new_row) {
            [self setNewHeaders:new_headers at:now];
            return;
        }
    }
    // A header is not its own
    NSMutableArray *parts = [NSMutableArray array];
    if (new_column && !role_is(node, @"columnheader")) [parts addObject:now[@"column_headers"]];
    if (new_row && !role_is(node, @"rowheader")) [parts addObject:now[@"row_headers"]];
    [parts removeObject:@""];
    [self setNewHeaders:[parts componentsJoinedByString:@", "] at:now];
    // VoiceOver asks for them as the focus moves. When its own cursor comes back
    // to the cell later on, it says the headers itself, and they would be there
    // twice.
    const unsigned moves = ++header_moves;
    later(1, ^{
        if (trees[@(window_id)] == self && header_moves == moves) [self setNewHeaders:nil at:cell_place];
    });
}

static NSArray *
selected_children(NSDictionary *node, NSDictionary<NSNumber *, NSDictionary *> *nodes) {
    NSMutableArray *ans = [NSMutableArray array];
    // An outline has all of its rows, also the ones inside other rows
    if (role_is(node, @"treeitem")) return ans;
    NSMutableArray<NSNumber *> *todo = [NSMutableArray arrayWithArray:node[@"children"] ? node[@"children"] : @[]];
    NSMutableSet<NSNumber *> *seen = [NSMutableSet set];
    for (NSUInteger i = 0; i < todo.count; i++) {
        NSNumber *key = todo[i];
        NSDictionary *child = nodes[key];
        if (!child || [seen containsObject:key]) continue;
        [seen addObject:key];
        if (flag(child, @"selected")) [ans addObject:key];
        if (role_is(node, @"tree") && (role_is(child, @"treeitem") || is_row_group(child)) && child[@"children"]) [todo addObjectsFromArray:child[@"children"]];
    }
    return ans;
}

// Whether a node has another name, which can come from other nodes
static bool
is_renamed(NSDictionary *before, NSDictionary<NSNumber *, NSDictionary *> *old_nodes, NSDictionary *now, NSDictionary<NSNumber *, NSDictionary *> *nodes) {
    // A clock that ticks or a log that grows has another value, not another title
    if (!same(own_label(before), own_label(now))) return true;
    if (now[@"label"]) return false;
    if (!same(before[@"labelled_by"], now[@"labelled_by"])) return true;
    for (NSNumber *key in now[@"labelled_by"]) {
        if (!same(old_nodes[key][@"label"], nodes[key][@"label"]) || !same(old_nodes[key][@"value"], nodes[key][@"value"])) return true;
    }
    return false;
}

// A suggestion that is announced must not be reported as well
static bool
selection_changed(
    NSDictionary *before, NSDictionary<NSNumber *, NSDictionary *> *old_nodes, NSDictionary *now, NSDictionary<NSNumber *, NSDictionary *> *nodes,
    SemanticElement *suggested
) {
    NSArray *selected = selected_children(now, nodes);
    return !same(selected_children(before, old_nodes), selected) && !(suggested && [selected isEqual:@[ suggested->node[@"id"] ]]);
}

// Returns whether controls came, went or moved
- (bool)update:(NSDictionary *)new_data announcing:(NSArray<NSDictionary *> *)announcements {
    const bool is_first = data == nil;
    SemanticElement *old_focus = [self focused], *old_item = old_focus ? [self activeItemOf:old_focus->node] : nil;
    NSArray<SemanticElement *> *old_dialogs = [self dialogsAround:old_focus];
    SemanticElement *old_place = [self placeAround:old_focus];
    NSString *old_place_name = old_place ? [self nameOf:old_place->node] : nil;
    NSString *old_name = old_focus ? [self nameOf:old_focus->node] : nil, *old_description = old_focus ? [self descriptionOf:old_focus->node] : nil;
    const bool had_item = old_item || (old_focus && is_item(old_focus->node));
    NSDictionary *old_live_text = [self liveText];
    NSDictionary<NSNumber *, SemanticElement *> *old_elements = [[elements copy] autorelease];
    NSMutableDictionary<NSNumber *, NSDictionary *> *old_nodes = [NSMutableDictionary dictionary], *nodes = [NSMutableDictionary dictionary];
    for (NSNumber *key in elements) old_nodes[key] = elements[key]->node;
    bool layout_changed = is_first;

    [new_data retain];
    [data release];
    data = new_data;
    [known_places release];
    known_places = nil;
    [elements removeAllObjects];
    for (NSDictionary *node in data[@"nodes"]) {
        NSNumber *key = node[@"id"];
        nodes[key] = node;
        SemanticElement *e = old_elements[key];
        // Programs can give an id to a different control once the old one has
        // gone, which is a new element as far as the platform knows
        if (e && [e->node[@"role"] isEqualToString:node[@"role"]]) {
            [node retain];
            [e->node release];
            e->node = node;
            elements[key] = e;
        } else elements[key] = [[[SemanticElement alloc] initWithTree:self node:node] autorelease];
    }
    for (SemanticElement *e in elements.objectEnumerator) {
        for (NSNumber *child in e->node[@"children"]) elements[child]->parent_id = [e->node[@"id"] unsignedIntValue];
    }
    NSMutableSet<NSNumber *> *now_shown = [NSMutableSet set];
    NSMutableArray<NSNumber *> *visit = [NSMutableArray arrayWithObject:data[@"root"]];
    while (visit.count) {
        NSNumber *key = [[visit.lastObject retain] autorelease];
        [visit removeLastObject];
        NSDictionary *node = nodes[key];
        if (!node) continue;
        [now_shown addObject:key];
        if (node[@"children"]) [visit addObjectsFromArray:node[@"children"]];
    }
    if (![now_shown isEqualToSet:shown]) layout_changed = true;
    [shown release];
    shown = [now_shown copy];

    for (NSNumber *key in old_elements) {
        SemanticElement *e = old_elements[key];
        if (elements[key] == e) continue;
        NSAccessibilityPostNotification(e, NSAccessibilityUIElementDestroyedNotification);
        e->tree = nil;
        if (e == reached) {
            reached = nil;
            scrolled_to_reached = false;
        }
        layout_changed = true;
    }
    SemanticElement *scrolled_in = nil;
    SemanticElement *focus = [self focused], *item = focus ? [self activeItemOf:focus->node] : nil;
    SemanticElement *suggested = [self followTypingFrom:old_focus item:old_item nodes:old_nodes] ? item : nil;
    [self updateNewHeaders];
    void (^report_selection)(SemanticElement *) = ^(SemanticElement *e) {
        // VoiceOver would say the first cell of the row and then the row, which has the focus
        if (focus && focus != old_focus && role_is(focus->node, @"row") && [e hasNamedRows] && [[e rowElements] containsObject:focus]) return;
        NSAccessibilityPostNotification(
            e, has_rows(e->node) ? NSAccessibilitySelectedRowsChangedNotification : NSAccessibilitySelectedChildrenChangedNotification);
    };
    if (told_element != focus || !window_has_keyboard(window_id)) [self setToldElement:nil node:nil];
    for (NSNumber *key in elements) {
        SemanticElement *e = elements[key];
        NSDictionary *before = old_nodes[key], *now = e->node;
        if (old_elements[key] != e) {
            layout_changed = true;
            continue;
        }
        // The name can be in other nodes
        if (is_renamed(before, old_nodes, now, nodes)) NSAccessibilityPostNotification(e, NSAccessibilityTitleChangedNotification);
        if (before == now || [before isEqual:now]) {
            // The selected state is in the children
            if (selection_changed(before, old_nodes, now, nodes, suggested)) report_selection(e);
            continue;
        }
        if (!same(before[@"children"], now[@"children"])) layout_changed = true;
        [self reportTextOf:e from:before isLeft:e == old_focus && e != focus];
        // So that VoiceOver's cursor goes along. Only for the element that it is likely
        // to be on, because everything moves when a program scrolls.
        NSArray<NSNumber *> *old_bounds = before[@"bounds"], *bounds = now[@"bounds"];
        if (e == focus && e == old_focus && old_bounds && bounds && ![old_bounds isEqual:bounds]) {
            NSAccessibilityPostNotification(e, NSAccessibilityMovedNotification);
            if (!same(old_bounds[2], bounds[2]) || !same(old_bounds[3], bounds[3])) NSAccessibilityPostNotification(e, NSAccessibilityResizedNotification);
        } else if (e == reached && scrolled_to_reached && !same(old_bounds, bounds)) {
            // It may not have had a place before
            NSAccessibilityPostNotification(e, NSAccessibilityMovedNotification);
            NSAccessibilityPostNotification(e, NSAccessibilityResizedNotification);
            scrolled_in = e;
        }
        // What is in a field was rejected, or isn't any more, and something started or
        // stopped loading: kAXInvalidStatusChangedNotification and
        // kAXElementBusyChangedNotification, which browsers post
        if (flag(before, @"invalid") != flag(now, @"invalid")) NSAccessibilityPostNotification(e, @"AXInvalidStatusChanged");
        if (flag(before, @"busy") != flag(now, @"busy")) NSAccessibilityPostNotification(e, @"AXElementBusyChanged");
        if (now[@"expanded"] && !same(before[@"expanded"], now[@"expanded"])) {
            // As in browsers: this one for a button that shows or hides something,
            // and others for rows
            NSString *change = @"AXExpandedChanged"; // kAXExpandedChangedNotification
            if (role_is(now, @"treeitem") || role_is(now, @"row"))
                change = flag(now, @"expanded") ? NSAccessibilityRowExpandedNotification : NSAccessibilityRowCollapsedNotification;
            NSAccessibilityPostNotification(e, change);
        }
        if (selection_changed(before, old_nodes, now, nodes, suggested)) report_selection(e);
    }

    // The focus stays in the field, where the user is typing, so this is how
    // browsers say that another item is current. After typing, VoiceOver would
    // start on the item and then cut it off to echo the letter, so it is announced
    // instead.
    if (item && item != old_item && !suggested && window_has_keyboard(window_id))
        NSAccessibilityPostNotification(focus, NSAccessibilitySelectedChildrenChangedNotification);

    const bool has_keyboard_now = window_has_keyboard(window_id);
    if (!is_first && focus != old_focus && has_keyboard_now) focus_moves++;
    if (focus != old_focus) arrived_at = time_now();
    // What was already there when the program appeared is not news
    const bool changed = !is_first && [self holdChangesFrom:old_live_text];
    NSMutableArray<NSString *> *words = [NSMutableArray arrayWithArray:opening ? opening : @[]];
    NSString *message = problem;
    NSDictionary *before = focus && focus == old_focus ? old_nodes[focus->node[@"id"]] : nil;
    if (before) {
        // VoiceOver says the other states by itself
        const bool is_row_checked = checked_word(focus->node) && !same(before[@"checked"], focus->node[@"checked"]);
        if (!has_same_state(before, focus->node) && !is_row_checked) spoke_at = time_now();
        // VoiceOver says nothing by itself when the focused element becomes invalid or busy
        NSString *opened = opening_word(before, focus->node), *wrong = problem_words(before, focus->node);
        if (opened.length) [words addObject:opened];
        if (wrong.length) [words addObject:wrong];
        // What is wrong is in the description. It comes with a new name anyway.
        NSString *description = [self descriptionOf:focus->node];
        if (flag(focus->node, @"invalid") && !same(description, old_description) && same([self nameOf:focus->node], old_name)) message = description;
        const bool has_new_description = !same(description, old_description) && same([self nameOf:focus->node], old_name);
        NSString *text = [self answerOf:focus from:before describedAs:has_new_description ? description : nil];
        if (text) [self setAnswer:text];
    }
    [self setOpening:words problem:message requests:requests ? [requests arrayByAddingObjectsFromArray:announcements] : announcements];
    [self introduceFrom:old_focus hadItem:had_item || suggested dialogs:old_dialogs place:old_place named:old_place_name];
    [self announceRenames];
    const bool ticked = before && !same(before[@"checked"], focus->node[@"checked"]);
    // What a live region says is announced anyway
    const bool has_new_item = item && item != old_item && ![self isLive:item];
    [self planNews:changed arrived:focus && focus != old_focus && has_keyboard_now waitsForItem:ticked || has_new_item];
    // VoiceOver looks again at where things are, and so where its outline goes
    NSView *view = scrolled_in ? view_for(window_id) : nil;
    if (!view) return layout_changed;
    NSAccessibilityPostNotificationWithUserInfo(view, NSAccessibilityLayoutChangedNotification, @{NSAccessibilityUIElementsKey : @[ scrolled_in ]});
    return false;
}
// }}}

@end

@implementation SemanticElement

- (instancetype)initWithTree:(SemanticTree *)t node:(NSDictionary *)n {
    if ((self = [super init])) {
        tree = t;
        node = [n retain];
    }
    return self;
}

- (void)dealloc {
    [node release];
    [super dealloc];
}

- (bool)accepts:(NSString *)action {
    return tree && [tree node:node accepts:action];
}

- (BOOL)perform:(NSString *)action with:(NSDictionary *)args {
    return [self accepts:action] && [tree perform:action with:args on:node];
}

- (NSArray<SemanticElement *> *)childElements {
    return tree ? [tree childrenOf:node] : @[];
}

- (bool)isRoot {
    return tree && [tree root] == self;
}

// Structure {{{
- (BOOL)isAccessibilityElement {
    return YES;
}

- (NSAccessibilityRole)accessibilityRole {
    // VoiceOver takes the items of a combo box for completions of what is in it,
    // and cuts off the one that was chosen: "Bl" for "Blueberry". It does not if
    // this is a text field while the user is in the list. While they type it has
    // to be a combo box, or VoiceOver misses letters.
    if (is_editable_combobox(node)) {
        SemanticElement *focus = [tree focused];
        if (focus && is_item(focus->node)) return NSAccessibilityTextFieldRole;
    }
    // In a table, VoiceOver outlines the cell whose column has the number of the
    // focused row, or the whole table. In an outline it is the row, which it still
    // calls a table row.
    if ([self hasNamedRows]) return NSAccessibilityOutlineRole;
    return platform_role(node)[0];
}

// Whether this is a table with rows that have names, so that the user goes from
// row to row and not from cell to cell
- (bool)hasNamedRows {
    if (!is_table(node)) return false;
    for (SemanticElement *e in [self rowElements]) {
        if (role_is(e->node, @"row") && [e->node[@"label"] length]) return true;
    }
    return false;
}

- (NSAccessibilitySubrole)accessibilitySubrole {
    NSArray *r = platform_role(node);
    return r.count > 1 ? r[1] : nil;
}

- (NSString *)accessibilityRoleDescription {
    // The platform only knows a window by this name, and calls this a group
    if (is_dialog(node)) return NSAccessibilityRoleDescription(NSAccessibilityWindowRole, NSAccessibilityDialogSubrole);
    if (is_editable_combobox(node)) return NSAccessibilityRoleDescription(NSAccessibilityComboBoxRole, nil);
    if (is_settable(node)) return NSAccessibilityRoleDescription(role_is(node, @"scrollbar") ? NSAccessibilityScrollBarRole : NSAccessibilitySplitterRole, nil);
    return NSAccessibilityRoleDescription([self accessibilityRole], [self accessibilitySubrole]);
}

// The parent in the tree that the program sent
- (SemanticElement *)sentParent {
    return !tree || [self isRoot] ? nil : tree->elements[@(parent_id)];
}

// Whether this is a row of an outline, or a group in one
- (bool)isInBranch {
    SemanticElement *e = self;
    while (e && is_row_group(e->node) && ![e isRoot]) e = [e sentParent];
    return e && role_is(e->node, @"treeitem");
}

// The rows of an outline that this one is inside of, innermost first
- (NSArray<SemanticElement *> *)rowsOutside {
    NSMutableArray *ans = [NSMutableArray array];
    if (!role_is(node, @"treeitem")) return ans;
    for (SemanticElement *e = [self sentParent]; e && [e isInBranch]; e = [e sentParent]) {
        if (role_is(e->node, @"treeitem")) [ans addObject:e];
    }
    return ans;
}

// The rows inside a row of an outline, at any depth. They may be in a group.
- (NSArray<SemanticElement *> *)branch {
    NSMutableArray *ans = [NSMutableArray array];
    for (SemanticElement *e in [self childElements]) {
        const bool is_row = role_is(e->node, @"treeitem");
        if (is_row) [ans addObject:e];
        if (is_row || is_row_group(e->node)) [ans addObjectsFromArray:[e branch]];
    }
    return ans;
}

// A group that is only there to hold rows of an outline has nothing left in it
- (bool)isOnlyBranch {
    NSArray<SemanticElement *> *children = is_row_group(node) ? [self childElements] : @[];
    for (SemanticElement *e in children) {
        if (!role_is(e->node, @"treeitem") && ![e isOnlyBranch]) return false;
    }
    return children.count > 0;
}

// What is inside, with every row of an outline directly in the outline, as in
// the platform's own outlines and in a tree that is sent as a flat list.
// VoiceOver does not say that a row opens or closes if it is inside another row.
- (NSArray *)accessibilityChildren {
    const bool in_branch = [self isInBranch];
    NSMutableArray *ans = [NSMutableArray array];
    for (SemanticElement *e in [self childElements]) {
        const bool is_row = role_is(e->node, @"treeitem");
        if (in_branch && (is_row || [e isOnlyBranch])) continue;
        [ans addObject:e];
        if (is_row) [ans addObjectsFromArray:[e branch]];
    }
    return ans;
}

- (NSArray *)accessibilityVisibleChildren {
    return [self accessibilityChildren];
}

- (id)accessibilityParent {
    if (!tree) return nil;
    SemanticElement *outermost = [self rowsOutside].lastObject;
    if (!outermost) outermost = self;
    return [outermost isRoot] ? (id)view_for(tree->window_id) : (id)[outermost sentParent];
}

- (id)accessibilityWindow {
    return tree ? view_for(tree->window_id).window : nil;
}

- (id)accessibilityTopLevelUIElement {
    return [self accessibilityWindow];
}

- (NSRect)accessibilityFrame {
    return tree ? [tree frameOf:node] : NSZeroRect;
}

- (id)accessibilityHitTest:(NSPoint)point {
    id ans = [tree elementAt:point];
    return ans ? ans : self;
}
// }}}

// Contents {{{
- (NSString *)accessibilityLabel {
    // It can come from other elements
    NSString *others = node[@"label"] || !tree ? nil : [tree textOfNodes:node[@"labelled_by"]];
    if (!others.length) others = nil;
    if (![self isRoot]) return others ? with_text(node, others) : platform_label(node);
    // Says whose interface this is, so that a program cannot pass its own
    // controls off as those of the terminal
    NSString *name = tree->data[@"name"];
    NSString *label = node[@"label"] ? node[@"label"] : others;
    return !label || [label isEqualToString:name] ? name : [NSString stringWithFormat:@"%@, %@", name, label];
}

- (id)accessibilityValue {
    return platform_value(node);
}

- (bool)isMenuItem {
    return [[self accessibilityRole] isEqualToString:NSAccessibilityMenuItemRole];
}

// VoiceOver reads what is important here right after the name. It reads the
// help of an element seconds later, or never if the user goes on before that.
// In menus it reads neither at once, so there it is in the label.
- (NSArray<AXCustomContent *> *)accessibilityCustomContent {
    NSMutableArray<AXCustomContent *> *ans = [NSMutableArray array];
    if ([self isMenuItem]) return ans;
    NSString *headers = [tree newHeadersOf:node], *description = [tree descriptionOf:node], *place = [self placeInBranch];
    NSString *checked = checked_word(node), *states = problem_words(nil, node), *value = value_beside_state(node);
    for (NSString *text in @[ headers ? headers : @"", checked ? checked : @"", states ? states : @"", value ? value : @"", description ? description : @"", place ? place : @"" ]) {
        if (!text.length) continue;
        AXCustomContent *content = [AXCustomContent customContentWithLabel:@"" value:text];
        content.importance = AXCustomContentImportanceHigh;
        [ans addObject:content];
    }
    return ans;
}

// VoiceOver says which item it is of a list, but not which row of an outline,
// not even if it is told with the attributes below
- (NSString *)placeInBranch {
    NSUInteger i = 0;
    NSArray<SemanticElement *> *rows = role_is(node, @"treeitem") ? [self rowsAround:&i] : nil;
    if (!rows) return nil;
    if (node[@"pos"] && node[@"size"]) return [NSString stringWithFormat:@"%@ of %@", node[@"pos"], node[@"size"]];
    // The rows next to it, up to the ones that are less deep
    const NSInteger level = [self level];
    NSUInteger before = 0, after = 0;
    for (NSUInteger x = i; x-- > 0 && [rows[x] level] >= level;) before += [rows[x] level] == level;
    for (NSUInteger x = i + 1; x < rows.count && [rows[x] level] >= level; x++) after += [rows[x] level] == level;
    return [NSString stringWithFormat:@"%lu of %lu", (unsigned long)before + 1, (unsigned long)(before + 1 + after)];
}

- (void)setAccessibilityCustomContent:(NSArray<AXCustomContent *> *)content {
    (void)content;
}

// Browsers say this way which item it is of a list that is only partly there.
// Otherwise VoiceOver counts the ones that are. They and ordinary menus also
// say this way whether a menu item is checked.
//
// AppKit has no methods for the other three. There is no attribute for readonly:
// a field is read-only if its value can't be set.
- (NSArray *)accessibilityAttributeNames {
    NSArray *names = [[super accessibilityAttributeNames] arrayByAddingObjectsFromArray:@[ @"AXInvalid", @"AXElementBusy" ]];
    if (has_rows(node)) names = [names arrayByAddingObject:@"AXIsMultiSelectable"];
    if (node[@"has_popup"]) names = [names arrayByAddingObjectsFromArray:@[ @"AXHasPopup", @"AXPopupValue" ]];
    if (node[@"pos"] && node[@"size"]) names = [names arrayByAddingObjectsFromArray:@[ @"AXARIAPosInSet", @"AXARIASetSize" ]];
    return menu_item_mark(node) ? [names arrayByAddingObject:(NSString *)kAXMenuItemMarkCharAttribute] : names;
}

- (id)accessibilityAttributeValue:(NSAccessibilityAttributeName)attribute {
    if (node[@"pos"] && node[@"size"]) {
        if ([attribute isEqualToString:@"AXARIAPosInSet"]) return node[@"pos"];
        if ([attribute isEqualToString:@"AXARIASetSize"]) return node[@"size"];
    }
    if (node[@"has_popup"]) {
        if ([attribute isEqualToString:@"AXHasPopup"]) return @YES;
        if ([attribute isEqualToString:@"AXPopupValue"]) return node[@"has_popup"];
    }
    if ([attribute isEqualToString:(NSString *)kAXMenuItemMarkCharAttribute]) return menu_item_mark(node);
    if ([attribute isEqualToString:@"AXInvalid"]) return flag(node, @"invalid") ? @"true" : @"false";
    if ([attribute isEqualToString:@"AXElementBusy"]) return @(flag(node, @"busy"));
    if (has_rows(node) && [attribute isEqualToString:@"AXIsMultiSelectable"]) return @(flag(node, @"multiselectable"));
    return [super accessibilityAttributeValue:attribute];
}

// VoiceOver reads this beside the text, although it is only there to see in an empty field
- (NSString *)accessibilityPlaceholderValue {
    return [node[@"value"] length] ? nil : node[@"placeholder"];
}

- (BOOL)isAccessibilityEnabled {
    return !flag(node, @"disabled");
}

- (BOOL)isAccessibilityRequired {
    return flag(node, @"required");
}

- (BOOL)isAccessibilityProtectedContent {
    return flag(node, @"protected");
}

- (id)accessibilityMinValue {
    return node[@"min"];
}

- (id)accessibilityMaxValue {
    return node[@"max"];
}

- (NSAccessibilityOrientation)accessibilityOrientation {
    return orientation(node);
}

// How a number should be read out, such as "3 of 10 files". Without this,
// VoiceOver turns a number with a minimum and a maximum into a percentage: 7 out
// of 0 to 23 is "30.4 %". That is right for progress, but whoever sets a number
// has to hear the number.
- (NSString *)accessibilityValueDescription {
    NSNumber *num = node[@"num"];
    if (!num) return nil;
    if (node[@"value"]) return node[@"value"];
    return role_is(node, @"spinbutton") || role_is(node, @"slider") || is_settable(node) ? plain_number(num) : nil;
}
// }}}

// State {{{
- (BOOL)isAccessibilitySelected {
    return flag(node, @"selected");
}

- (NSArray *)accessibilitySelectedChildren {
    SemanticElement *item = [tree activeItemOf:node];
    if (item) return @[ item ];
    NSMutableArray *ans = [NSMutableArray array];
    for (SemanticElement *e in [self childElements]) {
        if (flag(e->node, @"selected")) [ans addObject:e];
    }
    return ans;
}

// The list that a search field filters, for example
- (NSArray *)accessibilityLinkedUIElements {
    NSMutableArray *ans = [NSMutableArray array];
    for (NSNumber *key in node[@"controls"]) {
        SemanticElement *e = tree ? tree->elements[key] : nil;
        if (e) [ans addObject:e];
    }
    return ans;
}

- (BOOL)isAccessibilityExpanded {
    return flag(node, @"expanded");
}

- (void)setAccessibilityExpanded:(BOOL)expanded {
    if (expanded != flag(node, @"expanded")) [self perform:expanded ? @"expand" : @"collapse" with:nil];
}

- (BOOL)isAccessibilityDisclosed {
    return flag(node, @"expanded");
}

- (void)setAccessibilityDisclosed:(BOOL)disclosed {
    [self setAccessibilityExpanded:disclosed];
}

// Programs count from one and the platform from zero
- (NSInteger)accessibilityDisclosureLevel {
    return MAX([self level] - 1, 0);
}

- (BOOL)isAccessibilityFocused {
    return tree && [tree focused] == self && window_has_keyboard(tree->window_id);
}

// VoiceOver does this as its cursor moves, which must not change anything in
// the program or which kitty window is active. What the user is reading should be on
// the screen, though.
- (void)setAccessibilityFocused:(BOOL)focused {
    if (!focused || !tree) return;
    [tree cursorReached:self];
    NSView *view = view_for(tree->window_id);
    if (view.window.firstResponder != view) [view.window makeFirstResponder:view];
}
// }}}

// Lists and tables {{{
- (NSArray<SemanticElement *> *)rowElements {
    // Rows can be grouped and the rows of an outline include those of its branches
    NSMutableArray *ans = [NSMutableArray array];
    for (SemanticElement *e in [self childElements]) {
        const bool is_branch = role_is(e->node, @"treeitem");
        if (is_branch || role_is(e->node, @"row") || role_is(e->node, @"option")) [ans addObject:e];
        if (is_branch || role_is(e->node, @"rowgroup") || role_is(e->node, @"group")) [ans addObjectsFromArray:[e rowElements]];
    }
    return ans;
}

- (NSArray *)accessibilityRows {
    return has_rows(node) ? [self rowElements] : nil;
}

- (NSArray *)accessibilityVisibleRows {
    return [self accessibilityRows];
}

// The row's place among the others of its tree. Programs may nest rows, or list
// them all and say how deep each one is.
- (NSArray<SemanticElement *> *)rowsAround:(NSUInteger *)index {
    if ((!node[@"level"] && !role_is(node, @"treeitem")) || !tree || [self isRoot]) return nil;
    SemanticElement *e = tree->elements[@(parent_id)];
    while (e && !has_rows(e->node)) e = [e isRoot] ? nil : tree->elements[@(e->parent_id)];
    NSArray *rows = [e rowElements];
    *index = rows ? [rows indexOfObjectIdenticalTo:self] : NSNotFound;
    return *index == NSNotFound ? nil : rows;
}

// A program that nests its rows does not have to say how deep they are
- (NSInteger)level {
    return node[@"level"] ? [node[@"level"] integerValue] : (NSInteger)[self rowsOutside].count + 1;
}

// Without these, VoiceOver says that an open folder has 0 items
- (id)accessibilityDisclosedRows {
    NSUInteger i = 0;
    NSArray<SemanticElement *> *rows = [self rowsAround:&i];
    if (!rows) return nil;
    const NSInteger level = [self level];
    NSMutableArray *ans = [NSMutableArray array];
    while (++i < rows.count && [rows[i] level] > level) {
        if ([rows[i] level] == level + 1) [ans addObject:rows[i]];
    }
    return ans;
}

- (id)accessibilityDisclosedByRow {
    NSUInteger i = 0;
    NSArray<SemanticElement *> *rows = [self rowsAround:&i];
    while (rows && i-- > 0) {
        if ([rows[i] level] < [self level]) return rows[i];
    }
    return nil;
}

- (NSArray *)accessibilitySelectedRows {
    if (!has_rows(node)) return nil;
    NSMutableArray *ans = [NSMutableArray array];
    for (SemanticElement *e in [self rowElements]) {
        if (flag(e->node, @"selected")) [ans addObject:e];
    }
    return ans;
}

- (NSInteger)accessibilityRowCount {
    if (node[@"rows"]) return [node[@"rows"] integerValue];
    return has_rows(node) ? (NSInteger)[self rowElements].count : 0;
}

- (NSInteger)accessibilityColumnCount {
    return [node[@"cols"] integerValue];
}

- (NSInteger)accessibilityIndex {
    if (node[@"row"]) return [node[@"row"] integerValue];
    NSUInteger i = 0;
    // VoiceOver says this number when a row opens or closes. The position is
    // only among the rows of the same folder.
    if (role_is(node, @"treeitem") && [self rowsAround:&i]) return (NSInteger)i;
    if ([node[@"pos"] integerValue] > 0) return [node[@"pos"] integerValue] - 1;
    if (!tree || [self isRoot]) return 0;
    i = [[tree->elements[@(parent_id)] childElements] indexOfObjectIdenticalTo:self];
    return i == NSNotFound ? 0 : (NSInteger)i;
}

// semantic_tree.py says where the cells of a table are, also those that the
// program gave no row or column
- (NSRange)accessibilityRowIndexRange {
    NSNumber *row = node[@"place"] ? node[@"place"][0] : node[@"row"];
    return NSMakeRange(row.unsignedIntegerValue, 1);
}

- (NSRange)accessibilityColumnIndexRange {
    NSNumber *col = node[@"place"] ? node[@"place"][1] : node[@"col"];
    return NSMakeRange(col.unsignedIntegerValue, 1);
}

// Browsers give the headers to a table and to each of its cells, and VoiceOver
// says those of a cell when its own cursor gets to another column or row. It
// does not when the focus does, so then they are in the custom content. A header
// is not its own.
- (NSArray<SemanticElement *> *)headers:(NSString *)kind for:(NSString *)role at:(NSUInteger)axis {
    NSMutableArray *ans = [NSMutableArray array];
    if (!tree || role_is(node, role)) return ans;
    NSDictionary *table = tree->data[@"tables"][[(is_table(node) ? node[@"id"] : node[@"table"]) stringValue]];
    for (NSNumber *key in is_table(node) ? table[@"cells"] : table[kind][[node[@"place"][axis] stringValue]]) {
        SemanticElement *e = tree->elements[key];
        if (e && role_is(e->node, role)) [ans addObject:e];
    }
    return ans;
}

- (NSArray *)accessibilityColumnHeaderUIElements {
    return [self headers:@"column_headers" for:@"columnheader" at:1];
}

- (NSArray *)accessibilityRowHeaderUIElements {
    return [self headers:@"row_headers" for:@"rowheader" at:0];
}

- (id)accessibilityCellForColumn:(NSInteger)column row:(NSInteger)row {
    if (!tree || !is_table(node)) return nil;
    for (NSNumber *key in tree->data[@"tables"][[node[@"id"] stringValue]][@"cells"]) {
        SemanticElement *e = tree->elements[key];
        if (e && [e->node[@"place"][0] integerValue] == row && [e->node[@"place"][1] integerValue] == column) return e;
    }
    return nil;
}
// }}}

// Text {{{
- (NSString *)text {
    NSString *ans = platform_text(node);
    return ans ? ans : @"";
}

- (NSInteger)accessibilityNumberOfCharacters {
    return [self text].length;
}

- (NSRange)accessibilityVisibleCharacterRange {
    return NSMakeRange(0, [self text].length);
}

- (NSRange)accessibilitySelectedTextRange {
    NSString *text = [self text];
    NSDictionary *sel = node[@"sel"];
    if (!sel) return NSMakeRange(text.length, 0);
    const NSUInteger a = utf16_offset([sel[@"anchor"] unsignedIntegerValue], text), b = utf16_offset([sel[@"focus"] unsignedIntegerValue], text);
    return NSMakeRange(MIN(a, b), MAX(a, b) - MIN(a, b));
}

- (void)setAccessibilitySelectedTextRange:(NSRange)range {
    NSString *text = [self text];
    [self perform:@"set_selection" with:@{@"anchor" : @(scalar_offset(range.location, text)), @"focus" : @(scalar_offset(NSMaxRange(range), text))}];
}

- (NSString *)accessibilityStringForRange:(NSRange)range {
    NSString *text = [self text];
    if (range.location > text.length || range.length > text.length - range.location) return nil;
    return [text substringWithRange:range];
}

- (NSAttributedString *)accessibilityAttributedStringForRange:(NSRange)range {
    NSString *text = [self accessibilityStringForRange:range];
    return text ? [[[NSAttributedString alloc] initWithString:text] autorelease] : nil;
}

- (NSString *)accessibilitySelectedText {
    return has_caret(node) ? [self accessibilityStringForRange:[self accessibilitySelectedTextRange]] : nil;
}

- (NSInteger)accessibilityInsertionPointLineNumber {
    return line_at([self accessibilitySelectedTextRange].location, [self text]);
}

- (NSInteger)accessibilityLineForIndex:(NSInteger)index {
    return line_at(MAX(index, 0), [self text]);
}

- (NSRange)accessibilityRangeForLine:(NSInteger)line {
    NSArray<NSValue *> *lines = lines_in([self text]);
    return line >= 0 && line < (NSInteger)lines.count ? lines[line].rangeValue : NSMakeRange(NSNotFound, 0);
}

// Programs only say where the whole control is
- (NSRect)accessibilityFrameForRange:(NSRange)range {
    (void)range;
    return [self accessibilityFrame];
}

- (void)setAccessibilityValue:(id)value {
    if ([value isKindOfClass:[NSString class]]) [self perform:@"set_value" with:@{@"value" : value}];
    else if ([value isKindOfClass:[NSNumber class]]) [self perform:@"set_value" with:@{@"num" : value}];
}
// }}}

// Actions {{{
// A press is also how to get into something that can only take the focus, such
// as a text field. Browsers do the same. VoiceOver's cursor alone does not move
// the program's focus.
- (NSString *)pressAction {
    return ![self accepts:@"click"] && [self accepts:@"focus"] ? @"focus" : @"click";
}

- (BOOL)accessibilityPerformPress {
    return [self perform:[self pressAction] with:nil];
}

- (BOOL)accessibilityPerformPick {
    return [self perform:@"click" with:nil];
}

- (BOOL)accessibilityPerformIncrement {
    return [self perform:@"increment" with:nil];
}

- (BOOL)accessibilityPerformDecrement {
    return [self perform:@"decrement" with:nil];
}

- (BOOL)accessibilityPerformShowMenu {
    return [self perform:@"show_context_menu" with:nil];
}

- (BOOL)accessibilityPerformCancel {
    return [self perform:@"dismiss" with:nil];
}

// Browsers offer AXScrollToVisible on everything that can be scrolled to. AppKit only
// knows it by the old way to list actions, which NSAccessibilityElement does not have. An
// element that has that loses all its other actions, so it is only for those without any,
// such as text. VoiceOver's cursor scrolls to the others too.
- (BOOL)respondsToSelector:(SEL)s {
    if (s == @selector(accessibilityActionNames) || s == @selector(accessibilityPerformAction:) || s == @selector(accessibilityActionDescription:))
        return [self accepts:@"scroll_into_view"] && [node[@"actions"] count] == 1 && ![node[@"custom_actions"] count];
    return [super respondsToSelector:s];
}

- (NSArray<NSAccessibilityActionName> *)accessibilityActionNames {
    return @[ @"AXScrollToVisible" ];
}

- (NSString *)accessibilityActionDescription:(NSAccessibilityActionName)action {
    return @"scroll to visible";
}

- (void)accessibilityPerformAction:(NSAccessibilityActionName)action {
    if ([action isEqualToString:@"AXScrollToVisible"]) [tree scrollTo:self];
}

- (NSArray<NSAccessibilityCustomAction *> *)accessibilityCustomActions {
    if (!tree || flag(node, @"disabled") || !flag(tree->data, @"numeric_actions")) return nil;
    NSMutableArray *ans = [NSMutableArray array];
    __block SemanticElement *me = self; // not retained, the actions are only used while the element exists
#define add(title, expr)                                                                                                                      \
    [ans addObject:[[[NSAccessibilityCustomAction alloc] initWithName:title handler:^BOOL { return me->tree ? (expr) : NO; }] autorelease]]
    for (NSDictionary *action in node[@"custom_actions"]) {
        NSNumber *action_id = action[@"id"];
        add(action[@"label"], [me->tree perform:@"custom" with:@{@"id" : action_id} on:me->node]);
    }
    if ([self accepts:@"scroll_up"]) add(@"Scroll Up", [me perform:@"scroll_up" with:nil]);
    if ([self accepts:@"scroll_down"]) add(@"Scroll Down", [me perform:@"scroll_down" with:nil]);
#undef add
    return ans.count ? ans : nil;
}

// The old way to ask, which is the one that the questions of assistive technology
// go through. It says yes to everything otherwise, and VoiceOver then calls a
// text that can only be read "edit text". The user can type in a text field even
// if the program does not let assistive technology change its text or its caret.
// As in browsers, both count as settable then, or VoiceOver says nothing when the
// caret moves.
- (BOOL)accessibilityIsAttributeSettable:(NSAccessibilityAttributeName)attribute {
    if ([attribute isEqualToString:NSAccessibilityValueAttribute]) return [self accepts:@"set_value"] || is_editable(node);
    if ([attribute isEqualToString:NSAccessibilitySelectedTextRangeAttribute]) return [self accepts:@"set_selection"] || is_editable(node);
    // There is nothing to ask above this: NSAccessibilityElement does not have this method
    // AppKit would ask this method again
    if ([attribute isEqualToString:NSAccessibilityFocusedAttribute]) return YES;
    if ([attribute isEqualToString:NSAccessibilityExpandedAttribute] || [attribute isEqualToString:NSAccessibilityDisclosingAttribute])
        return [self isAccessibilitySelectorAllowed:@selector(setAccessibilityExpanded:)];
    return NO;
}

// Only offer what the program would act on
- (BOOL)isAccessibilitySelectorAllowed:(SEL)s {
#define S(x) (s == @selector(x))
    if (S(accessibilityPerformPress)) return [self accepts:[self pressAction]];
    if (S(accessibilityPerformPick)) return [self accepts:@"click"] && [[self accessibilityRole] isEqualToString:NSAccessibilityMenuItemRole];
    if (S(accessibilityPerformIncrement)) return [self accepts:@"increment"];
    if (S(accessibilityPerformDecrement)) return [self accepts:@"decrement"];
    if (S(accessibilityPerformShowMenu)) return [self accepts:@"show_context_menu"];
    if (S(accessibilityPerformCancel)) return [self accepts:@"dismiss"];
    if (S(accessibilityPerformConfirm) || S(accessibilityPerformDelete) || S(accessibilityPerformRaise) || S(accessibilityPerformShowAlternateUI) ||
        S(accessibilityPerformShowDefaultUI) || S(setAccessibilitySelected:))
        return NO;
    if (S(accessibilityOrientation)) return orientation(node) != NSAccessibilityOrientationUnknown;
    if (S(setAccessibilityValue:)) return [self accepts:@"set_value"];
    if (S(setAccessibilitySelectedTextRange:)) return [self accepts:@"set_selection"];
    if (S(setAccessibilityExpanded:) || S(setAccessibilityDisclosed:)) return [self accepts:@"expand"] || [self accepts:@"collapse"];
    if (S(isAccessibilityExpanded) || S(isAccessibilityDisclosed)) return node[@"expanded"] != nil;
    if (S(isAccessibilitySelected)) return node[@"selected"] != nil;
    if (S(accessibilityDisclosureLevel) || S(accessibilityDisclosedRows) || S(accessibilityDisclosedByRow)) return node[@"level"] != nil || role_is(node, @"treeitem");
    if (S(accessibilityRows) || S(accessibilityVisibleRows) || S(accessibilitySelectedRows) || S(accessibilityRowCount)) return has_rows(node);
    if (S(accessibilityColumnCount)) return node[@"cols"] != nil;
    if (S(accessibilityRowIndexRange) || S(accessibilityColumnIndexRange)) return [[self accessibilityRole] isEqualToString:NSAccessibilityCellRole];
    if (S(accessibilityColumnHeaderUIElements)) return [self accessibilityColumnHeaderUIElements].count > 0;
    if (S(accessibilityRowHeaderUIElements)) return [self accessibilityRowHeaderUIElements].count > 0;
    if (S(accessibilityCellForColumn:row:)) return is_table(node);
    if (S(accessibilitySelectedTextRange) || S(accessibilitySelectedText) || S(accessibilityInsertionPointLineNumber) ||
        S(accessibilityNumberOfCharacters) || S(accessibilityVisibleCharacterRange) || S(accessibilityStringForRange:) ||
        S(accessibilityAttributedStringForRange:) || S(accessibilityLineForIndex:) || S(accessibilityRangeForLine:) || S(accessibilityFrameForRange:))
        return has_caret(node) && !flag(node, @"protected");
    return [super isAccessibilitySelectorAllowed:s];
#undef S
}
// }}}

@end

// The trees of the windows that can be seen in an OS window
static NSArray<SemanticTree *> *
visible_trees(OSWindow *osw) {
    NSMutableArray *ans = [NSMutableArray array];
    if (!trees.count || !osw || osw->active_tab >= osw->num_tabs) return ans;
    Tab *tab = osw->tabs + osw->active_tab;
    for (unsigned i = 0; i < tab->num_windows; i++) {
        SemanticTree *t = tab->windows[i].visible ? trees[@(tab->windows[i].id)] : nil;
        if (t) [ans addObject:t];
    }
    return ans;
}

static SemanticTree *
active_tree(OSWindow *osw) {
    Window *w = trees.count ? active_window_in(osw) : NULL;
    return w ? trees[@(w->id)] : nil;
}

// Tell assistive technology when different trees are visible, or the focus is somewhere else
static void
report_layout(bool layout_changed, id_type changed_window_id) {
    if (!reported_focus.count && !reported_roots.count && !trees.count) return;
    OSWindow *changed_in = layout_changed ? os_window_for_kitty_window(changed_window_id) : NULL;
    NSMutableSet *alive = [NSMutableSet set];
    for (size_t i = 0; i < global_state.num_os_windows; i++) {
        OSWindow *osw = global_state.os_windows + i;
        if (!osw->handle) continue;
        NSNumber *key = @(osw->id);
        [alive addObject:key];
        NSView *view = (NSView *)glfwGetCocoaView(osw->handle);
        NSMutableArray *roots = [NSMutableArray array];
        for (SemanticTree *t in visible_trees(osw)) [roots addObject:@(t->window_id)];
        NSArray *old_roots = reported_roots[key];
        if (osw == changed_in || (old_roots ? ![old_roots isEqualToArray:roots] : roots.count > 0))
            NSAccessibilityPostNotification(view, NSAccessibilityLayoutChangedNotification);
        if (roots.count) reported_roots[key] = roots;
        else [reported_roots removeObjectForKey:key];

        if (!has_keyboard(osw)) {
            [reported_focus removeObjectForKey:key];
            continue;
        }
        SemanticElement *focus = [active_tree(osw) focused];
        if (focus != reported_focus[key]) NSAccessibilityPostNotification(focus ? (id)focus : (id)view, NSAccessibilityFocusedUIElementChangedNotification);
        if (focus) reported_focus[key] = focus;
        else [reported_focus removeObjectForKey:key];
    }
    for (NSNumber *key in reported_roots.allKeys) {
        if (![alive containsObject:key]) [reported_roots removeObjectForKey:key];
    }
    for (NSNumber *key in reported_focus.allKeys) {
        if (![alive containsObject:key]) [reported_focus removeObjectForKey:key];
    }
}

static bool
trees_are_wanted(void) {
    return was_queried || [[NSWorkspace sharedWorkspace] isVoiceOverEnabled];
}

static void
wanted_changed(void) {
    if (!global_state.boss) return; // windows ask when they are created
    RAII_PyObject(ret, PyObject_CallMethod(global_state.boss, "set_semantic_trees_wanted", "O", trees_are_wanted() ? Py_True : Py_False));
    if (!ret) PyErr_Print();
}

// People skim with the arrow keys, and hear the beginning of every line, so moves
// of the caret that come after one never wait
void
cocoa_accessibility_key_pressed(int native_key) {
    switch (native_key) {
        case kVK_Home: case kVK_PageUp: case kVK_End: case kVK_PageDown:
        case kVK_LeftArrow: case kVK_RightArrow: case kVK_DownArrow: case kVK_UpArrow:
            last_key = KEY_MOVES;
            break;
        case kVK_Return: case kVK_Tab: case kVK_Delete: case kVK_ANSI_KeypadEnter: case kVK_ForwardDelete:
            last_key = KEY_EDITS;
            break;
        default:
            last_key = KEY_OTHER;
            break;
    }
}

void *
cocoa_accessibility_query(GLFWwindow *handle, GLFWcocoaaccessibilityquery query, double x, double y) {
    COCOA_GUARD_BEGIN;
    if (query == GLFW_ACCESSIBILITY_CHILDREN && !was_queried) {
        // Things other than VoiceOver can want trees too, and the only sign of
        // it is that they ask what is in the view. Nothing says when they are done.
        was_queried = true;
        dispatch_async(dispatch_get_main_queue(), ^{ wanted_changed(); });
    }
    if (!trees.count) return nil;
    OSWindow *osw = NULL;
    for (size_t i = 0; i < global_state.num_os_windows; i++) {
        if (global_state.os_windows[i].handle == handle) osw = global_state.os_windows + i;
    }
    if (!osw) return nil;
    SemanticTree *active = active_tree(osw);
    switch (query) {
        case GLFW_ACCESSIBILITY_CHILDREN: {
            NSMutableArray *ans = [NSMutableArray array];
            for (SemanticTree *t in visible_trees(osw)) {
                if ([t root]) [ans addObject:[t root]];
            }
            return ans.count ? ans : nil;
        }
        case GLFW_ACCESSIBILITY_FOCUSED_ELEMENT: return [active focused];
        case GLFW_ACCESSIBILITY_ELEMENT_AT_POINT:
            for (SemanticTree *t in visible_trees(osw).reverseObjectEnumerator) {
                SemanticElement *e = [t elementAt:NSMakePoint(x, y)];
                if (e) return e;
            }
            return nil;
        case GLFW_ACCESSIBILITY_REPLACEMENT: return active && flag(active->data, @"replace") ? active : nil;
    }
    return nil;
    COCOA_GUARD_END(nil);
}

@interface SemanticTreeObserver : NSObject
@end

@implementation SemanticTreeObserver
- (void)observeValueForKeyPath:(NSString *)path ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    (void)path, (void)object, (void)change, (void)context;
    dispatch_async(dispatch_get_main_queue(), ^{ wanted_changed(); });
}
@end

static PyObject *
cocoa_semantic_trees_wanted(PyObject *self UNUSED, PyObject *args UNUSED) {
    COCOA_GUARD_BEGIN;
    static SemanticTreeObserver *observer = nil;
    if (!observer) {
        observer = [[SemanticTreeObserver alloc] init];
        [[NSWorkspace sharedWorkspace] addObserver:observer forKeyPath:@"voiceOverEnabled" options:0 context:NULL];
    }
    if (trees_are_wanted()) Py_RETURN_TRUE;
    Py_RETURN_FALSE;
    COCOA_PY_GUARD_END(NULL);
}

static PyObject *
cocoa_update_semantic_tree(PyObject *self UNUSED, PyObject *args) {
    unsigned long long window_id;
    const char *json, *announcements_json;
    Py_ssize_t sz, announcements_sz;
    if (!PyArg_ParseTuple(args, "Ky#y#", &window_id, &json, &sz, &announcements_json, &announcements_sz)) return NULL;
    COCOA_GUARD_BEGIN;
    @autoreleasepool {
        NSNumber *key = @(window_id);
        bool layout_changed = false;
        NSArray *announcements = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:announcements_json length:announcements_sz] options:0 error:nil];
        if (![announcements isKindOfClass:[NSArray class]]) {
            PyErr_SetString(PyExc_ValueError, "Announcements are not valid JSON");
            return NULL;
        }
        if (sz) {
            NSDictionary *data = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:json length:sz] options:0 error:nil];
            if (![data isKindOfClass:[NSDictionary class]]) {
                PyErr_SetString(PyExc_ValueError, "Semantic tree is not valid JSON");
                return NULL;
            }
            SemanticTree *tree = trees[key];
            if (!tree) {
                tree = [[[SemanticTree alloc] initWithWindow:window_id] autorelease];
                trees[key] = tree;
            }
            layout_changed = [tree update:data announcing:announcements];
        } else {
            // There is nothing for them to wait for
            SemanticTree *none = [[[SemanticTree alloc] initWithWindow:window_id] autorelease];
            [none setOpening:nil problem:nil requests:announcements];
            [none sayNews:true];
        }
        if (!sz && trees[key]) {
            for (SemanticElement *e in trees[key]->elements.objectEnumerator) {
                NSAccessibilityPostNotification(e, NSAccessibilityUIElementDestroyedNotification);
            }
            [trees removeObjectForKey:key];
            layout_changed = true;
        } else if (!sz) Py_RETURN_NONE;
        report_layout(layout_changed, window_id);
    }
    Py_RETURN_NONE;
    COCOA_PY_GUARD_END(NULL);
}

static PyObject *
cocoa_semantic_tree_layout_changed(PyObject *self UNUSED, PyObject *args UNUSED) {
    COCOA_GUARD_BEGIN;
    if (!layout_check_pending && (trees.count || reported_roots.count)) {
        layout_check_pending = true;
        // The state of the tabs and windows is still being changed
        dispatch_async(dispatch_get_main_queue(), ^{
          layout_check_pending = false;
          report_layout(false, 0);
        });
    }
    Py_RETURN_NONE;
    COCOA_PY_GUARD_END(NULL);
}

static PyMethodDef module_methods[] = {
    {"cocoa_semantic_trees_wanted", cocoa_semantic_trees_wanted, METH_NOARGS, ""},
    {"cocoa_update_semantic_tree", cocoa_update_semantic_tree, METH_VARARGS, ""},
    {"cocoa_semantic_tree_layout_changed", cocoa_semantic_tree_layout_changed, METH_NOARGS, ""},
    {NULL, NULL, 0, NULL} /* Sentinel */
};

bool
init_cocoa_accessibility(PyObject *module) {
    trees = [[NSMutableDictionary alloc] init];
    reported_focus = [[NSMutableDictionary alloc] init];
    reported_roots = [[NSMutableDictionary alloc] init];
    return PyModule_AddFunctions(module, module_methods) == 0;
}
