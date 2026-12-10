// UIKit calls the host needs and SDL does not offer on iOS: the on-screen keyboard's height, the share sheet, haptic feedback, the Reduce Motion
// setting and local notifications. Built into the SDL library of an iOS app (host/build.zig); keyboard.zig, share.zig, haptics_ios.zig and notifications.zig
// declare these functions.
// Every UIKit object is touched on the main queue. The frame callbacks of an SDL iOS app already run there, so the calls from the
// frame thread are direct; the `gk-haptics` worker only enqueues.
#import <UIKit/UIKit.h>
#import <UserNotifications/UserNotifications.h>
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

// ------------------------------------------------------------------------------------------------------------- accessibility

// Reduce Motion (Settings, Accessibility, Motion). Read on the frame thread, which is the main queue on iOS, at start and on resume.
int gk_ios_reduce_motion(void) {
    return UIAccessibilityIsReduceMotionEnabled() ? 1 : 0;
}

// ---------------------------------------------------------------------------------------------------------------- notifications

// UNVERIFIED: written without a Mac (GKIT-116.12). It has not been compiled or run; the first iPhone build and the device check of
// docs/host.md "Local notifications" are its test.
//
// The permission is 0 until the player was asked, 1 when notifications may show (authorized, provisional or ephemeral), 2 when
// denied. It is written on a UserNotifications queue and read from any thread by notifications.zig each frame. A tap is a notification
// id the player opened the app from; the latest one waits for `gk_ios_notif_take_tap`. The game's notifications carry the identifier
// "gk.<id>"; everything else in the center belongs to someone else and is passed on to the delegate that was there before.
static _Atomic(int) gk_notif_permission = 0;
static _Atomic(bool) gk_notif_tap_waiting = false;
static _Atomic(uint32_t) gk_notif_tap_id = 0;

static NSString *const gk_notif_prefix = @"gk.";

static NSString *gk_notif_identifier(uint32_t id) {
    return [NSString stringWithFormat:@"%@%u", gk_notif_prefix, id];
}

// True and the id when the identifier is one of the game's.
static bool gk_notif_id_of(NSString *identifier, uint32_t *id) {
    if (![identifier hasPrefix:gk_notif_prefix]) return false;
    *id = (uint32_t)strtoul([identifier substringFromIndex:gk_notif_prefix.length].UTF8String, NULL, 10);
    return true;
}

static void gk_notif_refresh(void) {
    [UNUserNotificationCenter.currentNotificationCenter getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
        int state = 0;
        switch (settings.authorizationStatus) {
        case UNAuthorizationStatusNotDetermined: state = 0; break;
        case UNAuthorizationStatusDenied: state = 2; break;
        default: state = 1; break;
        }
        atomic_store(&gk_notif_permission, state);
    }];
}

// Taps and foreground delivery. The game is on screen when a notification arrives in the foreground, and Android shows it too, so it
// shows as a banner. A notification that is not the game's goes to the delegate that was set before this one, when there was one.
@interface GKNotificationDelegate : NSObject <UNUserNotificationCenterDelegate>
@property(nonatomic, weak) id<UNUserNotificationCenterDelegate> previous;
@end

@implementation GKNotificationDelegate
- (void)userNotificationCenter:(UNUserNotificationCenter *)center willPresentNotification:(UNNotification *)notification withCompletionHandler:(void (^)(UNNotificationPresentationOptions))completionHandler {
    uint32_t id;
    if (!gk_notif_id_of(notification.request.identifier, &id)) {
        if ([self.previous respondsToSelector:@selector(userNotificationCenter:willPresentNotification:withCompletionHandler:)]) {
            [self.previous userNotificationCenter:center willPresentNotification:notification withCompletionHandler:completionHandler];
        } else {
            completionHandler(UNNotificationPresentationOptionNone);
        }
        return;
    }
    completionHandler(UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionList | UNNotificationPresentationOptionSound);
}
- (void)userNotificationCenter:(UNUserNotificationCenter *)center didReceiveNotificationResponse:(UNNotificationResponse *)response withCompletionHandler:(void (^)(void))completionHandler {
    uint32_t id;
    if (!gk_notif_id_of(response.notification.request.identifier, &id)) {
        if ([self.previous respondsToSelector:@selector(userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:)]) {
            [self.previous userNotificationCenter:center didReceiveNotificationResponse:response withCompletionHandler:completionHandler];
        } else {
            completionHandler();
        }
        return;
    }
    if ([response.actionIdentifier isEqualToString:UNNotificationDefaultActionIdentifier]) {
        atomic_store(&gk_notif_tap_id, id);
        atomic_store(&gk_notif_tap_waiting, true);
    }
    completionHandler();
}
@end

static GKNotificationDelegate *gk_notif_delegate; // the center keeps only a weak reference

// A tap that launched the app is delivered once the delegate is set, and the delegate must be set before launch finishes. The game's
// own start comes later (SDL runs it after UIKit launched), so the delegate is set here: the notification is posted as launch ends.
// Only a game that uses notifications gets this: notifications.zig exports `gk_ios_notifications_enabled`, which ios_optin.c reads (and
// defaults to 0 when it is absent). An app without notifications keeps whatever delegate it or an SDK sets. A delegate that something
// else sets after launch replaces this one; that code then owns the taps and must forward the game's ("gk.") notifications itself.
int gk_ios_notifications_opted_in(void);

__attribute__((constructor)) static void gk_notif_observe(void) {
    @autoreleasepool {
        if (!gk_ios_notifications_opted_in()) return;
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidFinishLaunchingNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
            UNUserNotificationCenter *center = UNUserNotificationCenter.currentNotificationCenter;
            gk_notif_delegate = [GKNotificationDelegate new];
            gk_notif_delegate.previous = center.delegate;
            center.delegate = gk_notif_delegate;
        }];
    }
}

// Schedule, cancel and cancel-all run in order on one serial queue: a cancel-all waits for its two lookups and removals, so a
// notification scheduled right after it (the same frame) is not removed with the others.
static dispatch_queue_t gk_notif_queue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("gabkit.notifications", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

/// Reads the permission and keeps it up to date when the app returns from the settings. Call once.
void gk_ios_notif_start(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        static bool started = false;
        if (started) return;
        started = true;
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(NSNotification *note) { gk_notif_refresh(); }];
        gk_notif_refresh();
    });
}

/// 0 not asked yet, 1 granted, 2 denied.
int gk_ios_notif_permission(void) {
    return atomic_load(&gk_notif_permission);
}

/// Shows the system dialog when the player was not asked yet; afterwards the permission changes to the answer.
void gk_ios_notif_request(void) {
    [UNUserNotificationCenter.currentNotificationCenter requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound)
                                                                       completionHandler:^(BOOL granted, NSError *error) { gk_notif_refresh(); }];
}

/// Schedules (or replaces) the notification with this id to show after `delay_seconds`. Returns 1 once the request was handed to the
/// system, 0 for text it cannot decode.
int gk_ios_notif_schedule(uint32_t id, double delay_seconds, const char *title, size_t title_len, const char *body, size_t body_len) {
    NSString *title_string = [[NSString alloc] initWithBytes:title length:title_len encoding:NSUTF8StringEncoding];
    NSString *body_string = [[NSString alloc] initWithBytes:body length:body_len encoding:NSUTF8StringEncoding];
    if (title_string == nil || body_string == nil) return 0;
    UNMutableNotificationContent *content = [UNMutableNotificationContent new];
    content.title = title_string;
    content.body = body_string;
    content.sound = UNNotificationSound.defaultSound;
    // A time-interval trigger must be at least one second.
    UNTimeIntervalNotificationTrigger *trigger = [UNTimeIntervalNotificationTrigger triggerWithTimeInterval:MAX(delay_seconds, 1.0) repeats:NO];
    UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:gk_notif_identifier(id) content:content trigger:trigger];
    dispatch_async(gk_notif_queue(), ^{ [UNUserNotificationCenter.currentNotificationCenter addNotificationRequest:request withCompletionHandler:nil]; });
    return 1;
}

/// Removes the pending request and the delivered notification with this id.
void gk_ios_notif_cancel(uint32_t id) {
    NSArray<NSString *> *identifiers = @[ gk_notif_identifier(id) ];
    dispatch_async(gk_notif_queue(), ^{
        [UNUserNotificationCenter.currentNotificationCenter removePendingNotificationRequestsWithIdentifiers:identifiers];
        [UNUserNotificationCenter.currentNotificationCenter removeDeliveredNotificationsWithIdentifiers:identifiers];
    });
}

/// Removes every pending and delivered notification of the game (identifier "gk.<id>"), and no one else's.
void gk_ios_notif_cancel_all(void) {
    dispatch_async(gk_notif_queue(), ^{
        UNUserNotificationCenter *center = UNUserNotificationCenter.currentNotificationCenter;
        dispatch_group_t done = dispatch_group_create();
        dispatch_group_enter(done);
        [center getPendingNotificationRequestsWithCompletionHandler:^(NSArray<UNNotificationRequest *> *requests) {
            NSMutableArray<NSString *> *identifiers = [NSMutableArray new];
            for (UNNotificationRequest *request in requests) if ([request.identifier hasPrefix:gk_notif_prefix]) [identifiers addObject:request.identifier];
            [center removePendingNotificationRequestsWithIdentifiers:identifiers];
            dispatch_group_leave(done);
        }];
        dispatch_group_enter(done);
        [center getDeliveredNotificationsWithCompletionHandler:^(NSArray<UNNotification *> *notifications) {
            NSMutableArray<NSString *> *identifiers = [NSMutableArray new];
            for (UNNotification *note in notifications) if ([note.request.identifier hasPrefix:gk_notif_prefix]) [identifiers addObject:note.request.identifier];
            [center removeDeliveredNotificationsWithIdentifiers:identifiers];
            dispatch_group_leave(done);
        }];
        // Bounded, so a center that never answers cannot hold every later schedule.
        dispatch_group_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    });
}

/// Returns 1 and the id of the latest tap the game has not taken yet, else 0.
int gk_ios_notif_take_tap(uint32_t *id) {
    if (!atomic_exchange(&gk_notif_tap_waiting, false)) return 0;
    *id = atomic_load(&gk_notif_tap_id);
    return 1;
}
