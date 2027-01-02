#import <AppKit/AppKit.h>

@protocol SLUpdater
@property(nonatomic) BOOL automaticallyChecksForUpdates;
@end

@protocol SLUpdaterController
- (instancetype)initWithUpdaterDelegate:(id)delegate userDriverDelegate:(id)driver;
@property(nonatomic, readonly) id<SLUpdater> updater;
- (IBAction)checkForUpdates:(id)sender;
@end

static id<SLUpdaterController> controller;

bool sl_updates_start(void) {
    NSURL *url = [NSBundle.mainBundle.privateFrameworksURL URLByAppendingPathComponent:@"Sparkle.framework"];
    NSBundle *framework = [NSBundle bundleWithURL:url];
    if (!framework) return false;
    Class class = [framework classNamed:@"SPUStandardUpdaterController"];
    if (!class) {
        NSLog(@"Could not load the Supalight updater");
        return false;
    }
    controller = [[class alloc] initWithUpdaterDelegate:nil userDriverDelegate:nil];
    return true;
}

void sl_updates_check(void) {
    [controller checkForUpdates:nil];
}

bool sl_updates_automatic(void) {
    return controller.updater.automaticallyChecksForUpdates;
}

void sl_updates_set_automatic(bool on) {
    controller.updater.automaticallyChecksForUpdates = on;
}
