#pragma once
/* Minimal iOS <xpc/xpc.h> subset for Linux iPhoneOS 16.5 SDK cross-builds of AppleAuthStoreCompat.mm. */
#include <dispatch/dispatch.h>
#include <os/object.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if OS_OBJECT_USE_OBJC
OS_OBJECT_DECL(xpc_object);
#define XPC_RETURNS_RETAINED OS_OBJECT_RETURNS_RETAINED
#else
typedef void *xpc_object_t;
#define XPC_RETURNS_RETAINED
#endif

typedef const struct _xpc_type_s *xpc_type_t;
typedef xpc_object_t xpc_connection_t;
typedef xpc_object_t xpc_endpoint_t;
typedef void (^xpc_handler_t)(xpc_object_t object);

XPC_RETURNS_RETAINED xpc_connection_t xpc_connection_create(const char *name, dispatch_queue_t targetq);
XPC_RETURNS_RETAINED xpc_endpoint_t xpc_endpoint_create(xpc_connection_t connection);
XPC_RETURNS_RETAINED xpc_connection_t xpc_connection_create_from_endpoint(xpc_endpoint_t endpoint);
void xpc_connection_set_target_queue(xpc_connection_t connection, dispatch_queue_t targetq);
void xpc_connection_set_event_handler(xpc_connection_t connection, xpc_handler_t handler);
void xpc_connection_cancel(xpc_connection_t connection);
void xpc_connection_resume(xpc_connection_t connection);
void xpc_release(xpc_object_t object);

#ifdef __cplusplus
}
#endif
