#import <AppKit/AppKit.h>

@protocol SLUpdater
@property(nonatomic) BOOL automaticallyChecksForUpdates;
@end

@protocol SLUpdaterController
- (instancetype)initWithUpdaterDelegate:(id)delegate userDriverDelegate:(id)driver;
@property(nonatomic, readonly) id<SLUpdater> updater;
- (IBAction)checkForUpdates:(id)sender;
@end

@interface SLUpdateMenu : NSObject <NSMenuItemValidation>
@property(nonatomic, strong) id<SLUpdaterController> controller;
@end

@implementation SLUpdateMenu
- (void)toggleChecks:(NSMenuItem *)sender {
    id<SLUpdater> updater = self.controller.updater;
    updater.automaticallyChecksForUpdates = !updater.automaticallyChecksForUpdates;
}

- (BOOL)validateMenuItem:(NSMenuItem *)item {
    item.state = self.controller.updater.automaticallyChecksForUpdates ? NSControlStateValueOn : NSControlStateValueOff;
    return YES;
}
@end

void sl_start_updates(void) {
    NSURL *url = [NSBundle.mainBundle.privateFrameworksURL URLByAppendingPathComponent:@"Sparkle.framework"];
    NSBundle *framework = [NSBundle bundleWithURL:url];
    if (!framework) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        static SLUpdateMenu *updates;
        Class controller = [framework classNamed:@"SPUStandardUpdaterController"];
        if (!controller) {
            NSLog(@"Could not load the Supalight updater");
            return;
        }
        updates = [SLUpdateMenu new];
        updates.controller = [[controller alloc] initWithUpdaterDelegate:nil userDriverDelegate:nil];
        NSMenu *menu = NSApp.mainMenu.itemArray.firstObject.submenu;
        [menu insertItemWithTitle:@"Check for Updates…" action:@selector(checkForUpdates:) keyEquivalent:@"" atIndex:0].target = updates.controller;
        [menu insertItemWithTitle:@"Automatically Check for Updates" action:@selector(toggleChecks:) keyEquivalent:@"" atIndex:1].target = updates;
        [menu insertItem:[NSMenuItem separatorItem] atIndex:2];
    });
}
