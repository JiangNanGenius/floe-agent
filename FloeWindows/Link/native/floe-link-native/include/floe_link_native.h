// SPDX-License-Identifier: MPL-2.0
#ifndef FLOE_LINK_NATIVE_H
#define FLOE_LINK_NATIVE_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
/* iroh 1.2, ALPN floe/device-link/1. ABI 1. Link libfloe_link_native.so
 * on Linux. Caller supplies a persistent, protected 32-byte identity.
 * Status 0 = success, -13 = timeout. Other errors in src/error.rs.
 * Returned char** are allocated UTF-8 JSON (including IDs as JSON strings).
 * Only last_error is borrowed, until next call on the same OS thread.
 * Endpoint may serve multiple threads. Serialize ALL uses of each connection.
 * No free until outstanding calls return. Stop accepting before endpoint free.
 * Check authenticated remote_id and enforce pairing/grants on every exchange.
 * A timed out mutation may already have run. Query its receipt before retry.
 */
typedef struct FloeEndpoint FloeEndpoint;
typedef struct FloeConnection FloeConnection;
uint32_t floe_link_abi_version(void);
const char *floe_link_last_error(void);
void floe_link_string_free(char *);
void floe_link_buffer_free(uint8_t *, size_t);
int32_t floe_canonical_endpoint_id(const char *, char **);
/* Relay modes 0 disabled, 1 public, 2 custom HTTPS. Optional bind is IP:port. */
int32_t floe_endpoint_create(const uint8_t *, size_t, uint32_t, const char *relay,
                             const char *bind, FloeEndpoint **);
int32_t floe_endpoint_free(FloeEndpoint *);
int32_t floe_endpoint_id(const FloeEndpoint *, char **);
int32_t floe_endpoint_relay_urls(const FloeEndpoint *, char **);
int32_t floe_endpoint_listening_port(const FloeEndpoint *, uint16_t *);
int32_t floe_endpoint_address(const FloeEndpoint *, int32_t direct, char **);
int32_t floe_endpoint_wait_online(const FloeEndpoint *, uint64_t ms);
int32_t floe_endpoint_accept(const FloeEndpoint *, uint64_t ms, FloeConnection **);
int32_t floe_endpoint_connect(const FloeEndpoint *, const char *address_json,
                              uint64_t ms, FloeConnection **);
void floe_connection_free(FloeConnection *);
int32_t floe_connection_remote_id(const FloeConnection *, char **);
/* Each successful accept_request requires one respond or discard before the
 * next accept. Free returned buffers with the exact reported byte length.
 * Request and response must each be 1..1048576 bytes. */
int32_t floe_connection_accept_request(FloeConnection *, uint64_t ms, uint8_t **, size_t *);
int32_t floe_connection_respond(FloeConnection *, const uint8_t *, size_t);
int32_t floe_connection_discard(FloeConnection *);
int32_t floe_connection_request(FloeConnection *, const uint8_t *, size_t, uint64_t ms,
                                uint8_t **, size_t *);
int32_t floe_connection_close(FloeConnection *, uint64_t reserved);
#ifdef __cplusplus
}
#endif
#endif
