#ifndef LOCALSEND_BRIDGE_H
#define LOCALSEND_BRIDGE_H

/// Called from an arbitrary background thread for every engine event.
/// `json` is only valid during the call.
typedef void (*localsend_event_callback)(void *context, const char *json);

/// Generates the identity of a new device as JSON, or returns NULL. Free it with
/// localsend_free_string.
char *localsend_generate_identity(void);
void localsend_free_string(char *string);

/// Starts the engine. Returns NULL when it could not start; the reason is
/// delivered to `callback` as a `failed` event before this returns.
void *localsend_start(const char *config_json,
                      localsend_event_callback callback,
                      void *context);

/// Queues a command. Never blocks.
void localsend_command(void *engine, const char *command_json);

/// Stops the engine and frees it. Blocks until the ports are released.
/// `callback` is not called any more once this has returned.
void localsend_stop(void *engine);

#endif
