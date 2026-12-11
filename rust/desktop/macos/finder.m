#import <Cocoa/Cocoa.h>
#import <FinderSync/FinderSync.h>

@interface NearoFinder : FIFinderSync
@property (copy) NSArray<NSDictionary *> *phones;
@end

@implementation NearoFinder
- (instancetype)init {
    self = [super init];
    if (self) FIFinderSyncController.defaultController.directoryURLs = [NSSet setWithObject:[NSURL fileURLWithPath:@"/" isDirectory:YES]];
    return self;
}

- (NSArray<NSDictionary *> *)selectedFiles {
    NSMutableArray *entries = [NSMutableArray array];
    for (NSURL *url in FIFinderSyncController.defaultController.selectedItemURLs) {
        NSNumber *regular = nil;
        if (url.isFileURL && [url getResourceValue:&regular forKey:NSURLIsRegularFileKey error:nil] && regular.boolValue) {
            [entries addObject:@{@"file": url.path}];
        }
    }
    return entries;
}

- (NSMenuItem *)sendItem:(NSString *)title index:(NSInteger)index {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:@selector(send:) keyEquivalent:@""];
    item.target = self;
    item.tag = index;
    return item;
}

- (NSMenu *)menuForMenuKind:(FIMenuKind)kind {
    if (kind != FIMenuKindContextualMenuForItems || !self.selectedFiles.count) return nil;
    self.phones = [[NSPasteboard pasteboardWithName:@"com.anwar.Nearo.online"] propertyListForType:@"com.anwar.Nearo.devices"];
    NSMenu *menu = [NSMenu new];
    if (self.phones.count == 1) {
        [menu addItem:[self sendItem:[@"Send to " stringByAppendingString:self.phones.firstObject[@"name"]] index:0]];
    } else if (self.phones.count > 1) {
        NSMenu *devices = [NSMenu new];
        [self.phones enumerateObjectsUsingBlock:^(NSDictionary *phone, NSUInteger index, BOOL *stop) {
            [devices addItem:[self sendItem:phone[@"name"] index:index]];
        }];
        NSMenuItem *parent = [[NSMenuItem alloc] initWithTitle:@"Send with Nearo" action:NULL keyEquivalent:@""];
        parent.submenu = devices;
        [menu addItem:parent];
    } else {
        [menu addItem:[self sendItem:@"Send with Nearo" index:-1]];
    }
    return menu;
}

- (void)send:(NSMenuItem *)sender {
    NSArray *entries = self.selectedFiles;
    if (!entries.count) return;
    NSInteger index = sender.tag;
    NSDictionary *target = index >= 0 && (NSUInteger)index < self.phones.count ? self.phones[index] : @{};
    NSPasteboard *board = [NSPasteboard pasteboardWithName:@"com.anwar.Nearo.share"];
    [board clearContents];
    [board setPropertyList:@{@"entries":entries, @"target":target, @"created":@(NSDate.date.timeIntervalSince1970)} forType:@"com.anwar.Nearo.items"];

    NSURL *app = NSBundle.mainBundle.bundleURL.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent;
    [NSWorkspace.sharedWorkspace openApplicationAtURL:app configuration:[NSWorkspaceOpenConfiguration configuration] completionHandler:^(NSRunningApplication *running, NSError *error) {
        if (running && !error) {
            [NSDistributedNotificationCenter.defaultCenter postNotificationName:@"com.anwar.Nearo.shareReady" object:nil];
        }
    }];
}
@end
