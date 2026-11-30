#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>

uint8_t *nearo_photo_jpeg(const uint8_t *bytes,size_t length,uint32_t bound,size_t *size) {
    @autoreleasepool {
        NSData *input = [NSData dataWithBytesNoCopy:(void *)bytes length:length freeWhenDone:NO];
        CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)input,NULL);
        if (!source) return NULL;
        NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source,0,NULL));
        NSNumber *width = props[(__bridge NSString *)kCGImagePropertyPixelWidth];
        NSNumber *height = props[(__bridge NSString *)kCGImagePropertyPixelHeight];
        if (width.unsignedLongLongValue > 32768 || height.unsignedLongLongValue > 32768) {
            CFRelease(source); return NULL;
        }
        NSDictionary *options = @{(__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways:@YES,
            (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform:@YES,
            (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize:@(bound)};
        CGImageRef image = CGImageSourceCreateThumbnailAtIndex(source,0,(__bridge CFDictionaryRef)options);
        CFRelease(source);
        if (!image) return NULL;
        NSMutableData *output = [NSMutableData data];
        CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)output,CFSTR("public.jpeg"),1,NULL);
        if (!dest) { CGImageRelease(image); return NULL; }
        NSDictionary *encoding = @{(__bridge NSString *)kCGImageDestinationLossyCompressionQuality:@0.82};
        CGImageDestinationAddImage(dest,image,(__bridge CFDictionaryRef)encoding);
        BOOL ok = CGImageDestinationFinalize(dest);
        CGImageRelease(image); CFRelease(dest);
        if (!ok || !output.length || output.length > (12 << 20)) return NULL;
        uint8_t *result = malloc(output.length);
        if (result) { memcpy(result,output.bytes,output.length); *size=output.length; }
        return result;
    }
}
