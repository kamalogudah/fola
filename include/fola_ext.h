#ifndef FOLA_EXT_H
#define FOLA_EXT_H
#include <stddef.h>
#include <stdint.h>
#define FOLA_EXT_ABI_VERSION 1u
#if defined(_WIN32)
#define FOLA_EXT_EXPORT __declspec(dllexport)
#else
#define FOLA_EXT_EXPORT __attribute__((visibility("default")))
#endif
#ifdef __cplusplus
extern "C" {
#endif
/* Return 0 on success and write result; nonzero raises RuntimeError. */
typedef int (*fola_ext_call)(const int64_t *args, size_t argc, int64_t *result);
typedef struct {
    const char *name;
    uint32_t arity;
    fola_ext_call call;
} fola_ext_method;
typedef struct {
    uint32_t version;
    const char *name;
    const fola_ext_method *methods;
    size_t method_count;
} fola_ext_extension;
/* All descriptor memory must live until library unload. NULL means failure. */
FOLA_EXT_EXPORT const fola_ext_extension *fola_ext_init(uint32_t host_version);
#ifdef __cplusplus
}
#endif
#endif
