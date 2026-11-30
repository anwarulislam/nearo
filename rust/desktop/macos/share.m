#import <Cocoa/Cocoa.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

// Share extensions run in a separate sandbox. Pass only items explicitly
// chosen in the system share sheet to the containing app.
@interface NearoShareController : NSViewController
@property BOOL collected;
@property (strong) NSPopUpButton *phones;
@property (strong) NSTextField *label;
@end
@implementation NearoShareController
- (void)loadView {
    NSStackView *stack=[NSStackView new];
    stack.orientation=NSUserInterfaceLayoutOrientationVertical;
    stack.edgeInsets=NSEdgeInsetsMake(14,14,14,14);
    self.label=[NSTextField labelWithString:@"Send with Nearo"];
    self.phones=[NSPopUpButton new];
    NSArray *choices=[[NSPasteboard pasteboardWithName:@"com.anwar.Nearo.online"] propertyListForType:@"com.anwar.Nearo.devices"];
    for (NSDictionary *phone in choices) {
        [self.phones addItemWithTitle:phone[@"name"]]; self.phones.lastItem.representedObject=phone;
    }
    if (!self.phones.numberOfItems) [self.phones addItemWithTitle:@"Choose in Nearo"];
    NSButton *send=[NSButton buttonWithTitle:@"Send" target:self action:@selector(send:)];
    NSButton *cancel=[NSButton buttonWithTitle:@"Cancel" target:self action:@selector(cancel:)];
    for (NSView *item in @[self.label,self.phones,[NSStackView stackViewWithViews:@[cancel,send]]]) [stack addArrangedSubview:item];
    self.view=stack; self.preferredContentSize=NSMakeSize(300,120);
}
- (void)cancel:(id)sender { [self.extensionContext cancelRequestWithError:[NSError errorWithDomain:NSCocoaErrorDomain code:NSUserCancelledError userInfo:nil]]; }
- (void)send:(NSButton *)sender {
    if (self.collected) return;
    self.collected=YES; sender.enabled=NO;
    dispatch_group_t group=dispatch_group_create();
    NSMutableArray *entries=[NSMutableArray array];
    for (NSExtensionItem *input in self.extensionContext.inputItems) for (NSItemProvider *provider in input.attachments) {
        NSArray *types=@[UTTypeFileURL,UTTypeURL,UTTypeImage,UTTypeMovie,UTTypePlainText,UTTypeData];
        for (UTType *type in types) {
            if (![provider hasItemConformingToTypeIdentifier:type.identifier]) continue;
            dispatch_group_enter(group);
            [provider loadItemForTypeIdentifier:type.identifier options:nil completionHandler:^(id<NSSecureCoding> item,NSError *error){
                NSDictionary *entry=nil;
                if ([(id)item isKindOfClass:NSURL.class]) {
                    NSURL *url=(NSURL *)item;
                    entry=url.isFileURL ? @{@"file":url.path} : @{@"url":url.absoluteString};
                } else if ([(id)item isKindOfClass:NSString.class]) entry=@{@"text":(NSString *)item};
                else if ([(id)item isKindOfClass:NSData.class]) {
                    NSData *data=(NSData *)item;
                    if ([type isEqual:UTTypeFileURL] || [type isEqual:UTTypeURL]) {
                        NSURL *url=[NSURL URLWithDataRepresentation:data relativeToURL:nil];
                        if (url) entry=url.isFileURL ? @{@"file":url.path} : @{@"url":url.absoluteString};
                    } else if ([type conformsToType:UTTypePlainText]) {
                        NSString *text=[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
                        if (text) entry=@{@"text":text};
                    } else entry=@{@"data":data,@"name":provider.suggestedName ?: @"Shared file"};
                } else if ([(id)item isKindOfClass:NSImage.class]) {
                    NSData *data=[(NSImage *)item TIFFRepresentation];
                    if (data) entry=@{@"data":data,@"name":@"Shared image.tiff"};
                }
                if (entry) @synchronized(entries) { [entries addObject:entry]; }
                dispatch_group_leave(group);
            }];
            break;
        }
    }
    dispatch_group_notify(group,dispatch_get_main_queue(),^{
        if (!entries.count) { self.label.stringValue=@"Nearo couldn't read the shared items."; self.collected=NO;sender.enabled=YES;return; }
        NSURL *bundle=NSBundle.mainBundle.bundleURL.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent;
        NSPasteboard *pb=[NSPasteboard pasteboardWithName:@"com.anwar.Nearo.share"];
        [pb clearContents]; [pb setPropertyList:@{@"entries":entries,@"target":self.phones.selectedItem.representedObject ?: @{},@"created":@(NSDate.date.timeIntervalSince1970)} forType:@"com.anwar.Nearo.items"];
        NSWorkspaceOpenConfiguration *config=[NSWorkspaceOpenConfiguration configuration];
        [NSWorkspace.sharedWorkspace openApplicationAtURL:bundle configuration:config completionHandler:^(NSRunningApplication *app,NSError *error){
            dispatch_async(dispatch_get_main_queue(),^{
                if (error) { [self.extensionContext cancelRequestWithError:error];return; }
                [[NSDistributedNotificationCenter defaultCenter] postNotificationName:@"com.anwar.Nearo.shareReady" object:nil];
                [self.extensionContext completeRequestReturningItems:@[] completionHandler:nil];
            });
        }];
    });
}
@end
