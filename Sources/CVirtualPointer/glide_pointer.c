#include "glide_pointer.h"

#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <wayland-client.h>

// The protocol's interface tables, as wayland-scanner would generate them from
// wlr-virtual-pointer-unstable-v1.xml. Written out here so the build needs neither the XML nor the scanner.

static const struct wl_interface virtual_pointer_interface;

static const struct wl_interface *types[] = {
    NULL, NULL, NULL, NULL, NULL,
    &wl_seat_interface,
    &virtual_pointer_interface,
    &wl_seat_interface,
    &wl_output_interface,
    &virtual_pointer_interface,
};

static const struct wl_message manager_requests[] = {
    { "create_virtual_pointer", "?on", types + 5 },
    { "destroy", "", types + 0 },
    { "create_virtual_pointer_with_output", "2?o?on", types + 7 },
};

static const struct wl_interface manager_interface = {
    "zwlr_virtual_pointer_manager_v1", 2, 3, manager_requests, 0, NULL,
};

static const struct wl_message pointer_requests[] = {
    { "motion", "uff", types + 0 },
    { "motion_absolute", "uuuuu", types + 0 },
    { "button", "uuu", types + 0 },
    { "axis", "uuf", types + 0 },
    { "frame", "", types + 0 },
    { "axis_source", "u", types + 0 },
    { "axis_stop", "uu", types + 0 },
    { "axis_discrete", "uufi", types + 0 },
    { "destroy", "", types + 0 },
};

static const struct wl_interface virtual_pointer_interface = {
    "zwlr_virtual_pointer_v1", 2, 9, pointer_requests, 0, NULL,
};

enum { REQUEST_CREATE = 0 };
enum { REQUEST_MOTION_ABSOLUTE = 1, REQUEST_BUTTON = 2, REQUEST_FRAME = 4, REQUEST_AXIS_SOURCE = 5, REQUEST_AXIS_DISCRETE = 7 };

struct glide_pointer {
    struct wl_display *display;
    struct wl_registry *registry;
    struct wl_seat *seat;
    struct wl_proxy *manager;
    struct wl_proxy *pointer;
};

static void on_global(void *data, struct wl_registry *registry, uint32_t name, const char *interface, uint32_t version) {
    struct glide_pointer *p = data;
    (void)version;
    if (strcmp(interface, wl_seat_interface.name) == 0 && p->seat == NULL) {
        p->seat = wl_registry_bind(registry, name, &wl_seat_interface, 1);
    } else if (strcmp(interface, manager_interface.name) == 0 && p->manager == NULL) {
        p->manager = wl_registry_bind(registry, name, &manager_interface, 1);
    }
}

static void on_global_remove(void *data, struct wl_registry *registry, uint32_t name) {
    (void)data; (void)registry; (void)name;
}

static const struct wl_registry_listener registry_listener = { on_global, on_global_remove };

static uint32_t now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint32_t)(ts.tv_sec * 1000 + ts.tv_nsec / 1000000);
}

struct glide_pointer *glide_pointer_open(void) {
    struct glide_pointer *p = calloc(1, sizeof *p);
    if (p == NULL) return NULL;
    p->display = wl_display_connect(NULL);
    if (p->display == NULL) { free(p); return NULL; }
    p->registry = wl_display_get_registry(p->display);
    wl_registry_add_listener(p->registry, &registry_listener, p);
    wl_display_roundtrip(p->display);
    if (p->manager == NULL) { glide_pointer_close(p); return NULL; }
    p->pointer = wl_proxy_marshal_flags(p->manager, REQUEST_CREATE, &virtual_pointer_interface,
                                        wl_proxy_get_version(p->manager), 0, p->seat, NULL);
    if (p->pointer == NULL || wl_display_roundtrip(p->display) < 0) { glide_pointer_close(p); return NULL; }
    return p;
}

void glide_pointer_close(struct glide_pointer *p) {
    if (p == NULL) return;
    // Disconnecting releases the pointer, the seat and the registry on the compositor's side.
    if (p->display != NULL) wl_display_disconnect(p->display);
    free(p);
}

static void frame(struct glide_pointer *p) {
    uint32_t version = wl_proxy_get_version(p->pointer);
    wl_proxy_marshal_flags(p->pointer, REQUEST_FRAME, NULL, version, 0);
    wl_display_roundtrip(p->display);
}

void glide_pointer_button(struct glide_pointer *p, uint32_t button, bool pressed) {
    uint32_t version = wl_proxy_get_version(p->pointer);
    wl_proxy_marshal_flags(p->pointer, REQUEST_BUTTON, NULL, version, 0, now_ms(), button, pressed ? 1u : 0u);
    frame(p);
}

void glide_pointer_scroll(struct glide_pointer *p, bool horizontal, int32_t steps) {
    if (steps == 0) return;
    uint32_t version = wl_proxy_get_version(p->pointer);
    uint32_t axis = horizontal ? 1u : 0u;
    int32_t direction = steps > 0 ? 1 : -1;
    for (int32_t i = 0; i < abs(steps); i++) {
        wl_proxy_marshal_flags(p->pointer, REQUEST_AXIS_SOURCE, NULL, version, 0, 0u /* wheel */);
        // One notch of a wheel is 15 units in Wayland's axis space.
        wl_proxy_marshal_flags(p->pointer, REQUEST_AXIS_DISCRETE, NULL, version, 0, now_ms(), axis,
                               wl_fixed_from_int(15 * direction), direction);
        frame(p);
    }
}

void glide_pointer_move(struct glide_pointer *p, uint32_t x, uint32_t y, uint32_t width, uint32_t height) {
    uint32_t version = wl_proxy_get_version(p->pointer);
    wl_proxy_marshal_flags(p->pointer, REQUEST_MOTION_ABSOLUTE, NULL, version, 0, now_ms(), x, y, width, height);
    frame(p);
}
