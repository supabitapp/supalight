#import "native.h"
#import <Virtualization/Virtualization.h>

static NSURL *file(const uint8_t *path, size_t size) {
    return [NSURL fileURLWithPath:sl_text(path, size)];
}

static NSURL *directory(const uint8_t *path, size_t size) {
    return [NSURL fileURLWithPath:sl_text(path, size) isDirectory:YES].URLByResolvingSymlinksInPath;
}

static bool rejected(NSError *error) {
    fprintf(stderr, "VM configuration: %s\n", error.localizedDescription.UTF8String);
    return false;
}

static void share(VZVirtualMachineConfiguration *config, NSString *tag, VZDirectoryShare *content) {
    VZVirtioFileSystemDeviceConfiguration *device = [[VZVirtioFileSystemDeviceConfiguration alloc] initWithTag:tag];
    device.share = content;
    config.directorySharingDevices = [config.directorySharingDevices arrayByAddingObject:device];
}

bool sl_encloses(const uint8_t *path, size_t size, const uint8_t *item, size_t itemSize) {
    NSURLRelationship relation;
    return ![NSFileManager.defaultManager getRelationship:&relation ofDirectoryAtURL:directory(path, size)
                                               toItemAtURL:directory(item, itemSize) error:NULL]
        || relation != NSURLRelationshipOther;
}

bool sl_rosetta(VZVirtualMachineConfiguration *config) {
    NSError *error;
    VZLinuxRosettaDirectoryShare *rosetta = [[VZLinuxRosettaDirectoryShare alloc] initWithError:&error];
    if (!rosetta) return rejected(error);
    rosetta.options = [[VZLinuxRosettaUnixSocketCachingOptions alloc] init];
    share(config, @"rosetta", rosetta);
    return true;
}

void sl_share(VZVirtualMachineConfiguration *config, const uint8_t *path, size_t size, bool writable) {
    VZSharedDirectory *shared = [[VZSharedDirectory alloc] initWithURL:directory(path, size) readOnly:!writable];
    share(config, @"workspace", [[VZSingleDirectoryShare alloc] initWithDirectory:shared]);
}

bool sl_disk(VZVirtualMachineConfiguration *config, const uint8_t *path, size_t size, bool writable, bool fullSync) {
    NSError *error;
    VZDiskImageStorageDeviceAttachment *disk = [[VZDiskImageStorageDeviceAttachment alloc] initWithURL:file(path, size)
        readOnly:!writable cachingMode:VZDiskImageCachingModeCached
        synchronizationMode:fullSync ? VZDiskImageSynchronizationModeFull : VZDiskImageSynchronizationModeFsync
        error:&error];
    if (!disk) return rejected(error);
    config.storageDevices = [config.storageDevices arrayByAddingObject:
        [[VZVirtioBlockDeviceConfiguration alloc] initWithAttachment:disk]];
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
    VZVirtioNetworkDeviceConfiguration *network = [[VZVirtioNetworkDeviceConfiguration alloc] init];
    network.MACAddress = address;
    network.attachment = [[VZNATNetworkDeviceAttachment alloc] init];
    config.networkDevices = @[network];
    return true;
}

void sl_linux(VZVirtualMachineConfiguration *config, const uint8_t *kernel, size_t kernelSize,
              const uint8_t *initrd, size_t initrdSize, const uint8_t *commandLine, size_t commandLineSize) {
    VZLinuxBootLoader *loader = [[VZLinuxBootLoader alloc] initWithKernelURL:file(kernel, kernelSize)];
    loader.initialRamdiskURL = file(initrd, initrdSize);
    loader.commandLine = sl_text(commandLine, commandLineSize);
    config.bootLoader = loader;
    config.socketDevices = @[[[VZVirtioSocketDeviceConfiguration alloc] init]];
    config.entropyDevices = @[[[VZVirtioEntropyDeviceConfiguration alloc] init]];
    VZVirtioConsoleDeviceSerialPortConfiguration *serial = [[VZVirtioConsoleDeviceSerialPortConfiguration alloc] init];
    serial.attachment = [[VZFileHandleSerialPortAttachment alloc] initWithFileHandleForReading:nil
        fileHandleForWriting:NSFileHandle.fileHandleWithStandardOutput];
    config.serialPorts = @[serial];
}

bool sl_validate(VZVirtualMachineConfiguration *config) {
    NSError *error;
    return [config validateWithError:&error] || rejected(error);
}
