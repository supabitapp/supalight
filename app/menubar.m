#import <AppKit/AppKit.h>
#include <fcntl.h>
#include <unistd.h>

typedef NS_ENUM(uint8_t, SLCommand) {
    SLCommandNone,
    SLCommandPeek,
    SLCommandOpen,
    SLCommandContainers,
    SLCommandSettings,
    SLCommandStart,
    SLCommandStop,
};

static int commands = -1;
static int clicks = -1;

static void post(SLCommand command) {
    if (write(clicks, &command, sizeof command) < 0) NSLog(@"Could not pass on a menu bar command: %s", strerror(errno));
}

@interface SLMenuBar : NSObject <NSMenuDelegate>
@property(nonatomic, strong) NSStatusItem *item;
@property(nonatomic, strong) NSMenuItem *status;
@property(nonatomic, strong) NSMenuItem *power;
@property(nonatomic, strong) NSMenuItem *containers;
@end

@implementation SLMenuBar
- (instancetype)initWithSettings:(BOOL)settings {
    if (!(self = [super init])) return nil;
    NSMenu *menu = [NSMenu new];
    menu.autoenablesItems = NO;
    menu.delegate = self;
    self.status = [menu addItemWithTitle:@"" action:nil keyEquivalent:@""];
    self.status.enabled = NO;
    self.power = [self add:@"Start Engine" command:SLCommandStart to:menu];
    [menu addItem:[NSMenuItem separatorItem]];
    [self add:@"Open Supalight" command:SLCommandOpen to:menu];
    self.containers = [self add:@"Containers" command:SLCommandContainers to:menu];
    if (settings) [self add:@"Settings…" command:SLCommandSettings to:menu].keyEquivalent = @",";
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"Quit Supalight" action:@selector(quit:) keyEquivalent:@"q"].target = self;
    self.item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    self.item.button.font = [NSFont monospacedDigitSystemFontOfSize:[NSFont menuBarFontOfSize:0].pointSize weight:NSFontWeightRegular];
    self.item.button.imagePosition = NSImageLeading;
    self.item.menu = menu;
    return self;
}

- (NSMenuItem *)add:(NSString *)title command:(SLCommand)command to:(NSMenu *)menu {
    NSMenuItem *item = [menu addItemWithTitle:title action:@selector(choose:) keyEquivalent:@""];
    item.target = self;
    item.tag = command;
    return item;
}

- (void)choose:(NSMenuItem *)sender {
    post((SLCommand)sender.tag);
}

- (void)quit:(id)sender {
    [NSApp terminate:sender];
    post(SLCommandOpen);
}

- (void)menuWillOpen:(NSMenu *)menu {
    (void)menu;
    post(SLCommandPeek);
}

- (void)showStatus:(NSString *)status symbol:(NSString *)symbol running:(uint32_t)running stops:(BOOL)stops ready:(BOOL)ready {
    NSString *count = running ? [NSString stringWithFormat:@"%u running", running] : nil;
    NSString *summary = count ? [NSString stringWithFormat:@"%@, %@", status, count] : status;
    NSStatusBarButton *button = self.item.button;
    button.image = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil];
    button.title = running ? [NSString stringWithFormat:@"%u", running] : @"";
    button.toolTip = [@"Supalight: " stringByAppendingString:summary];
    button.accessibilityLabel = button.toolTip;
    self.status.title = status;
    self.containers.badge = count ? [[NSMenuItemBadge alloc] initWithString:count] : nil;
    self.power.title = stops ? @"Stop Engine" : @"Start Engine";
    self.power.tag = stops ? SLCommandStop : SLCommandStart;
    self.power.enabled = ready;
}
@end

static SLMenuBar *bar;

int32_t sl_menubar_open(bool settings) {
    int ends[2];
    if (pipe(ends)) {
        NSLog(@"Could not add Supalight to the menu bar: %s", strerror(errno));
        return -1;
    }
    for (int i = 0; i < 2; i++) {
        fcntl(ends[i], F_SETFD, FD_CLOEXEC);
        fcntl(ends[i], F_SETFL, O_NONBLOCK);
    }
    commands = ends[0];
    clicks = ends[1];
    dispatch_async(dispatch_get_main_queue(), ^{
        bar = [[SLMenuBar alloc] initWithSettings:settings];
    });
    return commands;
}

int32_t sl_menubar_next(void) {
    SLCommand command = SLCommandNone;
    return read(commands, &command, sizeof command) == sizeof command ? command : SLCommandNone;
}

void sl_menubar_show(const uint8_t *status, size_t status_size, const uint8_t *symbol, size_t symbol_size, uint32_t running, bool stops, bool ready) {
    NSString *text = [[NSString alloc] initWithBytes:status length:status_size encoding:NSUTF8StringEncoding];
    NSString *image = [[NSString alloc] initWithBytes:symbol length:symbol_size encoding:NSUTF8StringEncoding];
    dispatch_async(dispatch_get_main_queue(), ^{
        [bar showStatus:text symbol:image running:running stops:stops ready:ready];
    });
}

void sl_menubar_reveal(void) {
    [NSApp unhide:nil];
    for (NSWindow *window in NSApp.windows) if (window.miniaturized) [window deminiaturize:nil];
    [NSApp activate];
}
