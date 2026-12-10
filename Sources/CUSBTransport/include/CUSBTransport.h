//
//  CUSBTransport.h
//  CUSBTransport
//
//  Thin IOKit layer for MacMTP: read-only USB enumeration, attach/detach
//  notification, and timed bulk transfers over one interface.
//

#ifndef CUSBTransport_h
#define CUSBTransport_h

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define CUSBX_MAX_INTERFACES 16
#define CUSBX_MAX_HOLDERS 4

/// One interface of a USB device, as described by its descriptor.
typedef struct {
    uint8_t number;
    uint8_t alternate_setting;
    uint8_t interface_class;
    uint8_t subclass;
    uint8_t protocol;
    uint8_t num_endpoints;
    /// Kernel driver holding the interface exclusively, or empty.
    char exclusive_owner[96];
} cusbx_interface;

/// A USB device as it appears in the I/O Registry. Nothing here opens the device.
typedef struct {
    uint64_t registry_id;
    uint16_t vendor_id;
    uint16_t product_id;
    uint16_t device_class;
    uint32_t location_id;
    uint8_t  speed;
    char     product[128];
    char     manufacturer[128];
    char     serial[128];
    uint8_t  interface_count;
    cusbx_interface interfaces[CUSBX_MAX_INTERFACES];
    /// Processes with a user client attached to the device or an interface of it, as
    /// "pid 431, ptpcamera": which app has the device open.
    uint8_t  holder_count;
    char     holders[CUSBX_MAX_HOLDERS][128];
} cusbx_device;

/// Result codes used besides IOReturns. IOReturns are negative; these are positive.
enum {
    CUSBX_OK = 0,
    CUSBX_ERR_NOT_FOUND = 1001,    ///< no device with that registry ID, or no such interface
    CUSBX_ERR_BUSY = 1002,         ///< another process holds the device or interface
    CUSBX_ERR_NO_ENDPOINTS = 1003, ///< interface has no bulk in/out pair
    CUSBX_ERR_CLOSED = 1004,
    CUSBX_ERR_TIMEOUT = 1005,
    CUSBX_ERR_ABORTED = 1006,
    CUSBX_ERR_INVALID = 1007,
};

/// Lists attached USB devices without opening any of them.
/// Returns the number of devices written to `out`, or a negative IOReturn.
int cusbx_list_devices(cusbx_device *out, int max_devices);

/// Starts watching for USB devices being added or removed.
int cusbx_start_watching(void);
/// Blocks until a device is added or removed, or `timeout_ms` elapses.
/// Returns 1 on a change, 0 on timeout, or a negative IOReturn if watching isn't active.
int cusbx_wait_for_change(uint32_t timeout_ms);
/// Makes `cusbx_wait_for_change` return 1 right away.
void cusbx_wake(void);
void cusbx_stop_watching(void);

typedef struct cusbx_transport cusbx_transport;

/// Opens `interface_number` on the device identified by `registry_id` exclusively and
/// locates its bulk-in, bulk-out and (optional) interrupt-in pipes.
int cusbx_open(cusbx_transport **out_transport, uint64_t registry_id, int interface_number);
void cusbx_close(cusbx_transport *transport);

/// Receives up to `*size` bytes on the bulk-in pipe; `*size` receives the byte count.
/// Blocks until data arrives or the timeouts (ms, 0 = unlimited) expire.
int cusbx_bulk_read(cusbx_transport *transport, uint8_t *buffer, uint32_t *size,
                    uint32_t no_data_timeout_ms, uint32_t completion_timeout_ms);
/// Sends `size` bytes on the bulk-out pipe. A size of 0 sends a zero-length packet.
int cusbx_bulk_write(cusbx_transport *transport, const uint8_t *buffer, uint32_t size, uint32_t timeout_ms);
/// Receives one event packet on the interrupt-in pipe, of up to `*size` bytes.
/// macOS can't put a timeout on an interrupt pipe, so this waits until an event arrives or the
/// transport is aborted or closed, whatever `timeout_ms` says.
int cusbx_interrupt_read(cusbx_transport *transport, uint8_t *buffer, uint32_t *size, uint32_t timeout_ms);
/// Unblocks pending transfers from another thread. The transport stays usable.
int cusbx_abort(cusbx_transport *transport);
/// Asks the Mac to re-enumerate the device, which has the effect of unplugging and replugging it.
int cusbx_reset_device(cusbx_transport *transport);

uint32_t cusbx_max_packet_size_in(const cusbx_transport *transport);
uint32_t cusbx_max_packet_size_out(const cusbx_transport *transport);

#ifdef __cplusplus
}
#endif

#endif /* CUSBTransport_h */
