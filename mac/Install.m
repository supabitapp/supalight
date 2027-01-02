#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>

static NSString *const installed = @"/Applications/Supalight.app";

static BOOL ask_before_launch(NSString *title, NSString *text, NSString *accept, NSString *refuse) {
    CFURLRef icon = (__bridge CFURLRef)[NSBundle.mainBundle URLForResource:@"Supalight" withExtension:@"icns"];
    CFOptionFlags answer = kCFUserNotificationCancelResponse;
    CFUserNotificationDisplayAlert(0, kCFUserNotificationNoteAlertLevel, icon, NULL, NULL, (__bridge CFStringRef)title,
                                   (__bridge CFStringRef)text, (__bridge CFStringRef)accept, (__bridge CFStringRef)refuse, NULL, &answer);
    return (answer & 3) == kCFUserNotificationDefaultResponse;
}

static BOOL run(NSString *tool, NSArray<NSString *> *arguments, NSError **error) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:tool];
    task.arguments = arguments;
    if (![task launchAndReturnError:error]) return NO;
    [task waitUntilExit];
    if (!task.terminationStatus) return YES;
    *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError userInfo:nil];
    return NO;
}

static BOOL misplaced(NSURL *app) {
    NSNumber *readOnly = nil;
    [app getResourceValue:&readOnly forKey:NSURLVolumeIsReadOnlyKey error:nil];
    NSString *downloads = NSSearchPathForDirectoriesInDomains(NSDownloadsDirectory, NSUserDomainMask, YES).firstObject;
    return ![app.path isEqual:installed] && (readOnly.boolValue || [app.path.stringByDeletingLastPathComponent isEqual:downloads]);
}

static NSString *version(NSURL *app) {
    NSURL *info = [app URLByAppendingPathComponent:@"Contents/Info.plist"];
    return [NSDictionary dictionaryWithContentsOfURL:info error:nil][@"CFBundleShortVersionString"];
}

static BOOL copy(NSURL *app, NSURL *target, NSError **error) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSURL *stage = [files URLForDirectory:NSItemReplacementDirectory inDomain:NSUserDomainMask appropriateForURL:target create:YES error:error];
    if (!stage) return NO;
    NSURL *fresh = [stage URLByAppendingPathComponent:target.lastPathComponent];
    BOOL done = run(@"/usr/bin/ditto", @[@"--noqtn", app.path, fresh.path], error);
    if (done && [files fileExistsAtPath:target.path]) {
        done = [files replaceItemAtURL:target withItemAtURL:fresh backupItemName:nil options:0 resultingItemURL:nil error:error];
    } else if (done) {
        done = [files moveItemAtURL:fresh toURL:target error:error];
    }
    [files removeItemAtURL:stage error:nil];
    return done;
}

static NSRunningApplication *running(NSURL *app) {
    for (NSRunningApplication *other in [NSRunningApplication runningApplicationsWithBundleIdentifier:NSBundle.mainBundle.bundleIdentifier]) {
        if ([other.bundleURL.path isEqual:app.path]) return other;
    }
    return nil;
}

static void quit(NSRunningApplication *app) {
    [app terminate];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
    while (app && !app.terminated && deadline.timeIntervalSinceNow > 0) {
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }
}

bool sl_install_move(void) {
    NSURL *app = NSBundle.mainBundle.bundleURL;
    if (!misplaced(app)) return false;
    NSURL *target = [NSURL fileURLWithPath:installed];
    NSString *current = version(target);
    BOOL older = !current || [current compare:version(app) options:NSNumericSearch] == NSOrderedAscending;
    NSError *error = nil;
    if (older) {
        if (!ask_before_launch(@"Move Supalight to Applications?", @"Supalight sets up Docker commands and updates itself from there.", @"Move to Applications", @"Not Now")) return false;
        if (!copy(app, target, &error)) {
            ask_before_launch(@"Could not move Supalight", [error.localizedDescription stringByAppendingString:@"\n\nQuit Supalight and drag it to Applications in Finder."], @"OK", nil);
            return false;
        }
        quit(running(target));
    }
    if ([running(target) activateWithOptions:NSApplicationActivateAllWindows]) return true;
    return run(@"/usr/bin/open", @[@"-n", installed], &error);
}

static BOOL ask(NSString *title, NSString *text, NSString *accept, NSString *refuse) {
    NSAlert *alert = [NSAlert new];
    alert.messageText = title;
    alert.informativeText = text;
    [alert addButtonWithTitle:accept];
    if (refuse) [alert addButtonWithTitle:refuse].keyEquivalent = @"\e";
    return [alert runModal] == NSAlertFirstButtonReturn;
}

static void link_system(void) {
    if (!ask(@"Set up Supalight for other apps?", @"This adds missing Docker commands for every app and makes Supalight the engine they use. macOS asks for your password.\n\nTo do this later, run supalight setup.", @"Install", @"Skip")) return;
    NSBundle *bundle = NSBundle.mainBundle;
    NSDictionary *failure = nil;
    NSString *links = [NSString stringWithContentsOfURL:[bundle URLForResource:@"system-links" withExtension:nil] encoding:NSUTF8StringEncoding error:nil];
    NSAppleScript *script = [[NSAppleScript alloc] initWithContentsOfURL:[bundle URLForResource:@"authorize" withExtension:@"applescript"] error:&failure];
    if (links && script) {
        NSAppleEventDescriptor *arguments = [NSAppleEventDescriptor listDescriptor];
        for (NSString *argument in @[@"install", NSHomeDirectory(), links]) {
            [arguments insertDescriptor:[NSAppleEventDescriptor descriptorWithString:argument] atIndex:0];
        }
        NSAppleEventDescriptor *event = [NSAppleEventDescriptor appleEventWithEventClass:kCoreEventClass eventID:kAEOpenApplication targetDescriptor:nil returnID:kAutoGenerateReturnID transactionID:kAnyTransactionID];
        [event setParamDescriptor:arguments forKeyword:keyDirectObject];
        if ([script executeAppleEvent:event error:&failure]) return;
    }
    ask(@"Could not set up Supalight for other apps", failure[NSAppleScriptErrorMessage] ?: @"The app is incomplete. Install it again.", @"OK", nil);
}

void sl_install_offer_links(void) {
    if (![NSBundle.mainBundle.bundlePath isEqual:installed]) return;
    NSString *asked = [NSHomeDirectory() stringByAppendingPathComponent:@".supalight/system-setup"];
    if ([NSFileManager.defaultManager fileExistsAtPath:asked]) return;
    [NSFileManager.defaultManager createFileAtPath:asked contents:nil attributes:nil];
    dispatch_async(dispatch_get_main_queue(), ^{
        link_system();
    });
}
