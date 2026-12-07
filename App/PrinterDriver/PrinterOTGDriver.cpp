#include <os/log.h>
#include <DriverKit/IOLib.h>
#include <DriverKit/IOUserServer.h>
#include <DriverKit/IOBufferMemoryDescriptor.h>
#include <DriverKit/OSData.h>
#include <USBDriverKit/IOUSBHostInterface.h>
#include <USBDriverKit/IOUSBHostPipe.h>
#include <USBDriverKit/AppleUSBDescriptorParsing.h>

#include "PrinterOTGDriver.h"
#include "PrinterOTGUserClient.h"

// Keep in sync with USBPrinterClient.swift.
static const uint64_t kPrintSelector = 0;
static const uint32_t kMaxChunk = 4096;
// Old printers can stall while the head moves or paper feeds.
static const uint32_t kTimeoutMs = 60000;

struct PrinterOTGDriver_IVars {
    IOUSBHostInterface *interface = nullptr;
    IOUSBHostPipe *bulkOut = nullptr;
    IOBufferMemoryDescriptor *buffer = nullptr;
};

bool PrinterOTGDriver::init()
{
    if (!super::init()) return false;
    ivars = IONewZero(PrinterOTGDriver_IVars, 1);
    return ivars != nullptr;
}

kern_return_t IMPL(PrinterOTGDriver, Start)
{
    kern_return_t ret = Start(provider, SUPERDISPATCH);
    if (ret != kIOReturnSuccess) return ret;

    ivars->interface = OSDynamicCast(IOUSBHostInterface, provider);
    if (ivars->interface == nullptr) return kIOReturnNoDevice;
    ivars->interface->retain();

    ret = ivars->interface->Open(this, 0, nullptr);
    if (ret != kIOReturnSuccess) return ret;

    // Find the first bulk OUT endpoint of the printer interface.
    const IOUSBConfigurationDescriptor *config = ivars->interface->CopyConfigurationDescriptor();
    const IOUSBInterfaceDescriptor *intf = ivars->interface->GetInterfaceDescriptor(config);
    const IOUSBEndpointDescriptor *ep = nullptr;
    uint8_t address = 0;
    while (config && intf && (ep = IOUSBGetNextEndpointDescriptor(config, intf, reinterpret_cast<const IOUSBDescriptorHeader *>(ep))) != nullptr) {
        if (IOUSBGetEndpointType(ep) == kIOUSBEndpointTypeBulk && IOUSBGetEndpointDirection(ep) == kIOUSBEndpointDirectionOut) {
            address = IOUSBGetEndpointAddress(ep);
            break;
        }
    }
    if (config) IOUSBHostFreeDescriptor(config);
    if (address == 0) {
        os_log(OS_LOG_DEFAULT, "PrinterOTG: no bulk OUT endpoint");
        return kIOReturnNotFound;
    }

    ret = ivars->interface->CopyPipe(address, &ivars->bulkOut);
    if (ret != kIOReturnSuccess) return ret;
    ret = ivars->interface->CreateIOBuffer(kIOMemoryDirectionOut, kMaxChunk, &ivars->buffer);
    if (ret != kIOReturnSuccess) return ret;

    os_log(OS_LOG_DEFAULT, "PrinterOTG: printer ready on endpoint 0x%02x", address);
    // Publishes the service so the app can find it by name and open a user client.
    return RegisterService();
}

kern_return_t IMPL(PrinterOTGDriver, Stop)
{
    if (ivars->interface) ivars->interface->Close(this, 0);
    return Stop(provider, SUPERDISPATCH);
}

void PrinterOTGDriver::free()
{
    if (ivars) {
        OSSafeReleaseNULL(ivars->buffer);
        OSSafeReleaseNULL(ivars->bulkOut);
        OSSafeReleaseNULL(ivars->interface);
        IOSafeDeleteNULL(ivars, PrinterOTGDriver_IVars, 1);
    }
    super::free();
}

kern_return_t IMPL(PrinterOTGDriver, NewUserClient)
{
    IOService *client = nullptr;
    kern_return_t ret = Create(this, "UserClientProperties", &client);
    if (ret != kIOReturnSuccess) return ret;
    *userClient = OSDynamicCast(IOUserClient, client);
    if (*userClient == nullptr) {
        client->release();
        return kIOReturnError;
    }
    return kIOReturnSuccess;
}

kern_return_t PrinterOTGDriver::WriteToPrinter(const void *bytes, uint32_t length)
{
    if (ivars->bulkOut == nullptr || ivars->buffer == nullptr) return kIOReturnNotReady;
    if (length > kMaxChunk) return kIOReturnBadArgument;

    uint64_t addr = 0, len = 0;
    kern_return_t ret = ivars->buffer->Map(0, 0, 0, 0, &addr, &len);
    if (ret != kIOReturnSuccess) return ret;
    memcpy(reinterpret_cast<void *>(addr), bytes, length);
    ivars->buffer->SetLength(length);

    uint32_t sent = 0;
    ret = ivars->bulkOut->IO(ivars->buffer, length, &sent, kTimeoutMs);
    if (ret == kIOUSBPipeStalled) {
        // Printer stalled (paper out, busy): clear and retry once.
        ivars->bulkOut->ClearStall(true);
        ret = ivars->bulkOut->IO(ivars->buffer, length, &sent, kTimeoutMs);
    }
    if (ret == kIOReturnSuccess && sent != length) ret = kIOReturnUnderrun;
    return ret;
}

// MARK: - User client

struct PrinterOTGUserClient_IVars {
    PrinterOTGDriver *driver = nullptr;
};

bool PrinterOTGUserClient::init()
{
    if (!super::init()) return false;
    ivars = IONewZero(PrinterOTGUserClient_IVars, 1);
    return ivars != nullptr;
}

kern_return_t IMPL(PrinterOTGUserClient, Start)
{
    kern_return_t ret = Start(provider, SUPERDISPATCH);
    if (ret != kIOReturnSuccess) return ret;
    ivars->driver = OSDynamicCast(PrinterOTGDriver, provider);
    return ivars->driver ? kIOReturnSuccess : kIOReturnError;
}

kern_return_t IMPL(PrinterOTGUserClient, Stop)
{
    return Stop(provider, SUPERDISPATCH);
}

void PrinterOTGUserClient::free()
{
    IOSafeDeleteNULL(ivars, PrinterOTGUserClient_IVars, 1);
    super::free();
}

kern_return_t PrinterOTGUserClient::ExternalMethod(uint64_t selector,
                                                   IOUserClientMethodArguments *arguments,
                                                   const IOUserClientMethodDispatch *dispatch,
                                                   OSObject *target,
                                                   void *reference)
{
    if (selector != kPrintSelector) return kIOReturnUnsupported;
    OSData *input = arguments->structureInput;
    if (input == nullptr || input->getLength() == 0) return kIOReturnBadArgument;
    return ivars->driver->WriteToPrinter(input->getBytesNoCopy(), static_cast<uint32_t>(input->getLength()));
}
