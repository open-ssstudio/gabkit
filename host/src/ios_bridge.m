// UIKit calls the host needs and SDL does not offer on iOS: the on-screen keyboard's height, the share sheet and haptic feedback.
// Built into the SDL library of an iOS app (host/build.zig); keyboard.zig, share.zig and haptics_ios.zig declare these functions.
// Every UIKit object is touched on the main queue. The frame callbacks of an SDL iOS app already run there, so the calls from the
// frame thread are direct; the `gk-haptics` worker only enqueues.
#import <UIKit/UIKit.h>
#import <stdatomic.h>

// ------------------------------------------------------------------------------------------------------------------ window

// The window the game draws in: the key window of the foreground scene, else the first window.
static UIWindow *gk_key_window(void) {
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] || scene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if (candidate.isKeyWindow) window = candidate;
        }
    }
    if (window == nil) window = UIApplication.sharedApplication.windows.firstObject;
    return window;
}

// ---------------------------------------------------------------------------------------------------------------- keyboard

// The visible keyboard height in points, measured from the bottom of the window. Written on the main queue by the keyboard
// notifications, read from any thread.
static _Atomic(float) gk_keyboard_points = 0;

static void gk_keyboard_frame(NSNotification *note) {
    NSValue *value = note.userInfo[UIKeyboardFrameEndUserInfoKey];
    UIWindow *window = gk_key_window();
    float height = 0;
    if (value != nil && window != nil) {
        // The end frame is in the screen's coordinates, which follow the interface orientation. Only the part that covers the
        // window counts, and only when it reaches the window's bottom: a floating keyboard (iPad) does not cover the content.
        CGRect end = value.CGRectValue;
        if (!CGRectIsEmpty(end)) {
            CGRect inWindow = [window convertRect:end fromCoordinateSpace:UIScreen.mainScreen.coordinateSpace];
            CGRect covered = CGRectIntersection(inWindow, window.bounds);
            if (!CGRectIsNull(covered) && CGRectGetMaxY(covered) >= CGRectGetMaxY(window.bounds) - 0.5) height = (float)CGRectGetHeight(covered);
        }
    }
    atomic_store(&gk_keyboard_points, height);
}

// Observers are registered when the library loads, before any text input can show a keyboard: the show notification is posted
// during the call that starts text input, so a later registration would miss the first one.
__attribute__((constructor)) static void gk_keyboard_observe(void) {
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:UIKeyboardWillChangeFrameNotification object:nil queue:nil usingBlock:^(NSNotification *note) { gk_keyboard_frame(note); }];
    [center addObserverForName:UIKeyboardWillHideNotification object:nil queue:nil usingBlock:^(NSNotification *note) { atomic_store(&gk_keyboard_points, 0); }];
}

/// The keyboard's height in points, 0 when it is hidden.
float gk_ios_keyboard_points(void) {
    return atomic_load(&gk_keyboard_points);
}

// -------------------------------------------------------------------------------------------------------------------- share

// Supplies the title as the subject of mail-like targets; the body is the item itself.
@interface GKShareItem : NSObject <UIActivityItemSource>
@property(nonatomic, copy) NSString *title;
@property(nonatomic, copy) NSString *body;
@end

@implementation GKShareItem
- (id)activityViewControllerPlaceholderItem:(UIActivityViewController *)controller { return self.body; }
- (id)activityViewController:(UIActivityViewController *)controller itemForActivityType:(UIActivityType)type { return self.body; }
- (NSString *)activityViewController:(UIActivityViewController *)controller subjectForActivityType:(UIActivityType)type { return self.title; }
@end

static UIViewController *gk_top_controller(void) {
    UIViewController *top = gk_key_window().rootViewController;
    while (top.presentedViewController != nil) top = top.presentedViewController;
    return top;
}

/// Presents the system share sheet with `body` (UTF-8, `title` as the subject). Returns 1 once the sheet is presented or queued, 0
/// when there is no view controller to present from.
int gk_ios_share_text(const char *title, size_t title_len, const char *body, size_t body_len) {
    GKShareItem *item = [GKShareItem new];
    // Zig has checked the bytes are UTF-8; a nil here (bytes UTF-8 cannot decode) is still a refusal, never an empty share.
    NSString *title_string = [[NSString alloc] initWithBytes:title length:title_len encoding:NSUTF8StringEncoding];
    NSString *body_string = [[NSString alloc] initWithBytes:body length:body_len encoding:NSUTF8StringEncoding];
    if (title_string == nil || body_string == nil) return 0;
    item.title = title_string;
    item.body = body_string;
    void (^present)(void) = ^{
        UIViewController *top = gk_top_controller();
        if (top == nil) return;
        UIActivityViewController *sheet = [[UIActivityViewController alloc] initWithActivityItems:@[ item ] applicationActivities:nil];
        // On an iPad the sheet is a popover and needs an anchor: the middle of the screen, no arrow.
        UIPopoverPresentationController *popover = sheet.popoverPresentationController;
        if (popover != nil) {
            popover.sourceView = top.view;
            popover.sourceRect = CGRectMake(CGRectGetMidX(top.view.bounds), CGRectGetMidY(top.view.bounds), 0, 0);
            popover.permittedArrowDirections = 0;
        }
        [top presentViewController:sheet animated:YES completion:nil];
    };
    if (NSThread.isMainThread) {
        if (gk_top_controller() == nil) return 0;
        present();
    } else {
        dispatch_async(dispatch_get_main_queue(), present);
    }
    return 1;
}

// ------------------------------------------------------------------------------------------------------------------ haptics

// The kinds haptics_ios.zig asks for.
enum {
    GK_HAPTIC_SELECTION = 0,
    GK_HAPTIC_LIGHT = 1,
    GK_HAPTIC_MEDIUM = 2,
    GK_HAPTIC_HEAVY = 3,
    GK_HAPTIC_DOUBLE = 4,
};

// One generator of each kind, made on first use and kept: the main queue is the only thread that touches them.
static UISelectionFeedbackGenerator *gk_selection_generator;
static UIImpactFeedbackGenerator *gk_impact_generators[3]; // light, medium, heavy

static void gk_impact(UIImpactFeedbackStyle style, float intensity) {
    UIImpactFeedbackGenerator *generator = gk_impact_generators[style];
    if (generator == nil) generator = gk_impact_generators[style] = [[UIImpactFeedbackGenerator alloc] initWithStyle:style];
    [generator prepare];
    if (intensity > 0 && intensity < 1) [generator impactOccurredWithIntensity:intensity];
    else [generator impactOccurred];
}

/// One feedback event, on the main queue. `intensity` is 0 for the style's own strength, else 0..1.
void gk_ios_haptic(int kind, float intensity) {
    dispatch_async(dispatch_get_main_queue(), ^{
        switch (kind) {
        case GK_HAPTIC_SELECTION: {
            if (gk_selection_generator == nil) gk_selection_generator = [UISelectionFeedbackGenerator new];
            [gk_selection_generator prepare];
            [gk_selection_generator selectionChanged];
            break;
        }
        case GK_HAPTIC_LIGHT: gk_impact(UIImpactFeedbackStyleLight, intensity); break;
        case GK_HAPTIC_HEAVY: gk_impact(UIImpactFeedbackStyleHeavy, intensity); break;
        case GK_HAPTIC_DOUBLE:
            gk_impact(UIImpactFeedbackStyleMedium, intensity);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 90 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ gk_impact(UIImpactFeedbackStyleMedium, intensity); });
            break;
        default: gk_impact(UIImpactFeedbackStyleMedium, intensity); break;
        }
    });
}
