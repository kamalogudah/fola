#ifndef FOLA_EXT_H
#define FOLA_EXT_H
#include <stddef.h>
#include <stdint.h>
#define FOLA_EXT_ABI_VERSION 2u
#if defined(_WIN32)
#define FOLA_EXT_EXPORT __declspec(dllexport)
#else
#define FOLA_EXT_EXPORT __attribute__((visibility("default")))
#endif
#ifdef __cplusplus
extern "C" {
#endif
enum { FOLA_EXT_NIL, FOLA_EXT_BOOLEAN, FOLA_EXT_INTEGER, FOLA_EXT_FLOAT,
    FOLA_EXT_STRING, FOLA_EXT_SYMBOL, FOLA_EXT_ARRAY, FOLA_EXT_HASH,
    FOLA_EXT_OBJECT, FOLA_EXT_CLASS, FOLA_EXT_BIG_INTEGER };
typedef struct fola_ext_value fola_ext_value;
typedef struct fola_ext_pair fola_ext_pair;
typedef struct { const uint8_t *data; size_t len; } fola_ext_bytes;
typedef struct { const fola_ext_value *data; size_t len; } fola_ext_values;
typedef struct { const fola_ext_pair *data; size_t len; } fola_ext_pairs;
struct fola_ext_value {
    uint32_t tag;
    union {
        uint8_t boolean;
        int64_t integer;
        double floating;
        fola_ext_bytes bytes;
        fola_ext_values array;
        fola_ext_pairs hash;
        uintptr_t handle;
    } payload;
};
struct fola_ext_pair { fola_ext_value key, value; };
typedef struct {
    void *data;
    uint8_t *(*alloc)(void *, size_t);
    void (*raise)(void *, fola_ext_bytes, fola_ext_bytes);
    int (*get_ivar)(void *, fola_ext_value, fola_ext_bytes, fola_ext_value *);
    int (*set_ivar)(void *, fola_ext_value, fola_ext_bytes, fola_ext_value);
} fola_ext_context;
typedef int (*fola_ext_call)(const fola_ext_context *, fola_ext_value self,
    const fola_ext_value *args, size_t argc, fola_ext_value *result);
typedef struct {
    const char *name;
    uint32_t arity;
    fola_ext_call call;
    uint32_t instance;
} fola_ext_method;
typedef struct {
    const char *name;
    const fola_ext_method *methods;
    size_t method_count;
} fola_ext_class;
typedef struct {
    uint32_t version;
    const char *name;
    const fola_ext_method *methods;
    size_t method_count;
    const fola_ext_class *classes;
    size_t class_count;
} fola_ext_extension;
FOLA_EXT_EXPORT const fola_ext_extension *fola_ext_init(uint32_t host_version);
#ifdef __cplusplus
}
#endif
#endif
