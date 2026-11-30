#import <Foundation/Foundation.h>
#import <CoreBluetooth/CoreBluetooth.h>
#import <IOBluetooth/IOBluetooth.h>
typedef int (*Step)(void *, const uint8_t *,size_t,uint8_t *,size_t);
@interface NearoPhoneBook : NSObject <IOBluetoothRFCOMMChannelDelegate,CBCentralManagerDelegate>
@property (strong) IOBluetoothDevice *device;
@property (strong) IOBluetoothRFCOMMChannel *channel;
@property (strong) CBCentralManager *manager;
@property int status;
@property void *context;
@property Step step;
@end
@implementation NearoPhoneBook
- (void)centralManagerDidUpdateState:(CBCentralManager *)central { }
- (void)sdpQueryComplete:(IOBluetoothDevice *)device status:(IOReturn)status {
    BluetoothRFCOMMChannelID channelID=0;
    IOBluetoothSDPServiceRecord *record=[device getServiceRecordForUUID:[IOBluetoothSDPUUID uuid16:0x112f]];
    if(status || !record || [record getRFCOMMChannelID:&channelID]){self.status=-3;return;}
    IOBluetoothRFCOMMChannel *channel=nil;
    if([device openRFCOMMChannelAsync:&channel withChannelID:channelID delegate:self]){self.status=-3;return;}
    self.channel=channel;
}
- (void)advance:(const uint8_t *)bytes length:(size_t)length {
    uint8_t output[256];
    int count=self.step(self.context,bytes,length,output,sizeof(output));
    if(count<0){self.status=count;return;}
    if(count>0 && [self.channel writeSync:output length:(UInt16)count])self.status=-3;
}
- (void)rfcommChannelOpenComplete:(IOBluetoothRFCOMMChannel *)channel status:(IOReturn)status {
    self.channel=channel;if(status){self.status=-3;return;}[self advance:NULL length:0];
}
- (void)rfcommChannelData:(IOBluetoothRFCOMMChannel *)channel data:(void *)data length:(size_t)len {[self advance:data length:len];}
- (void)rfcommChannelClosed:(IOBluetoothRFCOMMChannel *)channel {if(!self.status)self.status=-3;}
@end

int nearo_phonebook(const char *name,void *context,Step step) {
    @autoreleasepool {
        NearoPhoneBook *session=[NearoPhoneBook new];
        NSDate *until=[NSDate dateWithTimeIntervalSinceNow:50];
        if(CBManager.authorization==CBManagerAuthorizationNotDetermined){
            session.manager=[[CBCentralManager alloc] initWithDelegate:session queue:nil];
            while(CBManager.authorization==CBManagerAuthorizationNotDetermined && until.timeIntervalSinceNow>0)
                [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        }
        if(CBManager.authorization!=CBManagerAuthorizationAllowedAlways)return -2;
        NSString *wanted=[NSString stringWithUTF8String:name];
        for(IOBluetoothDevice *phone in IOBluetoothDevice.pairedDevices){
            if(!phone.name || [phone.name caseInsensitiveCompare:wanted]!=NSOrderedSame)continue;
            if(session.device && ![phone.addressString isEqual:session.device.addressString])return -4;
            session.device=phone;
        }
        if(!session.device)return -4;
        session.context=context;session.step=step;
        if([session.device performSDPQuery:session uuids:@[[IOBluetoothSDPUUID uuid16:0x112f]]])return -3;
        while(!session.status && until.timeIntervalSinceNow>0){
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        }
        [session.channel setDelegate:nil];[session.channel closeChannel];
        return session.status==-1 ? 0 : session.status ?: -5;
    }
}
