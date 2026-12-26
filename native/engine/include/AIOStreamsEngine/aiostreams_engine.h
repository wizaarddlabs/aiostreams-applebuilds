// The iOS app's link to AIOStreams' torrent and usenet engine (native/engine/src/lib.rs).
#ifndef AIOSTREAMS_ENGINE_H
#define AIOSTREAMS_ENGINE_H

#include <stdbool.h>

typedef void (*aio_engine_emit)(void *context, const char *json);

/// The engine's release, to free with aio_engine_free.
char *aio_engine_version(void);

/// Starts the host unless one runs, with its state and cache in `dir`; `profile` is "phone", "tv" or
/// "lite". `emit` is called on the host's threads with `context` and JSON for the page. Waits for a
/// host stopped just before to let go of `dir`, for up to five seconds.
bool aio_engine_start(const char *dir, const char *profile, aio_engine_emit emit, void *context);

/// Stops the host and every stream it serves, before iOS suspends the app and takes its sockets;
/// aio_engine_start starts another. Waits up to two seconds for it. False when none ran.
bool aio_engine_stop(void);

/// A page message as JSON; false when it is none of the host's.
bool aio_engine_send(const char *json);

void aio_engine_free(char *text);

#endif
