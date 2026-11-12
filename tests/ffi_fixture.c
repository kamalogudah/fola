/* Real C layouts/signatures exercise Fola's runtime ABI conversions. */
#include <stddef.h>
struct record { int number; const char *text; void *data; };
void fola_record_clear(struct record *record) {
    record->number = 0;
    record->text = NULL;
    record->data = NULL;
}
int fola_negative(void) { return -123; }
int fola_six(int a, int b, int c, int d, int e, int f) {
    return a + b + c + d + e + f;
}
int fola_apply(int (*callback)(int), int value) { return callback(value); }
const char *fola_apply_string(const char *(*callback)(const char *), const char *value) {
    return callback(value);
}
void fola_apply_void(void (*callback)(void *), void *data) { callback(data); }
static int (*saved_callback)(int);
void fola_save_callback(int (*callback)(int)) { saved_callback = callback; }
int fola_call_saved(int value) { return saved_callback(value); }
int fola_increment(int *values, int count) {
    int sum = 0;
    for (int i = 0; i < count; ++i) sum += ++values[i];
    return sum;
}
int fola_string_count(const char **values) {
    int count = 0;
    if (values) while (*values++) ++count;
    return count;
}
