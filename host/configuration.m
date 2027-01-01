#import "native.h"
#import <Virtualization/Virtualization.h>

@interface VZLinuxRosettaDirectoryShare : NSObject
@end
@implementation VZLinuxRosettaDirectoryShare
+ (NSInteger)availability { return 0; }
@end

bool sl_rosetta(VZVirtualMachineConfiguration *config) { return !config; }
void sl_shares(VZVirtualMachineConfiguration *config) { (void)config; }

bool sl_disk(VZVirtualMachineConfiguration *config, const uint8_t *path, size_t size, bool writable, bool fullSync) {
    config.disks = [config.disks arrayByAddingObject:@{@"path": sl_text(path, size), @"writable": @(writable), @"full": @(fullSync)}];
    return true;
}

size_t sl_address(uint8_t *text, size_t size) {
    NSData *address = [VZMACAddress.randomLocallyAdministeredAddress.string dataUsingEncoding:NSUTF8StringEncoding];
    if (address.length > size) return 0;
    memcpy(text, address.bytes, address.length);
    return address.length;
}

bool sl_network(VZVirtualMachineConfiguration *config, const uint8_t *text, size_t size) {
    NSString *string = sl_text(text, size);
    VZMACAddress *address = string ? [[VZMACAddress alloc] initWithString:string] : nil;
    if (!address.isLocallyAdministeredAddress || !address.isUnicastAddress) return false;
    VZVirtioNetworkDeviceConfiguration *network = [VZVirtioNetworkDeviceConfiguration new];
    network.MACAddress = address;
    config.networkDevices = @[network];
    return true;
}

void sl_linux(VZVirtualMachineConfiguration *config, const uint8_t *kernel, size_t kernelSize,
              const uint8_t *commandLine, size_t commandLineSize) {
    config.kernel = sl_text(kernel, kernelSize);
    config.commandLine = sl_text(commandLine, commandLineSize);
}

bool sl_validate(VZVirtualMachineConfiguration *config) { return config.kernel != nil; }
