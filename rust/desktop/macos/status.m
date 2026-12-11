#import <AppKit/AppKit.h>
#import <FinderSync/FinderSync.h>
#import <WebKit/WebKit.h>
extern bool nearo_share_item(const char *device,const char *generation,const char *kind,const char *value);
extern bool nearo_prepare_quit(void);
static void installNoticeActions(void);


// The status item owns a transient system popover. Both web views use the
// authenticated loopback workspace. Native messages are accepted only there.
@interface NearoStatus : NSObject <WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate>
@property (strong) NSStatusItem *item;
@property (strong) NSPopover *popover;
@property (strong) WKWebView *web;
@property (weak) NSWindow *window;
@property (strong) NSURL *url;
@property (strong) NSArray *phones;
@property BOOL sharing;
@property BOOL shipping;
@property (strong) NSEvent *workspaceMouseDown;
@property (strong) NSImage *online;
@property (strong) NSImage *offline;
@end
@implementation NearoStatus
- (void)consumeShare {
    if (!self.shipping || self.sharing || !self.phones) return;
    NSPasteboard *board=[NSPasteboard pasteboardWithName:@"com.anwar.Nearo.share"];
    NSDictionary *share=[board propertyListForType:@"com.anwar.Nearo.items"];
    if (![share isKindOfClass:NSDictionary.class]) return;
    [board clearContents];
    if (fabs(NSDate.date.timeIntervalSince1970-[share[@"created"] doubleValue])>120) return;
    NSArray *items=share[@"entries"];
    if (![items isKindOfClass:NSArray.class] || !items.count) return;
    NSAlert *alert=[NSAlert new];
    if (!self.phones.count) { alert.messageText=@"Connect a paired phone to share with Nearo."; [alert runModal];return; }
    alert.messageText=@"Send with Nearo";
    alert.informativeText=[NSString stringWithFormat:@"Send %lu shared item%@ to this phone?",(unsigned long)items.count,items.count==1?@"":@"s"];
    NSPopUpButton *picker=[NSPopUpButton new]; picker.frame=NSMakeRect(0,0,240,26);
    for (NSDictionary *phone in self.phones) {
        [picker addItemWithTitle:phone[@"name"]]; picker.lastItem.representedObject=phone;
        if ([phone[@"id"] isEqual:share[@"target"][@"id"]]) [picker selectItem:picker.lastItem];
    }
    alert.accessoryView=picker; [alert addButtonWithTitle:@"Send"]; [alert addButtonWithTitle:@"Cancel"];
    self.sharing=YES;
    if ([alert runModal]!=NSAlertFirstButtonReturn) {self.sharing=NO;return;}
    NSDictionary *target=picker.selectedItem.representedObject;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
        BOOL success=YES;
        NSURL *tmp=[NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString]];
        for (NSDictionary *item in items) {
            NSString *kind=nil,*value=nil;
            for (NSString *key in @[@"file",@"text",@"url"]) if ([item[key] isKindOfClass:NSString.class]) {kind=key;value=item[key];break;}
            if ([item[@"data"] isKindOfClass:NSData.class]) {
                NSString *name=[item[@"name"] lastPathComponent];
                if (!name.length || [name isEqual:@"."] || [name isEqual:@".."]) name=@"Shared file";
                [NSFileManager.defaultManager createDirectoryAtURL:tmp withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions:@0700} error:nil];
                NSURL *file=[tmp URLByAppendingPathComponent:name];
                if (![item[@"data"] writeToURL:file options:NSDataWritingAtomic error:nil]) {success=NO;break;}
                kind=@"file";value=file.path;
            }
            if (!kind || !nearo_share_item([target[@"id"] UTF8String],[target[@"generation"] UTF8String],kind.UTF8String,value.UTF8String)) {success=NO;break;}
        }
        [NSFileManager.defaultManager removeItemAtURL:tmp error:nil];
        dispatch_async(dispatch_get_main_queue(),^{ self.sharing=NO;
            if (!success) { NSAlert *error=[NSAlert new];error.messageText=@"Nearo could not send the shared item. Check that the phone is still connected.";[error runModal]; }
        });
    });
}
- (void)shareReady:(NSNotification *)notification { [self consumeShare]; }
- (void)toggle:(id)sender {
    if (self.popover.shown) { [self.popover performClose:sender]; return; }
    [self.popover showRelativeToRect:self.item.button.bounds ofView:self.item.button preferredEdge:NSRectEdgeMinY];
    [self.web.window makeFirstResponder:nil];
    [self.web evaluateJavaScript:@"document.activeElement?.blur(); refresh()" completionHandler:nil];
}
- (void)userContentController:(WKUserContentController *)controller didReceiveScriptMessage:(WKScriptMessage *)msg {
    NSURL *origin = msg.frameInfo.request.URL;
    if (!msg.frameInfo.mainFrame || ![origin.host isEqual:self.url.host] || ![origin.port isEqual:self.url.port]
        || ![origin.path isEqual:@"/menu"] || ![msg.body isKindOfClass:NSDictionary.class]) return;
    NSString *command = msg.body[@"action"];
    if ([command isEqual:@"resize"]) {
        self.popover.contentSize = NSMakeSize(308, MIN(620, MAX(80, [msg.body[@"height"] doubleValue])));
        NSArray *phones=msg.body[@"phones"];
        if (self.shipping && [phones isKindOfClass:NSArray.class] && ![self.phones isEqual:phones]) {
            self.phones=phones;
            NSPasteboard *pb=[NSPasteboard pasteboardWithName:@"com.anwar.Nearo.online"];
            [pb clearContents]; [pb setPropertyList:phones forType:@"com.anwar.Nearo.devices"];
        }
        [self consumeShare];
    } else if ([command isEqual:@"browser"]) {
        NSURLComponents *link=[NSURLComponents componentsWithURL:self.url resolvingAgainstBaseURL:NO]; link.path=@"/";
        [[NSWorkspace sharedWorkspace] openURL:link.URL];
        [self.popover performClose:nil];
    } else if ([command isEqual:@"quit"]) {
        if (nearo_prepare_quit()) {
            [NSApp terminate:nil];
        } else {
            NSAlert *alert = [NSAlert new];
            alert.messageText = @"The phone drive is busy";
            alert.informativeText = @"Finish mounting the drive or close its open files, then quit Nearo again.";
            [alert runModal];
        }
    } else if ([command isEqual:@"hide"]) {
        [self.popover performClose:nil];
    } else if ([command isEqual:@"workspace"] || [command isEqual:@"settings"]) {
        [self.popover performClose:nil];
        [self.window makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];
        NSView *view = self.window.contentView;
        NSMutableArray *queue = [NSMutableArray arrayWithObject:view];
        while (queue.count) {
            NSView *current = queue.lastObject;
            [queue removeLastObject];
            if ([current isKindOfClass:WKWebView.class]) {
                NSString *page=[command isEqual:@"settings"] ? @"Settings" : @"Overview";
                NSString *device=[msg.body[@"device"] isKindOfClass:NSString.class] ? msg.body[@"device"] : @"";
                NSData *encoded=[NSJSONSerialization dataWithJSONObject:@[page,device] options:0 error:nil];
                NSString *arguments=[[NSString alloc] initWithData:encoded encoding:NSUTF8StringEncoding];
                [(WKWebView *)current evaluateJavaScript:[NSString stringWithFormat:@"navigate(...%@)",arguments] completionHandler:nil];
                break;
            }
            [queue addObjectsFromArray:current.subviews];
        }
    }
}
- (void)webView:(WKWebView *)web decidePolicyForNavigationAction:(WKNavigationAction *)nav decisionHandler:(void (^)(WKNavigationActionPolicy))done {
    NSURL *url = nav.request.URL;
    done([url.scheme isEqual:@"http"] && [url.host isEqual:self.url.host] && [url.port isEqual:self.url.port] && [url.path isEqual:@"/menu"] ? WKNavigationActionPolicyAllow : WKNavigationActionPolicyCancel);
}
- (void)webView:(WKWebView *)web runOpenPanelWithParameters:(WKOpenPanelParameters *)params initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(NSArray<NSURL *> *))done {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.allowsMultipleSelection = params.allowsMultipleSelection;
    [panel beginWithCompletionHandler:^(NSModalResponse answer){ done(answer == NSModalResponseOK ? panel.URLs : nil); }];
}
@end

static NearoStatus *status;

void nearo_set_phone_connected(bool connected) {
    dispatch_async(dispatch_get_main_queue(), ^{
        status.item.button.image = connected ? status.online : status.offline;
    });
}

void nearo_install_backdrop(void *rawWindow) {
    NSWindow *window = (__bridge NSWindow *)rawWindow;
    NSView *container = window.contentView;
    NSVisualEffectView *backdrop = [[NSVisualEffectView alloc] initWithFrame:container.bounds];
    backdrop.material = NSVisualEffectMaterialPopover;
    backdrop.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    backdrop.state = NSVisualEffectStateActive;
    backdrop.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    window.opaque = NO;
    window.backgroundColor = NSColor.clearColor;
    [container addSubview:backdrop positioned:NSWindowBelow relativeTo:nil];
    // WebKit sends the title-bar hit test asynchronously. Keep the original
    // mouse-down so AppKit can run its normal window-drag tracking loop.
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown handler:^NSEvent *(NSEvent *event) {
        status.workspaceMouseDown = event.window == window ? event : nil;
        return event;
    }];
}

void nearo_drag_workspace(void) {
    NSEvent *event = status.workspaceMouseDown;
    status.workspaceMouseDown = nil;
    if (event && event.window == status.window) {
        if (event.clickCount == 2) [status.window performZoom:nil];
        else if (NSEvent.pressedMouseButtons & 1) [status.window performWindowDragWithEvent:event];
    }
}

void nearo_workspace_appearance(int mode) {
    NSAppearanceName name = mode == 1 ? NSAppearanceNameAqua : NSAppearanceNameDarkAqua;
    status.window.appearance = mode == 0 ? nil : [NSAppearance appearanceNamed:name];
}

void nearo_install_status(void *window, const char *url, bool shipping) {
    status = [NearoStatus new];
    status.shipping=shipping;
    if (shipping) installNoticeActions();
    if (shipping) [[NSDistributedNotificationCenter defaultCenter] addObserver:status selector:@selector(shareReady:) name:@"com.anwar.Nearo.shareReady" object:nil];
    status.window = (__bridge NSWindow *)window;
    status.url = [NSURL URLWithString:[NSString stringWithUTF8String:url]];
    status.item = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    status.online = [NSImage imageWithSystemSymbolName:@"iphone.radiowaves.left.and.right" accessibilityDescription:@"Nearo connected"];
    status.offline = [NSImage imageWithSystemSymbolName:@"iphone.slash" accessibilityDescription:@"Nearo disconnected"];
    status.online.template = YES;
    status.offline.template = YES;
    [status.item.button setAccessibilityLabel:@"Nearo"];
    status.item.button.image = status.offline;
    status.item.button.toolTip = @"Nearo";
    status.item.button.target = status; status.item.button.action = @selector(toggle:);
    WKWebViewConfiguration *config = [WKWebViewConfiguration new];
    [config.userContentController addScriptMessageHandler:status name:@"nearoMenu"];
    status.web = [[WKWebView alloc] initWithFrame:NSMakeRect(0,0,308,160) configuration:config];
    status.web.navigationDelegate = status; status.web.UIDelegate = status;
    [status.web setValue:@NO forKey:@"drawsBackground"];
    NSViewController *content = [NSViewController new]; content.view = status.web;
    status.popover = [NSPopover new]; status.popover.behavior = NSPopoverBehaviorTransient;
    status.popover.contentViewController = content; status.popover.contentSize = NSMakeSize(308,160);
    [status.web loadRequest:[NSURLRequest requestWithURL:status.url]];
}

#import <UserNotifications/UserNotifications.h>
#import <ApplicationServices/ApplicationServices.h>
extern void nearo_notice_response(const char *);
@interface NearoNotices : NSObject <UNUserNotificationCenterDelegate>
@end
@implementation NearoNotices
- (void)userNotificationCenter:(UNUserNotificationCenter *)center willPresentNotification:(UNNotification *)note withCompletionHandler:(void (^)(UNNotificationPresentationOptions))done {
    done(UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionList);
}
- (void)userNotificationCenter:(UNUserNotificationCenter *)center didReceiveNotificationResponse:(UNNotificationResponse *)reply withCompletionHandler:(void (^)(void))done {
    NSString *action = reply.actionIdentifier;
    NSDictionary *info = reply.notification.request.content.userInfo;
    NSString *file = info[@"receivedFile"];
    if ([file isKindOfClass:NSString.class] && file.isAbsolutePath && [action isEqual:UNNotificationDefaultActionIdentifier]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:file isDirectory:NO]];
        });
        done();
        return;
    }
    NSString *context = info[@"context"];
    if (![context isKindOfClass:NSString.class] || ![@[@"reply", @"dismiss", @"copyCode"] containsObject:action]) { done(); return; }
    NSDictionary *fields = [NSJSONSerialization JSONObjectWithData:[context dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if (![fields isKindOfClass:NSDictionary.class]) { done(); return; }
    NSString *message = [reply isKindOfClass:UNTextInputNotificationResponse.class] ? [(UNTextInputNotificationResponse *)reply userText] : @"";
    NSData *json = [NSJSONSerialization dataWithJSONObject:@{@"context":fields, @"name":action, @"text":message} options:0 error:nil];
    NSString *response = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (response) nearo_notice_response(response.UTF8String);
        done();
    });
}
@end

static void installNoticeActions(void) {
    static NearoNotices *delegate;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        delegate = [NearoNotices new];
        UNUserNotificationCenter *center = UNUserNotificationCenter.currentNotificationCenter;
        center.delegate = delegate;
        UNNotificationAction *reply = [UNTextInputNotificationAction actionWithIdentifier:@"reply" title:@"Reply" options:0 textInputButtonTitle:@"Send" textInputPlaceholder:@"Reply"];
        UNNotificationAction *dismiss = [UNNotificationAction actionWithIdentifier:@"dismiss" title:@"Dismiss on phone" options:0];
        UNNotificationAction *copy = [UNNotificationAction actionWithIdentifier:@"copyCode" title:@"Copy code" options:0];
        NSMutableSet *categories = [NSMutableSet set];
        for (unsigned mask = 1; mask < 8; mask++) {
            NSMutableArray *actions = [NSMutableArray array];
            if (mask & 4) [actions addObject:copy];
            if (mask & 1) [actions addObject:reply];
            if (mask & 2) [actions addObject:dismiss];
            [categories addObject:[UNNotificationCategory categoryWithIdentifier:[NSString stringWithFormat:@"phone-%u",mask] actions:actions intentIdentifiers:@[] options:0]];
        }
        [center setNotificationCategories:categories];
    });
}

void nearo_show_notice(const char *identifier,const char *title,const char *message,bool remove,const char *context,uint8_t flags) {
    if (!NSBundle.mainBundle.bundleIdentifier) return;
    NSString *key=[NSString stringWithUTF8String:identifier];
    UNUserNotificationCenter *center=UNUserNotificationCenter.currentNotificationCenter;
    if (remove) { [center removeDeliveredNotificationsWithIdentifiers:@[key]];return; }
    UNMutableNotificationContent *content=[UNMutableNotificationContent new];
    content.title=[NSString stringWithUTF8String:title];content.body=[NSString stringWithUTF8String:message];
    if (context && flags) {
        content.categoryIdentifier = [NSString stringWithFormat:@"phone-%u",flags];
        content.userInfo = @{@"context":[NSString stringWithUTF8String:context]};
    }
    [center requestAuthorizationWithOptions:UNAuthorizationOptionAlert completionHandler:^(BOOL granted,NSError *error){
        if (granted && !error) [center addNotificationRequest:[UNNotificationRequest requestWithIdentifier:key content:content trigger:nil] withCompletionHandler:nil];
    }];
}
bool nearo_finder_enabled(void) { return FIFinderSyncController.isExtensionEnabled; }
void nearo_finder_settings(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ [FIFinderSyncController showExtensionManagementInterface]; });
}
void nearo_received_file(const char *path) {
    if (!NSBundle.mainBundle.bundleIdentifier) return;
    NSString *file = [NSString stringWithUTF8String:path];
    if (!file.isAbsolutePath) return;
    UNMutableNotificationContent *content = [UNMutableNotificationContent new];
    content.title = @"File Received";
    content.body = file.lastPathComponent;
    content.userInfo = @{@"receivedFile": file};
    UNUserNotificationCenter *center = UNUserNotificationCenter.currentNotificationCenter;
    [center requestAuthorizationWithOptions:UNAuthorizationOptionAlert completionHandler:^(BOOL granted, NSError *error) {
        if (granted && !error) {
            [center addNotificationRequest:[UNNotificationRequest requestWithIdentifier:NSUUID.UUID.UUIDString content:content trigger:nil] withCompletionHandler:nil];
        }
    }];
}
void nearo_notice(const char *identifier,const char *title,const char *message,bool remove) {
    nearo_show_notice(identifier,title,message,remove,NULL,0);
}
void nearo_ring(void) {
    dispatch_async(dispatch_get_main_queue(),^{
        static NSSound *ring;
        if (ring.playing) { [ring stop]; return; }
        ring=[NSSound soundNamed:@"Glass"]; ring.loops=YES;[ring play];
        NSAlert *alert=[NSAlert new];alert.messageText=@"Your phone is ringing this Mac";[alert addButtonWithTitle:@"Stop ringing"];
        [alert runModal];[ring stop];
    });
}
static void postEvent(CGEventRef event) {
    if(event){CGEventPost(kCGHIDEventTap,event);CFRelease(event);}
}
void nearo_pointer(double dx, double dy, bool scroll, uint8_t button, uint8_t clicks, bool hold, bool release) {
    if (!AXIsProcessTrusted()) return;
    CGEventRef current=CGEventCreate(NULL); if (!current) return;
    CGPoint pt=CGEventGetLocation(current); CFRelease(current);
    if (scroll) postEvent(CGEventCreateScrollWheelEvent(NULL,kCGScrollEventUnitPixel,2,(int)dy,(int)dx));
    else if (dx || dy) postEvent(CGEventCreateMouseEvent(NULL,kCGEventMouseMoved,CGPointMake(pt.x+dx,pt.y+dy),kCGMouseButtonLeft));
    CGMouseButton b = button == 1 ? kCGMouseButtonRight : button == 2 ? kCGMouseButtonCenter : kCGMouseButtonLeft;
    CGEventType down = button == 1 ? kCGEventRightMouseDown : button == 2 ? kCGEventOtherMouseDown : kCGEventLeftMouseDown;
    CGEventType up = button == 1 ? kCGEventRightMouseUp : button == 2 ? kCGEventOtherMouseUp : kCGEventLeftMouseUp;
    for (uint8_t n=1;n<=clicks;n++) {
        CGEventRef press=CGEventCreateMouseEvent(NULL,down,pt,b), lift=CGEventCreateMouseEvent(NULL,up,pt,b);
        if (press) CGEventSetIntegerValueField(press,kCGMouseEventClickState,n);
        if (lift) CGEventSetIntegerValueField(lift,kCGMouseEventClickState,n);
        postEvent(press); postEvent(lift);
    }
    if (hold) postEvent(CGEventCreateMouseEvent(NULL,kCGEventLeftMouseDown,pt,kCGMouseButtonLeft));
    if (release) postEvent(CGEventCreateMouseEvent(NULL,kCGEventLeftMouseUp,pt,kCGMouseButtonLeft));
}
void nearo_key(int32_t code,const char *bytes,uint8_t flags) {
    if (!AXIsProcessTrusted()) return;
    NSString *text=[NSString stringWithUTF8String:bytes];
    CGEventFlags mods=((flags&1)?kCGEventFlagMaskControl:0)|((flags&2)?kCGEventFlagMaskAlternate:0)|((flags&4)?kCGEventFlagMaskShift:0)|((flags&8)?kCGEventFlagMaskCommand:0);
    for(int pressed=1;pressed>=0;pressed--) {
        CGEventRef e=CGEventCreateKeyboardEvent(NULL,code<0?0:(CGKeyCode)code,pressed); if(!e) continue;
        if(code<0){ unichar chars[4096]; if(text.length>4096){CFRelease(e);return;} [text getCharacters:chars range:NSMakeRange(0,text.length)]; CGEventKeyboardSetUnicodeString(e,text.length,chars); }
        CGEventSetFlags(e,mods);postEvent(e);
    }
}

void nearo_run_service(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        installNoticeActions();
        [NSApp run];
    }
}

extern void nearo_mute_call(const char *,const char *,const char *);
@interface NearoCallPanel : NSObject
@property(strong) NSPanel *panel;
@property(copy) NSString *peer;
@property(copy) NSString *generation;
@property(copy) NSString *epoch;
@property(strong) NSTextField *caller;
@property(strong) NSTextField *phase;
@property(strong) NSButton *mute;
@end
@implementation NearoCallPanel
- (void)mutePhone:(id)sender { nearo_mute_call(self.peer.UTF8String,self.generation.UTF8String,self.epoch.UTF8String); }
@end
void nearo_call_panel(const char *identifier,const char *title,int phase,const char *generation,const char *epoch) {
    NSString *peer=[NSString stringWithUTF8String:identifier],*caller=[NSString stringWithUTF8String:title],
        *session=[NSString stringWithUTF8String:generation],*pairing=[NSString stringWithUTF8String:epoch];
    dispatch_async(dispatch_get_main_queue(),^{
        static NSMutableDictionary<NSString *,NearoCallPanel *> *panels;
        if (!panels) panels=[NSMutableDictionary new];
        NearoCallPanel *card=panels[peer];
        if (!phase) { if ([card.generation isEqual:session] && [card.epoch isEqual:pairing]) { [card.panel orderOut:nil]; [panels removeObjectForKey:peer]; } return; }
        if (!card) {
            card=[NearoCallPanel new]; panels[peer]=card;
            card.panel=[[NSPanel alloc] initWithContentRect:NSMakeRect(0,0,280,82) styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskNonactivatingPanel backing:NSBackingStoreBuffered defer:NO];
            card.panel.title=@"Nearo"; card.panel.level=NSFloatingWindowLevel; card.panel.hidesOnDeactivate=NO;
            card.panel.collectionBehavior=NSWindowCollectionBehaviorCanJoinAllSpaces|NSWindowCollectionBehaviorFullScreenAuxiliary;
            card.caller=[NSTextField labelWithString:@""]; card.caller.font=[NSFont boldSystemFontOfSize:15]; card.caller.frame=NSMakeRect(14,42,250,24);
            card.phase=[NSTextField labelWithString:@""]; card.phase.frame=NSMakeRect(14,14,160,22);
            card.mute=[NSButton buttonWithTitle:@"Silence" target:card action:@selector(mutePhone:)]; card.mute.frame=NSMakeRect(183,7,85,32);
            for (NSView *view in @[card.caller,card.phase,card.mute]) [card.panel.contentView addSubview:view];
            NSRect screen=NSScreen.mainScreen.visibleFrame;
            [card.panel setFrameTopLeftPoint:NSMakePoint(NSMaxX(screen)-300,NSMaxY(screen)-14-(panels.count-1)*112)];
        }
        card.peer=peer; card.generation=session; card.epoch=pairing; card.caller.stringValue=caller;
        card.phase.stringValue=phase==1?@"Incoming call":@"Call in progress"; card.mute.hidden=phase!=1;
        [card.panel orderFrontRegardless];
    });
}

#import <ServiceManagement/ServiceManagement.h>
int nearo_login_item(int value) {
    if (!NSBundle.mainBundle.bundleIdentifier) return value<0 ? 0 : -1;
    SMAppService *item=SMAppService.mainAppService;
    if (value<0) return item.status==SMAppServiceStatusEnabled;
    NSError *error=nil;
    return (value ? [item registerAndReturnError:&error] : [item unregisterAndReturnError:&error]) ? value : -1;
}
bool nearo_ax_trusted(void) { return AXIsProcessTrusted(); }
void nearo_request_permission(int kind) {
    dispatch_async(dispatch_get_main_queue(),^{
        if(kind==1) {
            NSDictionary *opts=@{(__bridge NSString *)kAXTrustedCheckOptionPrompt:@YES};
            AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
        } else if (kind==2 && NSBundle.mainBundle.bundleIdentifier) {
            [UNUserNotificationCenter.currentNotificationCenter requestAuthorizationWithOptions:UNAuthorizationOptionAlert|UNAuthorizationOptionSound completionHandler:^(BOOL granted,NSError *error){
                if(!granted || error) [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.Notifications-Settings.extension"]];
            }];
        }
    });
}
