#import <Virtualization/Virtualization.h>
#include "../guest/swap.h"
#include <objc/runtime.h>
#include <sys/mman.h>

#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 270000
API_AVAILABLE(macos(27.0))
@interface SLSwap : NSObject <VZCustomVirtioDeviceConfigurationDelegate, VZCustomVirtioDeviceDelegate> {
    void *_blocks[SL_SWAP_MAX_CHUNKS];
    bool _busy[SL_SWAP_MAX_CHUNKS];
}
@property(nonatomic) BOOL ready;
@end

static void *allocateBlock(void) {
    return mmap(NULL, SL_SWAP_CHUNK, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
}

static VZVirtioDeviceSpecificConfiguration *state(uint8_t value) API_AVAILABLE(macos(27.0)) {
    NSData *data = [NSData dataWithBytes:&value length:sizeof(value)];
    return [[VZVirtioDeviceSpecificConfiguration alloc] initWithConfigurationData:data];
}

@implementation SLSwap
- (void)dealloc {
    for (unsigned i = 0; i < SL_SWAP_MAX_CHUNKS; i++) {
        if (_blocks[i]) munmap(_blocks[i], SL_SWAP_CHUNK);
    }
}

- (void)customVirtioConfiguration:(VZCustomVirtioDeviceConfiguration *)configuration didCreateDevice:(VZCustomVirtioDevice *)device {
    device.delegate = self;
}

- (void)customVirtioDeviceDidAcceptDriverOk:(VZCustomVirtioDevice *)device {
    if (_blocks[0]) return;
    VZVirtioSharedMemoryRegion *region = device.sharedMemoryRegions.firstObject;
    unsigned count = (unsigned)(region.size / SL_SWAP_CHUNK);
    __block unsigned pending = count;
    for (unsigned i = 0; i < count; i++) {
        void *block = allocateBlock();
        if (block == MAP_FAILED) {
            perror("Cannot reserve swap memory");
            return;
        }
        _blocks[i] = block;
        [region mapMemory:block atOffset:(uint64_t)i * SL_SWAP_CHUNK size:SL_SWAP_CHUNK completionHandler:^(NSError *error) {
            if (error) {
                fprintf(stderr, "Cannot map swap memory: %s\n", error.localizedDescription.UTF8String);
                return;
            }
            if (--pending) return;
            self.ready = YES;
            [device updateDeviceSpecificConfiguration:state(1) completionHandler:^(NSError *failure) {
                if (failure) fprintf(stderr, "Cannot start paging: %s\n", failure.localizedDescription.UTF8String);
            }];
        }];
    }
}

- (void)releaseBlock:(unsigned)index region:(VZVirtioSharedMemoryRegion *)region request:(VZVirtioQueueElement *)request {
    void (^finish)(BOOL) = ^(BOOL mapped) {
        uint8_t status = mapped;
        self->_busy[index] = false;
        [request writeBuffer:&status exactLength:1 error:NULL];
        [request returnToQueue];
    };
    void *fresh = allocateBlock();
    if (fresh == MAP_FAILED) {
        finish(YES);
        return;
    }
    uint64_t offset = (uint64_t)index * SL_SWAP_CHUNK;
    _busy[index] = true;
    [region unmapMemoryAtOffset:offset size:SL_SWAP_CHUNK completionHandler:^(NSError *error) {
        if (error) {
            munmap(fresh, SL_SWAP_CHUNK);
            finish(YES);
            return;
        }
        [region mapMemory:fresh atOffset:offset size:SL_SWAP_CHUNK completionHandler:^(NSError *failure) {
            if (failure) {
                munmap(fresh, SL_SWAP_CHUNK);
                [region mapMemory:self->_blocks[index] atOffset:offset size:SL_SWAP_CHUNK completionHandler:^(NSError *restore) {
                    if (restore) fprintf(stderr, "Swap block unavailable: %s\n", restore.localizedDescription.UTF8String);
                    finish(!restore);
                }];
                return;
            }
            munmap(self->_blocks[index], SL_SWAP_CHUNK);
            self->_blocks[index] = fresh;
            finish(YES);
        }];
    }];
}

- (void)customVirtioDevice:(VZCustomVirtioDevice *)device didReceiveNotificationForQueue:(VZVirtioQueue *)queue {
    VZVirtioSharedMemoryRegion *region = device.sharedMemoryRegions.firstObject;
    VZVirtioQueueElement *request;
    while ((request = [queue nextElement])) {
        uint32_t index;
        if (!self.ready || request.readBuffersByteCount != sizeof(index) || request.writeBuffersByteCount != 1 ||
            ![request readBytesIntoBuffer:&index exactLength:sizeof(index) error:NULL] ||
            index >= region.size / SL_SWAP_CHUNK || _busy[index]) {
            [request returnToQueue];
            continue;
        }
        [self releaseBlock:index region:region request:request];
    }
}
@end
#endif

bool sl_swap(VZVirtualMachineConfiguration *config, uint64_t bytes) {
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 270000
    if (@available(macOS 27.0, *)) {
        if (!bytes || bytes % SL_SWAP_CHUNK || bytes / SL_SWAP_CHUNK > SL_SWAP_MAX_CHUNKS) return false;
        SLSwap *swap = [SLSwap new];
        VZCustomVirtioDeviceConfiguration *device = [VZCustomVirtioDeviceConfiguration new];
        device.deviceID = SL_SWAP_DEVICE;
        device.PCIClassID = 5;
        device.PCISubclassID = 0x80;
        device.virtioQueueCount = 1;
        device.deviceSpecificConfiguration = state(0);
        device.sharedMemoryRegions = @[[[VZVirtioSharedMemoryRegionConfiguration alloc] initWithRegionID:0 size:bytes]];
        device.provider = [[VZCustomVirtioDeviceDelegateProvider alloc] initWithDeviceQueue:dispatch_queue_create("swap", DISPATCH_QUEUE_SERIAL) delegate:swap];
        config.customVirtioDevices = @[device];
        objc_setAssociatedObject(config, @selector(customVirtioDevices), swap, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return true;
    }
#endif
    return false;
}
