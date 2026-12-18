// A virtual pointer on a wlroots-style Wayland compositor (the wlr-virtual-pointer-unstable-v1 protocol):
// button presses, wheel steps and absolute motion that the compositor treats like a real mouse's.
#ifndef GLIDE_POINTER_H
#define GLIDE_POINTER_H

#include <stdbool.h>
#include <stdint.h>

struct glide_pointer;

/// Connects to the compositor and creates a virtual pointer. NULL when there is no Wayland display or the
/// compositor doesn't offer the protocol.
struct glide_pointer *glide_pointer_open(void);
void glide_pointer_close(struct glide_pointer *pointer);

/// Presses or releases a button (a Linux input code: 0x110 left, 0x111 right, 0x112 middle).
void glide_pointer_button(struct glide_pointer *pointer, uint32_t button, bool pressed);
/// Turns the wheel by `steps` notches: positive is down (vertical) or right (horizontal).
void glide_pointer_scroll(struct glide_pointer *pointer, bool horizontal, int32_t steps);
/// Moves to (x, y) in a space `width` by `height` that covers the whole layout.
void glide_pointer_move(struct glide_pointer *pointer, uint32_t x, uint32_t y, uint32_t width, uint32_t height);

#endif
