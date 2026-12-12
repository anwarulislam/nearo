#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>

// The HTML workspace owns the session. Capture is local to its key window.
@interface NearoRemote : NSObject <NSWindowDelegate, WKScriptMessageHandler, WKNavigationDelegate>
@property (strong) NSWindow *window;
@property (strong) NSPanel *shade;
@property (strong) WKWebView *web;
@property (strong) id monitor;
@property (copy) NSString *device;
@property (copy) NSURL *url;
@property (copy) NSString *unlockKey;
@property NSEventModifierFlags unlockFlags;
@property BOOL dragging;
@property BOOL phone;
@property CGFloat scroll;
@property NSInteger soloModifier;
@end

static NSMutableDictionary<NSString *, NearoRemote *> *remotes;

@implementation NearoRemote
- (void)emit:(NSDictionary *)packet {
    [self.web callAsyncJavaScript:@"window.remoteEvent(packet)" arguments:@{@"packet":packet}
        inFrame:nil inContentWorld:WKContentWorld.pageWorld completionHandler:nil];
}
- (void)stop {
    if (!self.monitor) return;
    [NSEvent removeMonitor:self.monitor];
    self.monitor = nil;
    CGAssociateMouseAndMouseCursorPosition(true);
    [NSCursor unhide];
    self.window.level = NSNormalWindowLevel;
    [self.shade orderOut:nil];
    self.shade = nil;
    if (self.dragging) [self emit:@{@"singlerelease":@YES}];
    self.dragging = NO;
    [self emit:@{}];
    [self emit:@{@"locked":@NO}];
}
- (void)windowDidResignKey:(NSNotification *)note { [self stop]; }
- (void)windowWillClose:(NSNotification *)note {
    [self stop];
    [self.web.configuration.userContentController removeScriptMessageHandlerForName:@"remote"];
    [remotes removeObjectForKey:self.device];
}
- (void)webViewWebContentProcessDidTerminate:(WKWebView *)view {
    [self stop];
    [self.window close];
}
- (void)webView:(WKWebView *)web decidePolicyForNavigationAction:(WKNavigationAction *)nav
    decisionHandler:(void (^)(WKNavigationActionPolicy))done {
    NSURL *url = nav.request.URL;
    BOOL allowed = [url.scheme isEqual:self.url.scheme] && [url.host isEqual:self.url.host] &&
        [url.port isEqual:self.url.port] && [url.path isEqual:@"/remote"];
    done(allowed ? WKNavigationActionPolicyAllow : WKNavigationActionPolicyCancel);
}
- (void)handle:(NSEvent *)event {
    NSEventModifierFlags flags = event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagOption | NSEventModifierFlagControl | NSEventModifierFlagShift);
    if (event.type != NSEventTypeFlagsChanged && event.type != NSEventTypeMouseMoved) self.soloModifier = 0;
    switch (event.type) {
        case NSEventTypeFlagsChanged: {
            if (!flags && self.soloModifier) [self emit:@{@"specialKey":@(self.soloModifier)}];
            self.soloModifier = [@{@(NSEventModifierFlagControl):@17, @(NSEventModifierFlagOption):@18,
                @(NSEventModifierFlagShift):@19, @(NSEventModifierFlagCommand):@20}[@(flags)] integerValue];
            break;
        }
        case NSEventTypeKeyDown: {
            NSString *base = [event charactersByApplyingModifiers:0];
            if ((flags == self.unlockFlags && [base.uppercaseString isEqual:self.unlockKey]) || event.keyCode == 53) {
                [self stop];
                break;
            }
            NSNumber *special = @{@51:@1,@48:@2,@123:@4,@126:@5,@124:@6,@125:@7,@116:@8,@121:@9,
                @115:@10,@119:@11,@36:@12,@76:@12,@117:@13,@122:@21,@120:@22,@99:@23,@118:@24,
                @96:@25,@97:@26,@98:@27,@100:@28,@101:@29,@109:@30,@103:@31,@111:@32}[@(event.keyCode)];
            NSString *text = (flags & ~NSEventModifierFlagShift) ? base : event.characters;
            if (!special && !text.length) break;
            NSMutableDictionary *body = [NSMutableDictionary dictionary];
            if (special) body[@"specialKey"] = special;
            else body[@"key"] = text;
            if (flags & NSEventModifierFlagCommand) body[@"super"] = @YES;
            if (flags & NSEventModifierFlagControl) body[@"ctrl"] = @YES;
            if (flags & NSEventModifierFlagOption) body[@"alt"] = @YES;
            if (flags & NSEventModifierFlagShift) body[@"shift"] = @YES;
            [self emit:body];
            break;
        }
        case NSEventTypeLeftMouseDown:
        case NSEventTypeRightMouseDown:
            if ((NSEvent.pressedMouseButtons & 3) == 3) [self stop];
            break;
        case NSEventTypeLeftMouseUp:
            [self emit:self.dragging ? @{@"singlerelease":@YES} : @{@"singleclick":@YES}];
            self.dragging = NO;
            break;
        case NSEventTypeRightMouseUp: [self emit:@{@"rightclick":@YES}]; break;
        case NSEventTypeOtherMouseUp:
            if (event.buttonNumber == 2) [self emit:@{@"middleclick":@YES}];
            break;
        case NSEventTypeScrollWheel: {
            CGFloat dy = event.scrollingDeltaY;
            if (self.phone) {
                if (event.momentumPhase || !dy) break;
                if (event.phase & NSEventPhaseBegan || self.scroll * dy < 0) self.scroll = 0;
                self.scroll += dy;
                if (event.hasPreciseScrollingDeltas && fabs(self.scroll) < 32) break;
                self.scroll = event.hasPreciseScrollingDeltas ? fmod(self.scroll,32) : 0;
                dy = dy < 0 ? 500 : -500;
            }
            [self emit:@{@"scroll":@YES,@"dx":@(self.phone ? 0 : event.scrollingDeltaX),@"dy":@(dy)}];
            break;
        }
        case NSEventTypeMouseMoved:
        case NSEventTypeLeftMouseDragged:
        case NSEventTypeRightMouseDragged:
        case NSEventTypeOtherMouseDragged:
            if (event.type == NSEventTypeLeftMouseDragged && !self.dragging) {
                self.dragging = YES;
                [self emit:@{@"singlehold":@YES}];
            }
            if (event.deltaX || event.deltaY) [self emit:@{@"dx":@(event.deltaX),@"dy":@(event.deltaY)}];
            break;
        default: break;
    }
}
- (void)start:(NSDictionary *)request {
    if (self.monitor || !self.window.keyWindow) return;
    NSDictionary *modifiers = @{@"Alt":@(NSEventModifierFlagOption), @"Control":@(NSEventModifierFlagControl),
        @"Meta":@(NSEventModifierFlagCommand), @"Control-Alt":@(NSEventModifierFlagControl|NSEventModifierFlagOption),
        @"Meta-Shift":@(NSEventModifierFlagCommand|NSEventModifierFlagShift)};
    self.unlockFlags = [modifiers[request[@"modifier"]] unsignedIntegerValue];
    self.unlockKey = request[@"key"];
    self.phone = [request[@"phone"] isEqual:@YES];
    self.scroll = self.soloModifier = 0;
    NSEventMask mask = NSEventMaskMouseMoved | NSEventMaskLeftMouseDragged | NSEventMaskRightMouseDragged |
        NSEventMaskOtherMouseDragged | NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskOtherMouseDown |
        NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp | NSEventMaskOtherMouseUp | NSEventMaskKeyDown |
        NSEventMaskKeyUp | NSEventMaskFlagsChanged | NSEventMaskScrollWheel;
    self.monitor = [NSEvent addLocalMonitorForEventsMatchingMask:mask handler:^NSEvent *(NSEvent *event) {
        if (!self.window.keyWindow) { [self stop]; return event; }
        [self handle:event];
        return nil;
    }];
    if (!self.monitor || CGAssociateMouseAndMouseCursorPosition(false) != kCGErrorSuccess) {
        if (self.monitor) [NSEvent removeMonitor:self.monitor];
        self.monitor = nil;
        [self emit:@{@"error":@"Couldn’t lock the Mac pointer."}];
        return;
    }
    NSRect screen = self.window.screen.frame;
    self.window.level = NSFloatingWindowLevel + 1;
    if (!(self.window.styleMask & NSWindowStyleMaskFullScreen)) [self.window center];
    self.shade = [[NSPanel alloc] initWithContentRect:screen styleMask:NSWindowStyleMaskBorderless |
        NSWindowStyleMaskNonactivatingPanel backing:NSBackingStoreBuffered defer:NO];
    self.shade.opaque = NO;
    self.shade.backgroundColor = [NSColor.blackColor colorWithAlphaComponent:0.42];
    self.shade.ignoresMouseEvents = YES;
    self.shade.level = NSFloatingWindowLevel;
    [self.shade orderWindow:NSWindowBelow relativeTo:self.window.windowNumber];
    [NSCursor hide];
    [self emit:@{@"locked":@YES}];
}
- (void)userContentController:(WKUserContentController *)controller didReceiveScriptMessage:(WKScriptMessage *)msg {
    if (!msg.frameInfo.mainFrame || msg.webView != self.web || ![msg.body isKindOfClass:NSDictionary.class]) return;
    if ([msg.body[@"action"] isEqual:@"lock"]) [self start:msg.body];
    if ([msg.body[@"action"] isEqual:@"release"]) [self stop];
}
@end

void showRemoteWindow(NSURL *workspace, NSString *device, NSAppearance *appearance) {
    if (!remotes) remotes = [NSMutableDictionary dictionary];
    NearoRemote *remote = remotes[device];
    if (remote) { [remote.window makeKeyAndOrderFront:nil]; return; }
    remote = [NearoRemote new];
    remotes[device] = remote;
    remote.device = device;
    NSURLComponents *url = [NSURLComponents componentsWithURL:workspace resolvingAgainstBaseURL:NO];
    url.path = @"/remote";
    url.queryItems = @[[NSURLQueryItem queryItemWithName:@"device" value:device]];
    remote.url = url.URL;
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,590,470)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable |
        NSWindowStyleMaskResizable | NSWindowStyleMaskFullSizeContentView backing:NSBackingStoreBuffered defer:NO];
    remote.window = window;
    window.title = @"Remote Input";
    window.titleVisibility = NSWindowTitleHidden;
    window.titlebarAppearsTransparent = YES;
    window.toolbar = [[NSToolbar alloc] initWithIdentifier:@"NearoRemoteToolbar"];
    window.toolbarStyle = NSWindowToolbarStyleUnified;
    window.contentMinSize = NSMakeSize(520,400);
    window.appearance = appearance;
    window.delegate = remote;
    window.releasedWhenClosed = NO;
    window.acceptsMouseMovedEvents = YES;
    window.opaque = NO;
    window.backgroundColor = NSColor.clearColor;
    NSVisualEffectView *material = [[NSVisualEffectView alloc] initWithFrame:window.contentView.bounds];
    material.material = NSVisualEffectMaterialPopover;
    material.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    material.state = NSVisualEffectStateActive;
    window.contentView = material;
    WKWebViewConfiguration *config = [WKWebViewConfiguration new];
    config.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    [config.userContentController addScriptMessageHandler:remote name:@"remote"];
    WKWebView *web = [[WKWebView alloc] initWithFrame:material.bounds configuration:config];
    remote.web = web;
    web.navigationDelegate = remote;
    [web setValue:@NO forKey:@"drawsBackground"];
    web.underPageBackgroundColor = NSColor.clearColor;
    web.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [material addSubview:web];
    [window center];
    [window makeKeyAndOrderFront:nil];
    [web loadRequest:[NSURLRequest requestWithURL:remote.url]];
}
