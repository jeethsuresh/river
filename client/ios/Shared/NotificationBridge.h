#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
void river_ios_set_callbacks(intptr_t (*load)(const char *, uint8_t *, size_t), bool (*save)(const char *, const char *));
char *river_ios_notification(const char *ticket);
void river_ios_string_free(char *value);
