#include <stddef.h>
#include <stdint.h>

typedef void (*NearoRequestHandler)(const uint8_t *bytes, size_t length, void *ticket);
void *nearo_service_start(const char *profile, NearoRequestHandler handler, char **error);
void nearo_service_stop(void *server);
void nearo_free_error(char *error);
void nearo_service_reply(void *ticket, const uint8_t *metadata, size_t length, const uint8_t *content, size_t count);

#include <stdbool.h>
typedef void (*NearoPhoneResult)(void *context, const uint8_t *bytes, size_t length);
bool nearo_phone_call(void *history, const char *operation, const uint8_t *input, size_t length, void *context, NearoPhoneResult output);
void *nearo_history_new(void);
void nearo_history_free(void *history);
int32_t nearo_discovery_socket(uint16_t port, bool udp, bool loopback);

void *nearo_clipboard_new(void);
void nearo_clipboard_free(void *handle);
bool nearo_clipboard_change(void *handle, const uint8_t *bytes, size_t length, uint8_t source, int64_t timestamp, int64_t now);
