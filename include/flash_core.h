#ifndef FLASH_CORE_H
#define FLASH_CORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct FlashCore FlashCore;

/* One UTF-8 JSON event, valid only during the call. Any thread. */
typedef void (*flash_event_fn)(void *context, const char *json, size_t length);

FlashCore  *flash_core_new(flash_event_fn on_event, void *context);
int32_t     flash_core_send(const FlashCore *core, const char *json, size_t length); /* 0 ok, -1 rejected */
void        flash_core_free(FlashCore *core);  /* no callback runs after this returns */
const char *flash_core_version(void);           /* static, NUL-terminated */

#ifdef __cplusplus
}
#endif

#endif /* FLASH_CORE_H */
