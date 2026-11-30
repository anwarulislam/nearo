#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>
extern bool nearo_share_item(const char *device,const char *generation,const char *kind,const char *value);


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
    [self.web evaluateJavaScript:@"refresh()" completionHandler:nil];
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
        self.item.button.image = [msg.body[@"online"] boolValue] ? self.online : self.offline;
    } else if ([command isEqual:@"quit"]) {
        [NSApp terminate:nil];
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
                [(WKWebView *)current evaluateJavaScript:[command isEqual:@"settings"] ? @"navigate('Settings')" : @"navigate('Overview')" completionHandler:nil];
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

void nearo_install_status(void *window, const char *url, bool shipping) {
    static NearoStatus *status;
    status = [NearoStatus new];
    status.shipping=shipping;
    if (shipping) [[NSDistributedNotificationCenter defaultCenter] addObserver:status selector:@selector(shareReady:) name:@"com.anwar.Nearo.shareReady" object:nil];
    status.window = (__bridge NSWindow *)window;
    status.url = [NSURL URLWithString:[NSString stringWithUTF8String:url]];
    status.item = [[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength];
    for (NSString *name in @[@"MenuBarConnected",@"MenuBarDisconnected"]) {
        NSImage *image = [[NSImage alloc] initWithContentsOfFile:[NSBundle.mainBundle pathForResource:name ofType:@"png"]];
        if (!image) image = [NSImage imageWithSystemSymbolName:@"iphone" accessibilityDescription:@"Nearo"];
        image.template = YES; image.size = NSMakeSize(18,18);
        if ([name isEqual:@"MenuBarConnected"]) status.online = image; else status.offline = image;
    }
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
void nearo_notice(const char *identifier,const char *title,const char *message,bool remove) {
    if (!NSBundle.mainBundle.bundleIdentifier) return;
    NSString *key=[NSString stringWithUTF8String:identifier];
    UNUserNotificationCenter *center=UNUserNotificationCenter.currentNotificationCenter;
    if (remove) { [center removeDeliveredNotificationsWithIdentifiers:@[key]];return; }
    UNMutableNotificationContent *content=[UNMutableNotificationContent new];
    content.title=[NSString stringWithUTF8String:title];content.body=[NSString stringWithUTF8String:message];
    [center requestAuthorizationWithOptions:UNAuthorizationOptionAlert completionHandler:^(BOOL granted,NSError *error){
        if (granted && !error) [center addNotificationRequest:[UNNotificationRequest requestWithIdentifier:key content:content trigger:nil] withCompletionHandler:nil];
    }];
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
void nearo_input(const char *bytes) {
    if (!AXIsProcessTrusted()) return;
    NSData *data=[NSData dataWithBytes:bytes length:strlen(bytes)];
    NSDictionary *body=[NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    CGEventRef current=CGEventCreate(NULL);if (!current) return;
    CGPoint pt=CGEventGetLocation(current);CFRelease(current);
    double dx=[body[@"dx"] doubleValue],dy=[body[@"dy"] doubleValue];
    if ([body[@"scroll"] boolValue]) postEvent(CGEventCreateScrollWheelEvent(NULL,kCGScrollEventUnitPixel,2,(int)dy,(int)dx));
    else if (dx!=0 || dy!=0) postEvent(CGEventCreateMouseEvent(NULL,kCGEventMouseMoved,CGPointMake(pt.x+dx,pt.y+dy),kCGMouseButtonLeft));
    BOOL right=[body[@"rightclick"] boolValue],middle=[body[@"middleclick"] boolValue],twice=[body[@"doubleclick"] boolValue];
    CGMouseButton b=right?kCGMouseButtonRight:middle?kCGMouseButtonCenter:kCGMouseButtonLeft;
    CGEventType down=right?kCGEventRightMouseDown:middle?kCGEventOtherMouseDown:kCGEventLeftMouseDown;
    CGEventType up=right?kCGEventRightMouseUp:middle?kCGEventOtherMouseUp:kCGEventLeftMouseUp;
    if (right || middle || twice || [body[@"singleclick"] boolValue]) for(int n=1;n<=(twice?2:1);n++){
        CGEventRef press=CGEventCreateMouseEvent(NULL,down,pt,b),release=CGEventCreateMouseEvent(NULL,up,pt,b);
        CGEventSetIntegerValueField(press,kCGMouseEventClickState,n);CGEventSetIntegerValueField(release,kCGMouseEventClickState,n);
        postEvent(press);postEvent(release);
    }
    if([body[@"singlehold"] boolValue])postEvent(CGEventCreateMouseEvent(NULL,kCGEventLeftMouseDown,pt,kCGMouseButtonLeft));
    if([body[@"singlerelease"] boolValue])postEvent(CGEventCreateMouseEvent(NULL,kCGEventLeftMouseUp,pt,kCGMouseButtonLeft));
    NSDictionary *special=@{@1:@51,@2:@48,@3:@36,@4:@123,@5:@126,@6:@124,@7:@125,@8:@116,@9:@121,@10:@115,@11:@119,@12:@36,@13:@117,@14:@53};
    NSNumber *code=special[body[@"specialKey"] ?: @0];
    NSString *text=body[@"key"];
    if (!code && (![text isKindOfClass:NSString.class] || !text.length || text.length>4096)) return;
    CGEventFlags mods=([body[@"ctrl"] boolValue]?kCGEventFlagMaskControl:0)|([body[@"alt"] boolValue]?kCGEventFlagMaskAlternate:0)|([body[@"shift"] boolValue]?kCGEventFlagMaskShift:0)|([body[@"super"] boolValue]?kCGEventFlagMaskCommand:0);
    for(int pressed=1;pressed>=0;pressed--){
        CGEventRef e=CGEventCreateKeyboardEvent(NULL,code.unsignedShortValue,pressed); if(!e)continue;
        if(!code){unichar chars[4096];[text getCharacters:chars range:NSMakeRange(0,text.length)];CGEventKeyboardSetUnicodeString(e,text.length,chars);}
        CGEventSetFlags(e,mods);postEvent(e);
    }
}

void nearo_run_service(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp run];
    }
}
