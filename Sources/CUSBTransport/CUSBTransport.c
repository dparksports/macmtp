//
//  CUSBTransport.c
//  CUSBTransport
//
//  Thin IOKit layer for MacMTP: read-only USB enumeration, attach/detach
//  notification, and timed bulk transfers over one interface.
//
//  Enumeration only reads I/O Registry properties and never opens a device.
//  Opening goes through the IOUSBLib user clients that macOS still publishes on
//  IOUSBHostDevice / IOUSBHostInterface entries, the same path libusb takes.
//

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOCFBundle.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/usb/IOUSBHostFamilyDefinitions.h>
#include <IOKit/usb/IOUSBLib.h>
#include <IOKit/usb/USBSpec.h>
#include <dispatch/dispatch.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "CUSBTransport.h"

#if !defined(kIOUSBHostDeviceClassName)
#define kIOUSBHostDeviceClassName "IOUSBHostDevice"
#endif
#if !defined(kIOUSBHostInterfaceClassName)
#define kIOUSBHostInterfaceClassName "IOUSBHostInterface"
#endif

// Each interface version adds functions at the end, so the struct type matching the requested
// version ID is the one to call through.
#if defined(kIOUSBDeviceInterfaceID650)
#define CUSBX_DEVICE_INTERFACE_ID kIOUSBDeviceInterfaceID650
#define CUSBX_DEVICE_INTERFACE_TYPE IOUSBDeviceInterface650
#else
#define CUSBX_DEVICE_INTERFACE_ID kIOUSBDeviceInterfaceID320
#define CUSBX_DEVICE_INTERFACE_TYPE IOUSBDeviceInterface320
#endif

#if defined(kIOUSBInterfaceInterfaceID800)
#define CUSBX_INTERFACE_INTERFACE_ID kIOUSBInterfaceInterfaceID800
#define CUSBX_INTERFACE_INTERFACE_TYPE IOUSBInterfaceInterface800
#else
#define CUSBX_INTERFACE_INTERFACE_ID kIOUSBInterfaceInterfaceID500
#define CUSBX_INTERFACE_INTERFACE_TYPE IOUSBInterfaceInterface500
#endif

#if defined(kIOUSBTransactionTimeout)
#define CUSBX_TRANSACTION_TIMEOUT kIOUSBTransactionTimeout
#else
#define CUSBX_TRANSACTION_TIMEOUT kIOUSBPipeTimeout
#endif

struct cusbx_transport {
    IOCFPlugInInterface **device_plugin;
    CUSBX_DEVICE_INTERFACE_TYPE **device;
    bool device_open;
    IOCFPlugInInterface **interface_plugin;
    CUSBX_INTERFACE_INTERFACE_TYPE **interface;
    bool interface_open;
    bool closed;
    UInt8 pipe_bulk_in;
    UInt8 pipe_bulk_out;
    UInt8 pipe_interrupt_in;
    UInt32 max_packet_in;
    UInt32 max_packet_out;
    pthread_mutex_t lock;
    pthread_cond_t idle;
    int active_transfers;
};

// MARK: - Registry helpers

static CFTypeRef read_property(io_registry_entry_t entry, const char *name) {
    CFStringRef key = CFStringCreateWithCString(kCFAllocatorDefault, name, kCFStringEncodingUTF8);
    CFTypeRef value = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0);
    CFRelease(key);
    return value;
}

static void read_string(io_registry_entry_t entry, const char *name, char *out, size_t capacity) {
    out[0] = '\0';
    CFTypeRef value = read_property(entry, name);
    if (!value) return;
    if (CFGetTypeID(value) == CFStringGetTypeID()) {
        if (!CFStringGetCString((CFStringRef)value, out, (CFIndex)capacity, kCFStringEncodingUTF8)) out[0] = '\0';
    }
    CFRelease(value);
}

static void read_number(io_registry_entry_t entry, const char *name, CFNumberType type, void *out) {
    CFTypeRef value = read_property(entry, name);
    if (!value) return;
    if (CFGetTypeID(value) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)value, type, out);
    CFRelease(value);
}

static void read_interface(io_registry_entry_t entry, cusbx_interface *info) {
    memset(info, 0, sizeof(*info));
    read_number(entry, "bInterfaceNumber", kCFNumberSInt8Type, &info->number);
    read_number(entry, "bAlternateSetting", kCFNumberSInt8Type, &info->alternate_setting);
    read_number(entry, "bInterfaceClass", kCFNumberSInt8Type, &info->interface_class);
    read_number(entry, "bInterfaceSubClass", kCFNumberSInt8Type, &info->subclass);
    read_number(entry, "bInterfaceProtocol", kCFNumberSInt8Type, &info->protocol);
    read_number(entry, "bNumEndpoints", kCFNumberSInt8Type, &info->num_endpoints);
    read_string(entry, "UsbExclusiveOwner", info->exclusive_owner, sizeof(info->exclusive_owner));
}

static bool is_usb_interface(io_object_t entry) {
    return IOObjectConformsTo(entry, kIOUSBHostInterfaceClassName) || IOObjectConformsTo(entry, kIOUSBInterfaceClassName);
}

static bool is_usb_device(io_object_t entry) {
    return IOObjectConformsTo(entry, kIOUSBHostDeviceClassName) || IOObjectConformsTo(entry, kIOUSBDeviceClassName);
}

/// Records each process that has a user client attached to `entry` or, two levels down, to
/// one of its interfaces. That is how another app "holds" a device, as Image Capture holds a
/// camera. Only reads the registry; opens nothing.
static void collect_holders(io_object_t entry, int depth, cusbx_device *info) {
    io_iterator_t children = IO_OBJECT_NULL;
    if (IORegistryEntryGetChildIterator(entry, kIOServicePlane, &children) != kIOReturnSuccess) return;
    io_object_t child;
    while ((child = IOIteratorNext(children))) {
        char creator[128];
        read_string(child, "IOUserClientCreator", creator, sizeof(creator));
        if (creator[0] != '\0' && info->holder_count < CUSBX_MAX_HOLDERS) {
            bool seen = false;
            for (int i = 0; i < info->holder_count; i++) {
                if (strncmp(info->holders[i], creator, sizeof(creator)) == 0) { seen = true; break; }
            }
            if (!seen) {
                memcpy(info->holders[info->holder_count], creator, sizeof(creator));
                info->holder_count++;
            }
        }
        if (depth < 2) collect_holders(child, depth + 1, info);
        IOObjectRelease(child);
    }
    IOObjectRelease(children);
}

// MARK: - Enumeration

int cusbx_list_devices(cusbx_device *out, int max_devices) {
    io_iterator_t devices = IO_OBJECT_NULL;
    kern_return_t result = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOUSBHostDeviceClassName), &devices);
    if (result != kIOReturnSuccess) return result;

    int count = 0;
    io_object_t device;
    while (count < max_devices && (device = IOIteratorNext(devices))) {
        cusbx_device *info = &out[count];
        memset(info, 0, sizeof(*info));

        IORegistryEntryGetRegistryEntryID(device, &info->registry_id);
        read_number(device, "idVendor", kCFNumberSInt16Type, &info->vendor_id);
        read_number(device, "idProduct", kCFNumberSInt16Type, &info->product_id);
        read_number(device, "bDeviceClass", kCFNumberSInt16Type, &info->device_class);
        read_number(device, "locationID", kCFNumberSInt32Type, &info->location_id);
        read_number(device, "USBSpeed", kCFNumberSInt8Type, &info->speed);
        read_string(device, "USB Product Name", info->product, sizeof(info->product));
        read_string(device, "USB Vendor Name", info->manufacturer, sizeof(info->manufacturer));
        read_string(device, "USB Serial Number", info->serial, sizeof(info->serial));

        io_iterator_t children = IO_OBJECT_NULL;
        if (IORegistryEntryGetChildIterator(device, kIOServicePlane, &children) == kIOReturnSuccess) {
            io_object_t child;
            while (info->interface_count < CUSBX_MAX_INTERFACES && (child = IOIteratorNext(children))) {
                cusbx_interface interface;
                read_interface(child, &interface);
                if (is_usb_interface(child) && interface.alternate_setting == 0) {
                    info->interfaces[info->interface_count++] = interface;
                }
                IOObjectRelease(child);
            }
            IOObjectRelease(children);
        }
        collect_holders(device, 0, info);

        IOObjectRelease(device);
        count++;
    }
    while ((device = IOIteratorNext(devices))) IOObjectRelease(device);
    IOObjectRelease(devices);
    return count;
}

// MARK: - Attach / detach notifications

static os_unfair_lock watch_lock = OS_UNFAIR_LOCK_INIT;
static IONotificationPortRef watch_port = NULL;
static dispatch_queue_t watch_queue = NULL;
// Created once and kept for the life of the process, so a waiter can never race its release.
static dispatch_semaphore_t watch_signal = NULL;
static io_iterator_t watch_added = IO_OBJECT_NULL;
static io_iterator_t watch_removed = IO_OBJECT_NULL;

static void devices_changed(void *refcon, io_iterator_t iterator) {
    io_object_t entry;
    while ((entry = IOIteratorNext(iterator))) IOObjectRelease(entry);
    dispatch_semaphore_signal(watch_signal);
}

int cusbx_start_watching(void) {
    os_unfair_lock_lock(&watch_lock);
    if (!watch_signal) watch_signal = dispatch_semaphore_create(0);

    bool ok = watch_signal && watch_port;
    if (!ok) {
        watch_queue = dispatch_queue_create("macmtp.usb-notify", NULL);
        watch_port = IONotificationPortCreate(kIOMainPortDefault);
        ok = watch_queue && watch_port && watch_signal;
        if (ok) IONotificationPortSetDispatchQueue(watch_port, watch_queue);

        // IOServiceMatching hands each dictionary to its notification, which releases it.
        if (ok && IOServiceAddMatchingNotification(watch_port, kIOMatchedNotification, IOServiceMatching(kIOUSBHostDeviceClassName),
                                                   devices_changed, NULL, &watch_added) == kIOReturnSuccess) {
            ok = IOServiceAddMatchingNotification(watch_port, kIOTerminatedNotification, IOServiceMatching(kIOUSBHostDeviceClassName),
                                                  devices_changed, NULL, &watch_removed) == kIOReturnSuccess;
        } else {
            ok = false;
        }
        if (ok) {
            // Draining the iterators arms them; that also fires the callback once, which callers tolerate.
            devices_changed(NULL, watch_added);
            devices_changed(NULL, watch_removed);
        } else {
            cusbx_stop_watching();
        }
    }

    os_unfair_lock_unlock(&watch_lock);
    return ok ? CUSBX_OK : kIOReturnError;
}

int cusbx_wait_for_change(uint32_t timeout_ms) {
    if (!watch_signal) return kIOReturnNotReady;
    dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)timeout_ms * NSEC_PER_MSEC);
    return dispatch_semaphore_wait(watch_signal, deadline) == 0 ? 1 : 0;
}

void cusbx_wake(void) {
    if (watch_signal) dispatch_semaphore_signal(watch_signal);
}

void cusbx_stop_watching(void) {
    os_unfair_lock_lock(&watch_lock);
    if (watch_added) { IOObjectRelease(watch_added); watch_added = IO_OBJECT_NULL; }
    if (watch_removed) { IOObjectRelease(watch_removed); watch_removed = IO_OBJECT_NULL; }
    if (watch_port) { IONotificationPortDestroy(watch_port); watch_port = NULL; }
    watch_queue = NULL;
    os_unfair_lock_unlock(&watch_lock);
}

// MARK: - Opening

/// Locates the registry entry of one interface of a device. Returns a reference the caller owns.
static io_service_t find_interface_service(io_service_t device, int interface_number) {
    io_iterator_t children = IO_OBJECT_NULL;
    if (IORegistryEntryGetChildIterator(device, kIOServicePlane, &children) != kIOReturnSuccess) return IO_OBJECT_NULL;

    io_object_t child, match = IO_OBJECT_NULL;
    while ((child = IOIteratorNext(children))) {
        cusbx_interface info;
        read_interface(child, &info);
        if (!match && is_usb_interface(child) && info.alternate_setting == 0 && info.number == interface_number) {
            match = child;
        } else {
            IOObjectRelease(child);
        }
    }
    IOObjectRelease(children);
    return match;
}

static kern_return_t create_plugin(io_service_t service, CFUUIDRef type, IOCFPlugInInterface ***plugin) {
    SInt32 score = 0;
    kern_return_t result = kIOReturnNotReady;
    // The first attempt can fail with "out of resources" on some devices; retrying clears it.
    for (int attempt = 0; attempt < 5; attempt++) {
        result = IOCreatePlugInInterfaceForService(service, type, kIOCFPlugInInterfaceID, plugin, &score);
        if (result == kIOReturnSuccess && *plugin) return kIOReturnSuccess;
        usleep(1000);
    }
    *plugin = NULL;
    return result;
}

static int locate_pipes(cusbx_transport *t) {
    UInt8 endpoint_count = 0;
    kern_return_t result = (*t->interface)->GetNumEndpoints(t->interface, &endpoint_count);
    if (result != kIOReturnSuccess) return result;

    t->pipe_bulk_in = 0;
    t->pipe_bulk_out = 0;
    t->pipe_interrupt_in = 0;
    for (UInt8 pipe = 1; pipe <= endpoint_count; pipe++) {
        UInt8 direction = 0, number = 0, type = 0, interval = 0;
        UInt16 max_packet = 0;
        result = (*t->interface)->GetPipeProperties(t->interface, pipe, &direction, &number, &type, &max_packet, &interval);
        if (result != kIOReturnSuccess) continue;
        if (type == kUSBBulk && direction == kUSBIn && !t->pipe_bulk_in) {
            t->pipe_bulk_in = pipe;
            t->max_packet_in = max_packet;
        } else if (type == kUSBBulk && direction == kUSBOut && !t->pipe_bulk_out) {
            t->pipe_bulk_out = pipe;
            t->max_packet_out = max_packet;
        } else if (type == kUSBInterrupt && direction == kUSBIn && !t->pipe_interrupt_in) {
            t->pipe_interrupt_in = pipe;
        }
    }

    if (t->pipe_bulk_in && t->pipe_bulk_out) return CUSBX_OK;

    // Still-image devices that publish no endpoint descriptors use the default bulk pipes.
    if (endpoint_count == 0) {
        t->pipe_bulk_in = 1;
        t->pipe_bulk_out = 1;
        t->max_packet_in = 64;
        t->max_packet_out = 64;
        return CUSBX_OK;
    }
    return CUSBX_ERR_NO_ENDPOINTS;
}

static int open_locked(cusbx_transport *t, uint64_t registry_id, int interface_number) {
    kern_return_t result;

    io_service_t device_service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(registry_id));
    if (!device_service) return CUSBX_ERR_NOT_FOUND;
    if (!is_usb_device(device_service)) {
        IOObjectRelease(device_service);
        return CUSBX_ERR_NOT_FOUND;
    }

    result = create_plugin(device_service, kIOUSBDeviceUserClientTypeID, &t->device_plugin);
    if (result != kIOReturnSuccess) {
        IOObjectRelease(device_service);
        return result == kIOReturnExclusiveAccess ? CUSBX_ERR_BUSY : result;
    }
    result = (*t->device_plugin)->QueryInterface(t->device_plugin, CFUUIDGetUUIDBytes(CUSBX_DEVICE_INTERFACE_ID), (LPVOID *)&t->device);
    if (result != kIOReturnSuccess || !t->device) {
        t->device = NULL;
        IOObjectRelease(device_service);
        return result;
    }

    // A device another process holds can often still be used at the interface level, so an
    // exclusive-access error here isn't fatal: USBInterfaceOpen below has the final say.
    result = (*t->device)->USBDeviceOpen(t->device);
    if (result == kIOReturnSuccess) {
        t->device_open = true;
    } else if (result != kIOReturnExclusiveAccess) {
        IOObjectRelease(device_service);
        return result;
    }

    io_service_t interface_service = find_interface_service(device_service, interface_number);
    IOObjectRelease(device_service);
    if (!interface_service) return CUSBX_ERR_NOT_FOUND;

    result = create_plugin(interface_service, kIOUSBInterfaceUserClientTypeID, &t->interface_plugin);
    IOObjectRelease(interface_service);
    if (result != kIOReturnSuccess) return result == kIOReturnExclusiveAccess ? CUSBX_ERR_BUSY : result;

    result = (*t->interface_plugin)->QueryInterface(t->interface_plugin, CFUUIDGetUUIDBytes(CUSBX_INTERFACE_INTERFACE_ID), (LPVOID *)&t->interface);
    if (result != kIOReturnSuccess || !t->interface) {
        t->interface = NULL;
        return result;
    }

    result = (*t->interface)->USBInterfaceOpen(t->interface);
    if (result != kIOReturnSuccess) return result == kIOReturnExclusiveAccess ? CUSBX_ERR_BUSY : result;
    t->interface_open = true;

    return locate_pipes(t);
}

int cusbx_open(cusbx_transport **out_transport, uint64_t registry_id, int interface_number) {
    *out_transport = NULL;
    cusbx_transport *t = calloc(1, sizeof(*t));
    if (!t) return kIOReturnNoMemory;
    pthread_mutex_init(&t->lock, NULL);
    pthread_cond_init(&t->idle, NULL);

    int status = open_locked(t, registry_id, interface_number);
    if (status != CUSBX_OK) {
        cusbx_close(t);
        return status;
    }
    *out_transport = t;
    return CUSBX_OK;
}

// MARK: - Transfers

static int begin_transfer(cusbx_transport *t) {
    pthread_mutex_lock(&t->lock);
    if (t->closed || !t->interface_open) {
        pthread_mutex_unlock(&t->lock);
        return CUSBX_ERR_CLOSED;
    }
    t->active_transfers++;
    pthread_mutex_unlock(&t->lock);
    return CUSBX_OK;
}

static void end_transfer(cusbx_transport *t) {
    pthread_mutex_lock(&t->lock);
    if (--t->active_transfers == 0) pthread_cond_broadcast(&t->idle);
    pthread_mutex_unlock(&t->lock);
}

/// A read that times out after delivering part of the data is still useful, so only a read
/// that delivered nothing reports a timeout.
static int finish_transfer(int status, bool delivered_nothing) {
    if (status == kIOReturnSuccess) return CUSBX_OK;
    if (status == CUSBX_TRANSACTION_TIMEOUT) return delivered_nothing ? CUSBX_ERR_TIMEOUT : CUSBX_OK;
    if (status == kIOReturnAborted) return CUSBX_ERR_ABORTED;
    return status;
}

int cusbx_bulk_read(cusbx_transport *t, uint8_t *buffer, uint32_t *size, uint32_t no_data_timeout_ms, uint32_t completion_timeout_ms) {
    int status = begin_transfer(t);
    if (status != CUSBX_OK) {
        *size = 0;
        return status;
    }
    UInt32 received = *size;
    status = (*t->interface)->ReadPipeTO(t->interface, t->pipe_bulk_in, buffer, &received, no_data_timeout_ms, completion_timeout_ms);
    *size = received;
    end_transfer(t);
    return finish_transfer(status, received == 0);
}

int cusbx_bulk_write(cusbx_transport *t, const uint8_t *buffer, uint32_t size, uint32_t timeout_ms) {
    int status = begin_transfer(t);
    if (status != CUSBX_OK) return status;
    status = (*t->interface)->WritePipeTO(t->interface, t->pipe_bulk_out, (void *)buffer, size, timeout_ms, timeout_ms);
    end_transfer(t);
    return finish_transfer(status, false);
}

int cusbx_interrupt_read(cusbx_transport *t, uint8_t *buffer, uint32_t *size, uint32_t timeout_ms) {
    int status = begin_transfer(t);
    if (status != CUSBX_OK) {
        *size = 0;
        return status;
    }
    if (!t->pipe_interrupt_in) {
        end_transfer(t);
        *size = 0;
        return CUSBX_ERR_INVALID;
    }
    // A read with a timeout is refused outright on an interrupt pipe, so this one waits for an
    // event and is stopped by `cusbx_abort` or `cusbx_close`, which is what the caller wants.
    (void)timeout_ms;
    UInt32 received = *size;
    status = (*t->interface)->ReadPipe(t->interface, t->pipe_interrupt_in, buffer, &received);
    *size = received;
    end_transfer(t);
    if (status == CUSBX_OK) return CUSBX_OK;
    // An abort while closing reads as "closed" to the caller, which is what it means.
    if (status == kIOReturnAborted) return t->closed ? CUSBX_ERR_CLOSED : CUSBX_ERR_ABORTED;
    return status;
}

int cusbx_abort(cusbx_transport *t) {
    if (!t->interface_open) return CUSBX_ERR_CLOSED;
    (*t->interface)->AbortPipe(t->interface, t->pipe_bulk_in);
    (*t->interface)->AbortPipe(t->interface, t->pipe_bulk_out);
    if (t->pipe_interrupt_in) (*t->interface)->AbortPipe(t->interface, t->pipe_interrupt_in);
    return CUSBX_OK;
}

int cusbx_reset_device(cusbx_transport *t) {
    if (!t->device) return CUSBX_ERR_CLOSED;
    kern_return_t result = (*t->device)->USBDeviceReEnumerate(t->device, 0);
    return result == kIOReturnSuccess ? CUSBX_OK : result;
}

uint32_t cusbx_max_packet_size_in(const cusbx_transport *t) { return t->max_packet_in; }
uint32_t cusbx_max_packet_size_out(const cusbx_transport *t) { return t->max_packet_out; }

// MARK: - Closing

void cusbx_close(cusbx_transport *t) {
    if (!t) return;

    pthread_mutex_lock(&t->lock);
    bool already_closed = t->closed;
    t->closed = true;
    pthread_mutex_unlock(&t->lock);
    if (already_closed) return;

    // Abort first so any blocked transfer returns, then wait for transfers to drain before
    // tearing down the objects they are using.
    if (t->interface_open) (void)cusbx_abort(t);
    struct timespec limit;
    clock_gettime(CLOCK_REALTIME, &limit);
    limit.tv_sec += 5;
    pthread_mutex_lock(&t->lock);
    while (t->active_transfers > 0) {
        if (pthread_cond_timedwait(&t->idle, &t->lock, &limit) != 0) break;
    }
    pthread_mutex_unlock(&t->lock);

    if (t->interface) {
        if (t->interface_open) {
            (*t->interface)->USBInterfaceClose(t->interface);
            t->interface_open = false;
        }
        (*t->interface)->Release(t->interface);
        t->interface = NULL;
    }
    if (t->interface_plugin) {
        (*t->interface_plugin)->Release(t->interface_plugin);
        t->interface_plugin = NULL;
    }
    if (t->device) {
        if (t->device_open) {
            (*t->device)->USBDeviceClose(t->device);
            t->device_open = false;
        }
        (*t->device)->Release(t->device);
        t->device = NULL;
    }
    if (t->device_plugin) {
        (*t->device_plugin)->Release(t->device_plugin);
        t->device_plugin = NULL;
    }

    pthread_mutex_destroy(&t->lock);
    pthread_cond_destroy(&t->idle);
    free(t);
}
