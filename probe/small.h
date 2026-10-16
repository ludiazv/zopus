/* C1 probe header: a typedef'd struct, an enum, an int32 constant, a
 * function, and a function-like macro (spec 1A). */
#ifndef SMALL_H
#define SMALL_H

#include <stdint.h>

typedef struct {
    int32_t x;
    double y;
} Point;

typedef enum {
    COLOR_RED = 1,
    COLOR_GREEN = 2,
    COLOR_BLUE = 4,
} Color;

#define POINT_MAGIC 42

int32_t point_scale(Point *p, int32_t factor);

#define POINT_ADD(a, b) ((a) + (b))

#endif /* SMALL_H */