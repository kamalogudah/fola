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
