#include "bocka_gtk.h"

#include <cairo.h>
#include <dirent.h>
#include <errno.h>
#include <glib-unix.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/inotify.h>
#include <sys/stat.h>
#include <unistd.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

// MARK: - libdispatch main queue on GLib's loop

extern int _dispatch_get_main_queue_handle_4CF(void);
extern void _dispatch_main_queue_callback_4CF(void *message);

static gboolean drain_main_queue(gint fd, GIOCondition condition, gpointer data) {
    (void)condition;
    (void)data;
    uint64_t count;
    ssize_t got = read(fd, &count, sizeof count);
    (void)got;
    _dispatch_main_queue_callback_4CF(NULL);
    return G_SOURCE_CONTINUE;
}

void bocka_dispatch_attach(void) {
    static gboolean attached = FALSE;
    if (attached) return;
    attached = TRUE;
    g_unix_fd_add(_dispatch_get_main_queue_handle_4CF(), G_IO_IN, drain_main_queue, NULL);
}

// MARK: - CSS & classes

void bocka_apply_css(const char *css) {
    if (!css) return;
    GtkCssProvider *provider = gtk_css_provider_new();
    gtk_css_provider_load_from_string(provider, css);
    GdkDisplay *display = gdk_display_get_default();
    if (display) {
        gtk_style_context_add_provider_for_display(display, GTK_STYLE_PROVIDER(provider), GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    }
    g_object_unref(provider);
}

void bocka_widget_add_class(GtkWidget *widget, const char *name) {
    if (widget && name) gtk_widget_add_css_class(widget, name);
}

void bocka_widget_remove_class(GtkWidget *widget, const char *name) {
    if (widget && name) gtk_widget_remove_css_class(widget, name);
}

// MARK: - Closure box helper

typedef struct {
    void *ctx;
    BockaFreeFn free_ctx;
    void *fn1;
    void *fn2;
    void *fn3;
    char *str;
} CallbackBox;

static void callback_box_free(gpointer data, GClosure *closure) {
    (void)closure;
    CallbackBox *box = (CallbackBox *)data;
    if (!box) return;
    if (box->free_ctx && box->ctx) box->free_ctx(box->ctx);
    g_free(box->str);
    g_free(box);
}

static void callback_box_destroy(gpointer data) {
    callback_box_free(data, NULL);
}

static CallbackBox *callback_box_new(void *ctx, BockaFreeFn free_ctx) {
    CallbackBox *box = g_new0(CallbackBox, 1);
    box->ctx = ctx;
    box->free_ctx = free_ctx;
    return box;
}

// MARK: - Application & Window lifecycle

GtkApplication *bocka_app_new(const char *app_id, int unique) {
    GApplicationFlags flags = G_APPLICATION_DEFAULT_FLAGS;
    if (!unique) flags |= G_APPLICATION_NON_UNIQUE;
    return gtk_application_new(app_id, flags);
}

static void on_void_signal(gpointer sender, gpointer user_data) {
    (void)sender;
    CallbackBox *box = (CallbackBox *)user_data;
    ((BockaVoidFn)box->fn1)(box->ctx);
}

void bocka_app_on_activate(GtkApplication *app, void *ctx, BockaVoidFn cb, BockaFreeFn free_ctx) {
    CallbackBox *box = callback_box_new(ctx, free_ctx);
    box->fn1 = (void *)cb;
    g_signal_connect_data(app, "activate", G_CALLBACK(on_void_signal), box, callback_box_free, 0);
}

void bocka_app_on_shutdown(GtkApplication *app, void *ctx, BockaVoidFn cb, BockaFreeFn free_ctx) {
    CallbackBox *box = callback_box_new(ctx, free_ctx);
    box->fn1 = (void *)cb;
    g_signal_connect_data(app, "shutdown", G_CALLBACK(on_void_signal), box, callback_box_free, 0);
}

int bocka_app_run(GtkApplication *app) {
    return g_application_run(G_APPLICATION(app), 0, NULL);
}

static gboolean on_close_request(GtkWindow *window, gpointer user_data) {
    (void)window;
    CallbackBox *box = (CallbackBox *)user_data;
    return ((BockaBoolReturnFn)box->fn1)(box->ctx) ? TRUE : FALSE;
}

void bocka_window_on_close(GtkWindow *window, void *ctx, BockaBoolReturnFn cb, BockaFreeFn free_ctx) {
    CallbackBox *box = callback_box_new(ctx, free_ctx);
    box->fn1 = (void *)cb;
    g_signal_connect_data(window, "close-request", G_CALLBACK(on_close_request), box, callback_box_free, 0);
}

// MARK: - Common widget signals

void bocka_on_clicked(GtkWidget *button, void *ctx, BockaVoidFn cb, BockaFreeFn free_ctx) {
    CallbackBox *box = callback_box_new(ctx, free_ctx);
    box->fn1 = (void *)cb;
    g_signal_connect_data(button, "clicked", G_CALLBACK(on_void_signal), box, callback_box_free, 0);
}

static void on_toggled_signal(GtkCheckButton *check, gpointer user_data) {
    CallbackBox *box = (CallbackBox *)user_data;
    ((BockaIntFn)box->fn1)(box->ctx, gtk_check_button_get_active(check) ? 1 : 0);
}

void bocka_on_toggled(GtkWidget *check, void *ctx, BockaIntFn cb, BockaFreeFn free_ctx) {
    CallbackBox *box = callback_box_new(ctx, free_ctx);
    box->fn1 = (void *)cb;
    g_signal_connect_data(check, "toggled", G_CALLBACK(on_toggled_signal), box, callback_box_free, 0);
}

static void on_entry_changed_signal(GtkEditable *editable, gpointer user_data) {
    CallbackBox *box = (CallbackBox *)user_data;
    const char *text = gtk_editable_get_text(editable);
    ((BockaStrFn)box->fn1)(box->ctx, text ? text : "");
}

void bocka_on_entry_changed(GtkWidget *entry, void *ctx, BockaStrFn cb, BockaFreeFn free_ctx) {
    CallbackBox *box = callback_box_new(ctx, free_ctx);
    box->fn1 = (void *)cb;
    g_signal_connect_data(entry, "changed", G_CALLBACK(on_entry_changed_signal), box, callback_box_free, 0);
}

static void on_entry_activate_signal(GtkEntry *entry, gpointer user_data) {
    CallbackBox *box = (CallbackBox *)user_data;
    const char *text = gtk_editable_get_text(GTK_EDITABLE(entry));
    ((BockaStrFn)box->fn1)(box->ctx, text ? text : "");
}

void bocka_on_entry_activate(GtkWidget *entry, void *ctx, BockaStrFn cb, BockaFreeFn free_ctx) {
    CallbackBox *box = callback_box_new(ctx, free_ctx);
    box->fn1 = (void *)cb;
    g_signal_connect_data(entry, "activate", G_CALLBACK(on_entry_activate_signal), box, callback_box_free, 0);
}

void bocka_on_textview_changed(GtkWidget *textview, void *ctx, BockaVoidFn cb, BockaFreeFn free_ctx) {
    GtkTextBuffer *buf = gtk_text_view_get_buffer(GTK_TEXT_VIEW(textview));
    CallbackBox *box = callback_box_new(ctx, free_ctx);
    box->fn1 = (void *)cb;
    g_signal_connect_data(buf, "changed", G_CALLBACK(on_void_signal), box, callback_box_free, 0);
}

static gboolean on_key_pressed_signal(GtkEventControllerKey *ctrl, guint keyval, guint keycode, GdkModifierType state, gpointer user_data) {
    (void)ctrl;
    CallbackBox *box = (CallbackBox *)user_data;
    return ((BockaKeyFn)box->fn1)(box->ctx, keyval, keycode, (unsigned int)state) ? TRUE : FALSE;
}

void bocka_on_key_pressed(GtkWidget *widget, int capture, void *ctx, BockaKeyFn cb, BockaFreeFn free_ctx) {
    GtkEventController *ctrl = gtk_event_controller_key_new();
    if (capture) gtk_event_controller_set_propagation_phase(ctrl, GTK_PHASE_CAPTURE);
    CallbackBox *box = callback_box_new(ctx, free_ctx);
    box->fn1 = (void *)cb;
    g_signal_connect_data(ctrl, "key-pressed", G_CALLBACK(on_key_pressed_signal), box, callback_box_free, 0);
    gtk_widget_add_controller(widget, ctrl);
}

static void on_click_released_signal(GtkGestureClick *gesture, int n_press, double x, double y, gpointer user_data) {
    CallbackBox *box = (CallbackBox *)user_data;
    GtkWidget *target = gtk_event_controller_get_widget(GTK_EVENT_CONTROLLER(gesture));
    if (target) {
        GtkWidget *picked = gtk_widget_pick(target, x, y, GTK_PICK_DEFAULT);
        if (GTK_IS_LIST_VIEW(target) && picked != target) return; // only the empty space below the rows
        for (GtkWidget *w = picked; w && w != target; w = gtk_widget_get_parent(w)) {
            if (GTK_IS_BUTTON(w) || GTK_IS_EDITABLE(w) || GTK_IS_TEXT(w)) return;
        }
    }
    guint button = gtk_gesture_single_get_current_button(GTK_GESTURE_SINGLE(gesture));
    gtk_gesture_set_state(GTK_GESTURE(gesture), GTK_EVENT_SEQUENCE_CLAIMED);
    ((BockaClickFn)box->fn1)(box->ctx, n_press, x, y, (int)button);
}

void bocka_on_click(GtkWidget *widget, int button, void *ctx, BockaClickFn cb, BockaFreeFn free_ctx) {
    GtkGesture *gesture = gtk_gesture_click_new();
    gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(gesture), (guint)button);
    CallbackBox *box = callback_box_new(ctx, free_ctx);
    box->fn1 = (void *)cb;
    g_signal_connect_data(gesture, "released", G_CALLBACK(on_click_released_signal), box, callback_box_free, 0);
    gtk_widget_add_controller(widget, GTK_EVENT_CONTROLLER(gesture));
}

// For the window's state file, which a test reads: whether a widget is a text field, and what it holds.
static void on_shown_take_the_keys(GtkWidget *widget, gpointer data) {
    g_signal_handlers_disconnect_by_func(widget, G_CALLBACK(on_shown_take_the_keys), data);
    gtk_widget_grab_focus(widget);
}

void bocka_focus_when_shown(GtkWidget *widget) {
    if (gtk_widget_get_mapped(widget)) gtk_widget_grab_focus(widget);
    else g_signal_connect(widget, "map", G_CALLBACK(on_shown_take_the_keys), NULL);
}

int bocka_is_editable(GtkWidget *widget) { return GTK_IS_EDITABLE(widget) ? 1 : 0; }
const char *bocka_editable_text(GtkWidget *widget) { return GTK_IS_EDITABLE(widget) ? gtk_editable_get_text(GTK_EDITABLE(widget)) : NULL; }

static const char *test_label_of(GtkWidget *widget) {
    if (GTK_IS_LABEL(widget)) return gtk_label_get_text(GTK_LABEL(widget));
    if (GTK_IS_BUTTON(widget)) {
        const char *own = gtk_button_get_label(GTK_BUTTON(widget));
        if (own) return own;
        GtkWidget *child = gtk_button_get_child(GTK_BUTTON(widget));
        if (child && GTK_IS_LABEL(child)) return gtk_label_get_text(GTK_LABEL(child));
    }
    return NULL;
}

static GtkWidget *test_find_under(GtkWidget *widget, const char *css_class, const char *label, int *left) {
    if (!gtk_widget_get_mapped(widget)) return NULL;
    gboolean class_fits = !css_class || !*css_class || gtk_widget_has_css_class(widget, css_class);
    const char *text = label && *label ? test_label_of(widget) : NULL;
    gboolean label_fits = !label || !*label || (text && g_strcmp0(text, label) == 0);
    if (class_fits && label_fits && (GTK_IS_BUTTON(widget) || !label || !*label)) {
        if (*left == 0) return widget;
        (*left)--;
    }
    for (GtkWidget *child = gtk_widget_get_first_child(widget); child; child = gtk_widget_get_next_sibling(child)) {
        GtkWidget *found = test_find_under(child, css_class, label, left);
        if (found) return found;
    }
    return NULL;
}

int bocka_test_find(GtkWidget *root, const char *css_class, const char *label, int nth, double *x, double *y) {
    if (!root) return 0;
    int left = nth;
    GtkWidget *found = test_find_under(root, css_class, label, &left);
    if (!found) return 0;
    // A mapped control can still be waiting for its first allocation.
    // Publishing its origin would send the click to the window corner.
    if (gtk_widget_get_width(found) <= 0 || gtk_widget_get_height(found) <= 0) return 0;
    GtkNative *native = gtk_widget_get_native(found);
    if (!native) return 0;
    graphene_point_t middle = GRAPHENE_POINT_INIT(gtk_widget_get_width(found) / 2.0f, gtk_widget_get_height(found) / 2.0f), out;
    if (!gtk_widget_compute_point(found, GTK_WIDGET(native), &middle, &out)) return 0;
    double sx = 0, sy = 0;
    gtk_native_get_surface_transform(native, &sx, &sy);
    *x = out.x + sx;
    *y = out.y + sy;
    return 1;
}

char *bocka_test_focus_text(GtkWindow *window) {
    GtkWidget *widget = gtk_window_get_focus(window);
    while (widget && !GTK_IS_EDITABLE(widget) && !GTK_IS_TEXT_VIEW(widget)) widget = gtk_widget_get_parent(widget);
    if (!widget) return NULL;
    if (GTK_IS_EDITABLE(widget)) return g_strdup(gtk_editable_get_text(GTK_EDITABLE(widget)));
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(widget));
    GtkTextIter start, end;
    gtk_text_buffer_get_bounds(buffer, &start, &end);
    return gtk_text_buffer_get_text(buffer, &start, &end, FALSE);
}

static void on_press_seen_signal(GtkGestureClick *gesture, int n_press, double x, double y, gpointer user_data) {
    (void)gesture; (void)n_press; (void)x; (void)y;
    CallbackBox *box = (CallbackBox *)user_data;
    ((BockaVoidFn)box->fn1)(box->ctx);
}

// A press of the first button anywhere inside `widget`, told before the widget under the pointer hears
// of it, and left to that widget: the press is never claimed here. `bocka_on_click` claims its click,
// which is right for the one thing that was clicked and wrong for a look from above: on a whole part
// of a window it would take every click away from the rows, buttons and fields inside it.
void bocka_on_press_seen(GtkWidget *widget, void *ctx, BockaVoidFn cb, BockaFreeFn free_ctx) {
    GtkGesture *gesture = gtk_gesture_click_new();
    gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(gesture), 1);
    gtk_event_controller_set_propagation_phase(GTK_EVENT_CONTROLLER(gesture), GTK_PHASE_CAPTURE);
    CallbackBox *box = callback_box_new(ctx, free_ctx);
    box->fn1 = (void *)cb;
    g_signal_connect_data(gesture, "pressed", G_CALLBACK(on_press_seen_signal), box, callback_box_free, 0);
    gtk_widget_add_controller(widget, GTK_EVENT_CONTROLLER(gesture));
}

// MARK: - Popover & context menu

static gboolean unparent_popover_idle(gpointer user_data) {
    GtkWidget *popover = GTK_WIDGET(user_data);
    if (gtk_widget_get_parent(popover) != NULL) {
        gtk_widget_unparent(popover);
    }
    g_object_unref(popover);
    return G_SOURCE_REMOVE;
}

static void popover_on_closed_unparent(GtkPopover *popover, gpointer user_data) {
    (void)user_data;
    g_object_ref(popover);
    g_idle_add(unparent_popover_idle, popover);
}

static void parent_on_destroy_unparent_popover(GtkWidget *parent, gpointer user_data) {
    (void)parent;
    GtkWidget *popover = GTK_WIDGET(user_data);
    if (gtk_widget_get_parent(popover) != NULL) {
        gtk_widget_unparent(popover);
    }
}

void bocka_show_popover_at(GtkWidget *parent, double x, double y, GtkWidget *popover) {
    gtk_widget_set_parent(popover, parent);
    gtk_popover_set_has_arrow(GTK_POPOVER(popover), FALSE);
    gtk_popover_set_autohide(GTK_POPOVER(popover), TRUE);
    if (x >= 0 && y >= 0) {
        GdkRectangle rect = { (int)x, (int)y, 1, 1 };
        gtk_popover_set_pointing_to(GTK_POPOVER(popover), &rect);
    }
    g_signal_connect(popover, "closed", G_CALLBACK(popover_on_closed_unparent), NULL);
    g_signal_connect_object(parent, "destroy", G_CALLBACK(parent_on_destroy_unparent_popover), popover, 0);
    gtk_popover_popup(GTK_POPOVER(popover));
}

static void on_context_click(GtkGestureClick *gesture, int n_press, double x, double y, gpointer user_data) {
    (void)n_press;
    CallbackBox *box = (CallbackBox *)user_data;
    GtkWidget *parent = gtk_event_controller_get_widget(GTK_EVENT_CONTROLLER(gesture));
    if (!parent) return;
    GtkWidget *popover = gtk_popover_new();
    gtk_widget_add_css_class(popover, "bocka-menu");
    ((BockaPopoverFn)box->fn1)(box->ctx, popover);
    if (gtk_popover_get_child(GTK_POPOVER(popover)) != NULL) {
        gtk_gesture_set_state(GTK_GESTURE(gesture), GTK_EVENT_SEQUENCE_CLAIMED);
        bocka_show_popover_at(parent, x, y, popover);
    } else {
        g_object_ref_sink(popover);
        g_object_unref(popover);
    }
}

void bocka_on_context_menu(GtkWidget *widget, void *ctx, BockaPopoverFn builder, BockaFreeFn free_ctx) {
    GtkGesture *gesture = gtk_gesture_click_new();
    gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(gesture), 3);
    CallbackBox *box = callback_box_new(ctx, free_ctx);
    box->fn1 = (void *)builder;
    g_signal_connect_data(gesture, "pressed", G_CALLBACK(on_context_click), box, callback_box_free, 0);
    gtk_widget_add_controller(widget, GTK_EVENT_CONTROLLER(gesture));
}

static void on_popover_btn_clicked(GtkButton *button, gpointer user_data) {
    CallbackBox *box = (CallbackBox *)user_data;
    GtkWidget *popover = gtk_popover_new();
    gtk_widget_add_css_class(popover, "bocka-menu");
    ((BockaPopoverFn)box->fn1)(box->ctx, popover);
    if (gtk_popover_get_child(GTK_POPOVER(popover)) != NULL) {
        bocka_show_popover_at(GTK_WIDGET(button), -1, -1, popover);
    } else {
        g_object_ref_sink(popover);
        g_object_unref(popover);
    }
}

void bocka_on_popover_button(GtkWidget *button, void *ctx, BockaPopoverFn builder, BockaFreeFn free_ctx) {
    CallbackBox *box = callback_box_new(ctx, free_ctx);
    box->fn1 = (void *)builder;
    g_signal_connect_data(button, "clicked", G_CALLBACK(on_popover_btn_clicked), box, callback_box_free, 0);
}

// MARK: - Drag and Drop

static GdkContentProvider *on_drag_prepare(GtkDragSource *source, double x, double y, gpointer user_data) {
    (void)source; (void)x; (void)y;
    CallbackBox *box = (CallbackBox *)user_data;
    if (!box->str) return NULL;
    return gdk_content_provider_new_typed(G_TYPE_STRING, box->str);
}

static void on_drag_begin(GtkDragSource *source, GdkDrag *drag, gpointer user_data) {
    (void)source; (void)drag;
    CallbackBox *box = (CallbackBox *)user_data;
    if (box->fn1) ((BockaVoidFn)box->fn1)(box->ctx);
}

static void on_drag_end(GtkDragSource *source, GdkDrag *drag, gboolean delete_data, gpointer user_data) {
    (void)source; (void)drag; (void)delete_data;
    CallbackBox *box = (CallbackBox *)user_data;
    if (box->fn2) ((BockaVoidFn)box->fn2)(box->ctx);
}

void bocka_enable_drag_source(GtkWidget *widget, const char *text, void *ctx, BockaVoidFn on_begin, BockaVoidFn on_end, BockaFreeFn free_ctx) {
    GtkDragSource *source = gtk_drag_source_new();
    gtk_drag_source_set_actions(source, GDK_ACTION_MOVE);
    CallbackBox *box = callback_box_new(ctx, free_ctx);
    box->str = g_strdup(text);
    box->fn1 = (void *)on_begin;
    box->fn2 = (void *)on_end;
    g_signal_connect(source, "prepare", G_CALLBACK(on_drag_prepare), box);
    g_signal_connect(source, "drag-begin", G_CALLBACK(on_drag_begin), box);
    g_signal_connect_data(source, "drag-end", G_CALLBACK(on_drag_end), box, callback_box_free, 0);
    gtk_widget_add_controller(widget, GTK_EVENT_CONTROLLER(source));
}

static void clear_drop_classes(GtkWidget *w) {
    gtk_widget_remove_css_class(w, "drop-before");
    gtk_widget_remove_css_class(w, "drop-into");
    gtk_widget_remove_css_class(w, "drop-after");
}

static GdkDragAction on_drop_motion(GtkDropTarget *target, double x, double y, gpointer user_data) {
    CallbackBox *box = (CallbackBox *)user_data;
    GtkWidget *w = gtk_event_controller_get_widget(GTK_EVENT_CONTROLLER(target));
    if (!w) return 0;
    int zone = 0;
    if (box->fn1) {
        zone = ((BockaDropMotionFn)box->fn1)(box->ctx, x, y, gtk_widget_get_width(w), gtk_widget_get_height(w));
    }
    clear_drop_classes(w);
    if (zone == 1) gtk_widget_add_css_class(w, "drop-before");
    else if (zone == 2) gtk_widget_add_css_class(w, "drop-into");
    else if (zone == 3) gtk_widget_add_css_class(w, "drop-after");
    return zone != 0 ? GDK_ACTION_MOVE : 0;
}

static void on_drop_leave(GtkDropTarget *target, gpointer user_data) {
    CallbackBox *box = (CallbackBox *)user_data;
    GtkWidget *w = gtk_event_controller_get_widget(GTK_EVENT_CONTROLLER(target));
    if (w) clear_drop_classes(w);
    if (box->fn2) ((BockaVoidFn)box->fn2)(box->ctx);
}

static gboolean on_drop_accept(GtkDropTarget *target, const GValue *value, double x, double y, gpointer user_data) {
    CallbackBox *box = (CallbackBox *)user_data;
    GtkWidget *w = gtk_event_controller_get_widget(GTK_EVENT_CONTROLLER(target));
    if (w) clear_drop_classes(w);
    if (!G_VALUE_HOLDS_STRING(value)) return FALSE;
    const char *text = g_value_get_string(value);
    if (!text) return FALSE;
    if (box->fn3) {
        ((BockaDropFn)box->fn3)(box->ctx, text, x, y, w ? gtk_widget_get_width(w) : 0, w ? gtk_widget_get_height(w) : 0);
    }
    return TRUE;
}

void bocka_enable_drop_target(GtkWidget *widget, void *ctx, BockaDropMotionFn on_motion, BockaVoidFn on_leave, BockaDropFn on_drop, BockaFreeFn free_ctx) {
    GtkDropTarget *target = gtk_drop_target_new(G_TYPE_STRING, GDK_ACTION_MOVE);
    CallbackBox *box = callback_box_new(ctx, free_ctx);
    box->fn1 = (void *)on_motion;
    box->fn2 = (void *)on_leave;
    box->fn3 = (void *)on_drop;
    g_signal_connect(target, "enter", G_CALLBACK(on_drop_motion), box);
    g_signal_connect(target, "motion", G_CALLBACK(on_drop_motion), box);
    g_signal_connect(target, "leave", G_CALLBACK(on_drop_leave), box);
    g_signal_connect_data(target, "drop", G_CALLBACK(on_drop_accept), box, callback_box_free, 0);
    gtk_widget_add_controller(widget, GTK_EVENT_CONTROLLER(target));
}

// MARK: - Custom Wrap Layout (FlowLayout equivalent)

#define BOCKA_TYPE_WRAP_LAYOUT (bocka_wrap_layout_get_type())
G_DECLARE_FINAL_TYPE(BockaWrapLayout, bocka_wrap_layout, BOCKA, WRAP_LAYOUT, GtkLayoutManager)

struct _BockaWrapLayout {
    GtkLayoutManager parent_instance;
    int h_spacing;
    int v_spacing;
};

G_DEFINE_TYPE(BockaWrapLayout, bocka_wrap_layout, GTK_TYPE_LAYOUT_MANAGER)

static GtkSizeRequestMode bocka_wrap_layout_get_request_mode(GtkLayoutManager *manager, GtkWidget *widget) {
    (void)manager; (void)widget;
    return GTK_SIZE_REQUEST_HEIGHT_FOR_WIDTH;
}

static void bocka_wrap_layout_measure(GtkLayoutManager *manager, GtkWidget *widget, GtkOrientation orientation, int for_size,
                                      int *minimum, int *natural, int *minimum_baseline, int *natural_baseline) {
    BockaWrapLayout *self = BOCKA_WRAP_LAYOUT(manager);
    *minimum = 0;
    *natural = 0;
    if (minimum_baseline) *minimum_baseline = -1;
    if (natural_baseline) *natural_baseline = -1;

    if (orientation == GTK_ORIENTATION_HORIZONTAL) {
        int max_min = 0;
        int sum_nat = 0;
        int count = 0;
        for (GtkWidget *child = gtk_widget_get_first_child(widget); child; child = gtk_widget_get_next_sibling(child)) {
            if (!gtk_widget_should_layout(child)) continue;
            int cmin = 0, cnat = 0;
            gtk_widget_measure(child, GTK_ORIENTATION_HORIZONTAL, -1, &cmin, &cnat, NULL, NULL);
            if (cmin > max_min) max_min = cmin;
            if (count > 0) sum_nat += self->h_spacing;
            sum_nat += cnat;
            count++;
        }
        *minimum = max_min;
        *natural = sum_nat;
    } else {
        int avail = for_size > 0 ? for_size : 100000;
        int x = 0, y = 0, row_h = 0;
        for (GtkWidget *child = gtk_widget_get_first_child(widget); child; child = gtk_widget_get_next_sibling(child)) {
            if (!gtk_widget_should_layout(child)) continue;
            int cw_min = 0, cw_nat = 0;
            gtk_widget_measure(child, GTK_ORIENTATION_HORIZONTAL, -1, &cw_min, &cw_nat, NULL, NULL);
            int w = cw_nat;
            if (w > avail) w = avail > cw_min ? avail : cw_min;
            int ch_min = 0, ch_nat = 0;
            gtk_widget_measure(child, GTK_ORIENTATION_VERTICAL, w, &ch_min, &ch_nat, NULL, NULL);
            int h = ch_nat > ch_min ? ch_nat : ch_min;
            if (x > 0 && x + w > avail) {
                x = 0;
                y += row_h + self->v_spacing;
                row_h = 0;
            }
            x += w + self->h_spacing;
            if (h > row_h) row_h = h;
        }
        int total = y + row_h;
        *minimum = total;
        *natural = total;
    }
}

static void bocka_wrap_layout_allocate(GtkLayoutManager *manager, GtkWidget *widget, int width, int height, int baseline) {
    (void)height; (void)baseline;
    BockaWrapLayout *self = BOCKA_WRAP_LAYOUT(manager);
    int x = 0, y = 0, row_h = 0;
    for (GtkWidget *child = gtk_widget_get_first_child(widget); child; child = gtk_widget_get_next_sibling(child)) {
        if (!gtk_widget_should_layout(child)) continue;
        int cw_min = 0, cw_nat = 0;
        gtk_widget_measure(child, GTK_ORIENTATION_HORIZONTAL, -1, &cw_min, &cw_nat, NULL, NULL);
        int w = cw_nat;
        if (w > width) w = width > cw_min ? width : cw_min;
        int ch_min = 0, ch_nat = 0;
        gtk_widget_measure(child, GTK_ORIENTATION_VERTICAL, w, &ch_min, &ch_nat, NULL, NULL);
        int h = ch_nat > ch_min ? ch_nat : ch_min;
        if (x > 0 && x + w > width) {
            x = 0;
            y += row_h + self->v_spacing;
            row_h = 0;
        }
        GtkAllocation alloc = { x, y, w, h };
        gtk_widget_size_allocate(child, &alloc, -1);
        x += w + self->h_spacing;
        if (h > row_h) row_h = h;
    }
}

static void bocka_wrap_layout_class_init(BockaWrapLayoutClass *klass) {
    GtkLayoutManagerClass *lm = GTK_LAYOUT_MANAGER_CLASS(klass);
    lm->get_request_mode = bocka_wrap_layout_get_request_mode;
    lm->measure = bocka_wrap_layout_measure;
    lm->allocate = bocka_wrap_layout_allocate;
}

static void bocka_wrap_layout_init(BockaWrapLayout *self) {
    self->h_spacing = 6;
    self->v_spacing = 6;
}

#define BOCKA_TYPE_WRAP_BOX (bocka_wrap_box_get_type())
G_DECLARE_FINAL_TYPE(BockaWrapBox, bocka_wrap_box, BOCKA, WRAP_BOX, GtkWidget)

struct _BockaWrapBox {
    GtkWidget parent_instance;
};

G_DEFINE_TYPE(BockaWrapBox, bocka_wrap_box, GTK_TYPE_WIDGET)

static void bocka_wrap_box_dispose(GObject *object) {
    GtkWidget *w = GTK_WIDGET(object);
    GtkWidget *child;
    while ((child = gtk_widget_get_first_child(w)) != NULL) {
        gtk_widget_unparent(child);
    }
    G_OBJECT_CLASS(bocka_wrap_box_parent_class)->dispose(object);
}

static void bocka_wrap_box_class_init(BockaWrapBoxClass *klass) {
    G_OBJECT_CLASS(klass)->dispose = bocka_wrap_box_dispose;
}

static void bocka_wrap_box_init(BockaWrapBox *self) {
    (void)self;
}

GtkWidget *bocka_wrap_box_new(int h_spacing, int v_spacing) {
    GtkWidget *box = g_object_new(BOCKA_TYPE_WRAP_BOX, NULL);
    BockaWrapLayout *layout = g_object_new(BOCKA_TYPE_WRAP_LAYOUT, NULL);
    layout->h_spacing = h_spacing;
    layout->v_spacing = v_spacing;
    gtk_widget_set_layout_manager(box, GTK_LAYOUT_MANAGER(layout));
    return box;
}

void bocka_wrap_box_append(GtkWidget *box, GtkWidget *child) {
    gtk_widget_set_parent(child, box);
}

// MARK: - Custom Cairo drawings

static void set_hex(cairo_t *cr, uint32_t rgb, double alpha) {
    cairo_set_source_rgba(cr, ((rgb >> 16) & 0xFF) / 255.0, ((rgb >> 8) & 0xFF) / 255.0, (rgb & 0xFF) / 255.0, alpha);
}

static void draw_rounded_rect(cairo_t *cr, double x, double y, double w, double h, double r) {
    cairo_new_sub_path(cr);
    cairo_arc(cr, x + w - r, y + r, r, -M_PI / 2, 0);
    cairo_arc(cr, x + w - r, y + h - r, r, 0, M_PI / 2);
    cairo_arc(cr, x + r, y + h - r, r, M_PI / 2, M_PI);
    cairo_arc(cr, x + r, y + r, r, M_PI, 3 * M_PI / 2);
    cairo_close_path(cr);
}

static void draw_taper(cairo_t *cr, double scale, double fx, double fy, double fw, double tx, double ty, double tw) {
    double a = atan2(ty - fy, tx - fx);
    const int steps = 24;
    cairo_new_path(cr);
    for (int i = 0; i <= steps; i++) {
        double t = a - M_PI / 2.0 + M_PI * i / steps;
        double px = (tx + (tw / 2.0) * cos(t)) * scale;
        double py = (ty + (tw / 2.0) * sin(t)) * scale;
        if (i == 0) cairo_move_to(cr, px, py);
        else cairo_line_to(cr, px, py);
    }
    for (int i = 0; i <= steps; i++) {
        double t = a + M_PI / 2.0 + M_PI * i / steps;
        double px = (fx + (fw / 2.0) * cos(t)) * scale;
        double py = (fy + (fw / 2.0) * sin(t)) * scale;
        cairo_line_to(cr, px, py);
    }
    cairo_close_path(cr);
    cairo_fill(cr);
}

static void draw_bocka_mark(GtkDrawingArea *area, cairo_t *cr, int width, int height, gpointer user_data) {
    (void)area;
    double opacity = user_data ? *(double *)user_data : 1.0;
    double s = (width < height ? width : height);
    double ox = (width - s) / 2.0;
    double oy = (height - s) / 2.0;
    double scale = s / 100.0;

    cairo_save(cr);
    cairo_translate(cr, ox, oy);
    cairo_push_group(cr);

    // Enso arc from 245 deg down the long way round to -60 deg
    cairo_new_path(cr);
    for (int deg = 245; deg >= -60; deg--) {
        double rad = deg * M_PI / 180.0;
        double px = (50.0 + 40.0 * cos(rad)) * scale;
        double py = (50.0 + 40.0 * sin(rad)) * scale;
        if (deg == 245) cairo_move_to(cr, px, py);
        else cairo_line_to(cr, px, py);
    }
    cairo_pattern_t *grad = cairo_pattern_create_linear(10.0 * scale, 0, 90.0 * scale, 0);
    cairo_pattern_add_color_stop_rgb(grad, 0.0, 0x15 / 255.0, 0x9A / 255.0, 0x89 / 255.0);
    cairo_pattern_add_color_stop_rgb(grad, 1.0, 0x2F / 255.0, 0xD0 / 255.0, 0xB9 / 255.0);
    cairo_set_source(cr, grad);
    cairo_set_line_width(cr, 9.0 * scale);
    cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND);
    cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND);
    cairo_stroke(cr);
    cairo_pattern_destroy(grad);

    // Two staircase steps
    set_hex(cr, 0x14609F, 0.45);
    draw_rounded_rect(cr, 24.0 * scale, 27.5 * scale, 24.0 * scale, 9.5 * scale, 2.5 * scale);
    cairo_fill(cr);

    set_hex(cr, 0x14609F, 0.70);
    draw_rounded_rect(cr, 32.0 * scale, 40.5 * scale, 24.0 * scale, 9.5 * scale, 2.5 * scale);
    cairo_fill(cr);

    // Brush tick tapers
    set_hex(cr, 0x14609F, 1.0);
    draw_taper(cr, scale, 40.5, 57.0, 4.8, 49.0, 67.5, 7.4);
    draw_taper(cr, scale, 49.0, 67.5, 7.4, 70.5, 43.0, 2.4);

    // Three coral dots
    const struct { double x, y, r; uint32_t c; } dots[3] = {
        { 70.5, 14.9, 5.4, 0xFF7A5C },
        { 77.8, 9.2, 2.7, 0xFF9A80 },
        { 82.6, 4.8, 1.6, 0xFFBBA8 },
    };
    for (int i = 0; i < 3; i++) {
        set_hex(cr, dots[i].c, 1.0);
        cairo_arc(cr, dots[i].x * scale, dots[i].y * scale, dots[i].r * scale, 0, 2 * M_PI);
        cairo_fill(cr);
    }

    cairo_pop_group_to_source(cr);
    cairo_paint_with_alpha(cr, opacity);
    cairo_restore(cr);
}

GtkWidget *bocka_mark_new(int size, double opacity) {
    GtkWidget *da = gtk_drawing_area_new();
    gtk_drawing_area_set_content_width(GTK_DRAWING_AREA(da), size);
    gtk_drawing_area_set_content_height(GTK_DRAWING_AREA(da), size);
    double *op = g_new(double, 1);
    *op = opacity;
    gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(da), draw_bocka_mark, op, g_free);
    return da;
}

static void draw_status_glyph(GtkDrawingArea *area, cairo_t *cr, int width, int height, gpointer user_data) {
    (void)area;
    const char *status = (const char *)user_data;
    double cx = width / 2.0, cy = height / 2.0;
    double r = (width < height ? width : height) * 0.42;
    cairo_set_line_width(cr, 1.5);
    cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND);
    cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND);

    if (g_strcmp0(status, "done") == 0) {
        set_hex(cr, 0x0B5E54, 1.0);
        cairo_arc(cr, cx, cy, r + 0.5, 0, 2 * M_PI);
        cairo_fill(cr);
        set_hex(cr, 0xFFFFFF, 1.0);
        cairo_set_line_width(cr, 1.7);
        cairo_move_to(cr, cx - r * 0.42, cy + r * 0.02);
        cairo_line_to(cr, cx - r * 0.10, cy + r * 0.36);
        cairo_line_to(cr, cx + r * 0.46, cy - r * 0.32);
        cairo_stroke(cr);
    } else if (g_strcmp0(status, "partial") == 0) {
        set_hex(cr, 0x16232A, 1.0);
        cairo_arc(cr, cx, cy, r, M_PI / 2.0, 3.0 * M_PI / 2.0);
        cairo_close_path(cr);
        cairo_fill(cr);
        cairo_arc(cr, cx, cy, r, 0, 2 * M_PI);
        cairo_stroke(cr);
    } else if (g_strcmp0(status, "declined") == 0 || g_strcmp0(status, "killed") == 0) {
        set_hex(cr, 0x514D45, 1.0);
        cairo_arc(cr, cx, cy, r, 0, 2 * M_PI);
        cairo_stroke(cr);
        double d = r * 0.38;
        cairo_move_to(cr, cx - d, cy - d);
        cairo_line_to(cr, cx + d, cy + d);
        cairo_move_to(cr, cx + d, cy - d);
        cairo_line_to(cr, cx - d, cy + d);
        cairo_stroke(cr);
    } else if (g_strcmp0(status, "deferred") == 0) {
        set_hex(cr, 0x514D45, 1.0);
        cairo_arc(cr, cx, cy, r, 0, 2 * M_PI);
        cairo_stroke(cr);
        cairo_move_to(cr, cx, cy - r * 0.48);
        cairo_line_to(cr, cx, cy);
        cairo_line_to(cr, cx + r * 0.42, cy + r * 0.22);
        cairo_stroke(cr);
    } else {
        // open
        set_hex(cr, 0x16232A, 1.0);
        cairo_arc(cr, cx, cy, r, 0, 2 * M_PI);
        cairo_stroke(cr);
    }
}

GtkWidget *bocka_status_glyph_new(const char *status, int size) {
    GtkWidget *da = gtk_drawing_area_new();
    gtk_drawing_area_set_content_width(GTK_DRAWING_AREA(da), size);
    gtk_drawing_area_set_content_height(GTK_DRAWING_AREA(da), size);
    gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(da), draw_status_glyph, g_strdup(status ? status : "open"), g_free);
    return da;
}

static void draw_sidebar_icon(GtkDrawingArea *area, cairo_t *cr, int width, int height, gpointer user_data) {
    (void)area;
    const char *kind = (const char *)user_data;
    double cx = width / 2.0, cy = height / 2.0;
    double r = (width < height ? width : height) * 0.40;
    cairo_set_line_width(cr, 1.5);
    cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND);
    cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND);

    if (g_strcmp0(kind, "ready") == 0) {
        set_hex(cr, 0x0B5E54, 1.0);
        cairo_arc(cr, cx, cy, r, 0, 2 * M_PI);
        cairo_stroke(cr);
        cairo_move_to(cr, cx - r * 0.42, cy + r * 0.04);
        cairo_line_to(cr, cx - r * 0.10, cy + r * 0.36);
        cairo_line_to(cr, cx + r * 0.44, cy - r * 0.30);
        cairo_stroke(cr);
    } else if (g_strcmp0(kind, "inProgress") == 0) {
        set_hex(cr, 0x0B5E54, 1.0);
        // Hammer/tool glyph
        cairo_move_to(cr, cx - r * 0.65, cy + r * 0.65);
        cairo_line_to(cr, cx + r * 0.20, cy - r * 0.20);
        cairo_stroke(cr);
        cairo_set_line_width(cr, 2.2);
        cairo_move_to(cr, cx - r * 0.15, cy - r * 0.65);
        cairo_line_to(cr, cx + r * 0.65, cy + r * 0.15);
        cairo_stroke(cr);
    } else if (g_strcmp0(kind, "needsYou") == 0) {
        set_hex(cr, 0x0B5E54, 1.0);
        cairo_arc(cr, cx, cy, r, 0, 2 * M_PI);
        cairo_stroke(cr);
        // head
        cairo_arc(cr, cx, cy - r * 0.22, r * 0.28, 0, 2 * M_PI);
        cairo_fill(cr);
        // shoulders
        cairo_arc(cr, cx, cy + r * 0.78, r * 0.56, M_PI * 1.18, M_PI * 1.82);
        cairo_fill(cr);
    } else if (g_strcmp0(kind, "search") == 0) {
        set_hex(cr, 0x514D45, 1.0);
        cairo_arc(cr, cx - r * 0.16, cy - r * 0.16, r * 0.68, 0, 2 * M_PI);
        cairo_stroke(cr);
        cairo_move_to(cr, cx + r * 0.34, cy + r * 0.34);
        cairo_line_to(cr, cx + r * 0.85, cy + r * 0.85);
        cairo_stroke(cr);
    } else if (g_strcmp0(kind, "chevron-right") == 0) {
        set_hex(cr, 0x514D45, 1.0);
        cairo_move_to(cr, cx - r * 0.28, cy - r * 0.55);
        cairo_line_to(cr, cx + r * 0.35, cy);
        cairo_line_to(cr, cx - r * 0.28, cy + r * 0.55);
        cairo_stroke(cr);
    } else if (g_strcmp0(kind, "chevron-down") == 0) {
        set_hex(cr, 0x514D45, 1.0);
        cairo_move_to(cr, cx - r * 0.55, cy - r * 0.25);
        cairo_line_to(cr, cx, cy + r * 0.35);
        cairo_line_to(cr, cx + r * 0.55, cy - r * 0.25);
        cairo_stroke(cr);
    } else if (g_strcmp0(kind, "sidebar") == 0) {
        set_hex(cr, 0x514D45, 1.0);
        draw_rounded_rect(cr, cx - r * 0.95, cy - r * 0.75, r * 1.9, r * 1.5, 2.0);
        cairo_stroke(cr);
        cairo_move_to(cr, cx - r * 0.30, cy - r * 0.75);
        cairo_line_to(cr, cx - r * 0.30, cy + r * 0.75);
        cairo_stroke(cr);
    } else if (g_strcmp0(kind, "plus") == 0) {
        set_hex(cr, 0x0B5E54, 1.0);
        cairo_move_to(cr, cx, cy - r * 0.72);
        cairo_line_to(cr, cx, cy + r * 0.72);
        cairo_move_to(cr, cx - r * 0.72, cy);
        cairo_line_to(cr, cx + r * 0.72, cy);
        cairo_stroke(cr);
    }
}

GtkWidget *bocka_sidebar_icon_new(const char *kind, int size) {
    GtkWidget *da = gtk_drawing_area_new();
    gtk_drawing_area_set_content_width(GTK_DRAWING_AREA(da), size);
    gtk_drawing_area_set_content_height(GTK_DRAWING_AREA(da), size);
    gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(da), draw_sidebar_icon, g_strdup(kind ? kind : ""), g_free);
    return da;
}

typedef struct {
    uint32_t rgb;
    int hollow;
} DotSpec;

static void draw_status_dot(GtkDrawingArea *area, cairo_t *cr, int width, int height, gpointer user_data) {
    (void)area;
    DotSpec *spec = (DotSpec *)user_data;
    double cx = width / 2.0, cy = height / 2.0;
    double r = (width < height ? width : height) * 0.42;
    set_hex(cr, spec->rgb, 1.0);
    cairo_arc(cr, cx, cy, r, 0, 2 * M_PI);
    if (spec->hollow) {
        cairo_set_line_width(cr, 1.2);
        cairo_stroke(cr);
    } else {
        cairo_fill(cr);
    }
}

GtkWidget *bocka_status_dot_new(const char *hex_color, int hollow, int size) {
    GtkWidget *da = gtk_drawing_area_new();
    gtk_drawing_area_set_content_width(GTK_DRAWING_AREA(da), size);
    gtk_drawing_area_set_content_height(GTK_DRAWING_AREA(da), size);
    DotSpec *spec = g_new(DotSpec, 1);
    const char *p = hex_color && hex_color[0] == '#' ? hex_color + 1 : (hex_color ? hex_color : "514D45");
    spec->rgb = (uint32_t)strtoul(p, NULL, 16);
    spec->hollow = hollow;
    gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(da), draw_status_dot, spec, g_free);
    return da;
}

// MARK: - TextView & widget helpers

char *bocka_textview_get_text(GtkWidget *tv) {
    GtkTextBuffer *buf = gtk_text_view_get_buffer(GTK_TEXT_VIEW(tv));
    GtkTextIter start, end;
    gtk_text_buffer_get_bounds(buf, &start, &end);
    return gtk_text_buffer_get_text(buf, &start, &end, FALSE);
}

void bocka_textview_set_text(GtkWidget *tv, const char *text) {
    GtkTextBuffer *buf = gtk_text_view_get_buffer(GTK_TEXT_VIEW(tv));
    gtk_text_buffer_set_text(buf, text ? text : "", -1);
}

int bocka_widget_is_text_input(GtkWidget *w) {
    if (!w) return 0;
    return (GTK_IS_EDITABLE(w) || GTK_IS_TEXT(w) || GTK_IS_TEXT_VIEW(w)) ? 1 : 0;
}

int bocka_widget_in_popover(GtkWidget *w) {
    for (GtkWidget *cur = w; cur != NULL; cur = gtk_widget_get_parent(cur)) {
        if (GTK_IS_POPOVER(cur)) return 1;
    }
    return 0;
}

void bocka_label_set_markup_safe(GtkWidget *label, const char *markup, const char *fallback) {
    if (!label || !GTK_IS_LABEL(label)) return;
    if (markup && pango_parse_markup(markup, -1, 0, NULL, NULL, NULL, NULL)) {
        gtk_label_set_markup(GTK_LABEL(label), markup);
    } else {
        gtk_label_set_text(GTK_LABEL(label), fallback ? fallback : (markup ? markup : ""));
    }
}

double bocka_scrolled_get_vscroll(GtkWidget *widget) {
    if (!widget || !GTK_IS_SCROLLED_WINDOW(widget)) return 0.0;
    GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(widget));
    return vadj ? gtk_adjustment_get_value(vadj) : 0.0;
}

void bocka_scrolled_set_vscroll(GtkWidget *widget, double value) {
    if (!widget || !GTK_IS_SCROLLED_WINDOW(widget)) return;
    GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(widget));
    if (!vadj) return;
    double upper = gtk_adjustment_get_upper(vadj) - gtk_adjustment_get_page_size(vadj);
    if (upper < 0) upper = 0;
    if (value < 0) value = 0;
    if (value > upper) value = upper;
    gtk_adjustment_set_value(vadj, value);
}

void bocka_box_clear(GtkWidget *box) {
    if (!box) return;
    GtkWidget *child;
    while ((child = gtk_widget_get_first_child(box)) != NULL) {
        gtk_box_remove(GTK_BOX(box), child);
    }
}

// MARK: - Dialogs, clipboard, desktop integration

static void on_folder_picked(GObject *source, GAsyncResult *res, gpointer user_data) {
    CallbackBox *box = (CallbackBox *)user_data;
    GFile *file = gtk_file_dialog_select_folder_finish(GTK_FILE_DIALOG(source), res, NULL);
    if (file) {
        char *path = g_file_get_path(file);
        if (path) {
            ((BockaStrFn)box->fn1)(box->ctx, path);
            g_free(path);
        }
        g_object_unref(file);
    }
    callback_box_destroy(box);
    g_object_unref(source);
}

void bocka_pick_folder(GtkWindow *parent, const char *title, const char *initial, void *ctx, BockaStrFn cb, BockaFreeFn free_ctx) {
    GtkFileDialog *dialog = gtk_file_dialog_new();
    if (title) gtk_file_dialog_set_title(dialog, title);
    CallbackBox *box = callback_box_new(ctx, free_ctx);
    box->fn1 = (void *)cb;
    if (initial) {
        GFile *folder = g_file_new_for_path(initial);
        gtk_file_dialog_set_initial_folder(dialog, folder);
        g_object_unref(folder);
    }
    gtk_file_dialog_select_folder(dialog, parent, NULL, on_folder_picked, box);
}

static void on_file_picked(GObject *source, GAsyncResult *res, gpointer user_data) {
    CallbackBox *box = (CallbackBox *)user_data;
    GFile *file = gtk_file_dialog_open_finish(GTK_FILE_DIALOG(source), res, NULL);
    if (file) {
        char *path = g_file_get_path(file);
        if (path) {
            ((BockaStrFn)box->fn1)(box->ctx, path);
            g_free(path);
        }
        g_object_unref(file);
    }
    callback_box_destroy(box);
    g_object_unref(source);
}

void bocka_pick_file(GtkWindow *parent, const char *title, void *ctx, BockaStrFn cb, BockaFreeFn free_ctx) {
    GtkFileDialog *dialog = gtk_file_dialog_new();
    if (title) gtk_file_dialog_set_title(dialog, title);
    GtkFileFilter *md = gtk_file_filter_new();
    gtk_file_filter_set_name(md, "Markdown & text files");
    gtk_file_filter_add_pattern(md, "*.md");
    gtk_file_filter_add_mime_type(md, "text/plain");
    GListStore *filters = g_list_store_new(GTK_TYPE_FILE_FILTER);
    g_list_store_append(filters, md);
    g_object_unref(md);
    gtk_file_dialog_set_filters(dialog, G_LIST_MODEL(filters));
    g_object_unref(filters);
    CallbackBox *box = callback_box_new(ctx, free_ctx);
    box->fn1 = (void *)cb;
    gtk_file_dialog_open(dialog, parent, NULL, on_file_picked, box);
}

static void on_alert_chosen(GObject *source, GAsyncResult *res, gpointer user_data) {
    CallbackBox *box = (CallbackBox *)user_data;
    int choice = gtk_alert_dialog_choose_finish(GTK_ALERT_DIALOG(source), res, NULL);
    ((BockaIntFn)box->fn1)(box->ctx, choice);
    callback_box_destroy(box);
    g_object_unref(source);
}

void bocka_alert_unsaved(GtkWindow *parent, const char *heading, const char *body, void *ctx, BockaIntFn cb, BockaFreeFn free_ctx) {
    GtkAlertDialog *alert = gtk_alert_dialog_new("%s", heading ? heading : "Unsaved edits");
    if (body) gtk_alert_dialog_set_detail(alert, body);
    const char *buttons[] = { "Review", "Discard", "Cancel", NULL };
    gtk_alert_dialog_set_buttons(alert, buttons);
    gtk_alert_dialog_set_default_button(alert, 0);
    gtk_alert_dialog_set_cancel_button(alert, 2);
    gtk_alert_dialog_set_modal(alert, TRUE);
    CallbackBox *box = callback_box_new(ctx, free_ctx);
    box->fn1 = (void *)cb;
    gtk_alert_dialog_choose(alert, parent, NULL, on_alert_chosen, box);
}

void bocka_set_clipboard(GtkWidget *widget, const char *text) {
    if (!widget || !text) return;
    GdkClipboard *clip = gtk_widget_get_clipboard(widget);
    if (clip) gdk_clipboard_set_text(clip, text);
}

void bocka_open_in_files(const char *path) {
    if (!path) return;
    char *dir = g_path_get_dirname(path);
    const char *argv[] = { "xdg-open", dir, NULL };
    g_spawn_async(NULL, (char **)argv, NULL, G_SPAWN_SEARCH_PATH, NULL, NULL, NULL, NULL);
    g_free(dir);
}

// MARK: - Timers & idle

static gboolean on_timeout(gpointer user_data) {
    CallbackBox *box = (CallbackBox *)user_data;
    return ((BockaBoolReturnFn)box->fn1)(box->ctx) ? G_SOURCE_CONTINUE : G_SOURCE_REMOVE;
}

unsigned int bocka_timeout_add(unsigned int ms, void *ctx, BockaBoolReturnFn cb, BockaFreeFn free_ctx) {
    CallbackBox *box = callback_box_new(ctx, free_ctx);
    box->fn1 = (void *)cb;
    return g_timeout_add_full(G_PRIORITY_DEFAULT, ms, on_timeout, box, callback_box_destroy);
}

void bocka_source_remove(unsigned int id) {
    if (id != 0) g_source_remove(id);
}

static gboolean on_idle(gpointer user_data) {
    CallbackBox *box = (CallbackBox *)user_data;
    ((BockaVoidFn)box->fn1)(box->ctx);
    return G_SOURCE_REMOVE;
}

void bocka_idle_add(void *ctx, BockaVoidFn cb, BockaFreeFn free_ctx) {
    CallbackBox *box = callback_box_new(ctx, free_ctx);
    box->fn1 = (void *)cb;
    g_idle_add_full(G_PRIORITY_DEFAULT_IDLE, on_idle, box, callback_box_destroy);
}

// MARK: - Images & Screenshots

GdkPixbuf *bocka_decode_pixbuf(const char *path, int max_pixels, int *out_w, int *out_h) {
    if (!path) return NULL;
    GdkPixbuf *pb = gdk_pixbuf_new_from_file_at_scale(path, max_pixels, max_pixels, TRUE, NULL);
    if (!pb) return NULL;
    GdkPixbuf *oriented = gdk_pixbuf_apply_embedded_orientation(pb);
    g_object_unref(pb);
    if (!oriented) return NULL;
    if (out_w) *out_w = gdk_pixbuf_get_width(oriented);
    if (out_h) *out_h = gdk_pixbuf_get_height(oriented);
    return oriented;
}

GdkTexture *bocka_texture_from_pixbuf(GdkPixbuf *pixbuf) {
    if (!pixbuf) return NULL;
    G_GNUC_BEGIN_IGNORE_DEPRECATIONS
    return gdk_texture_new_for_pixbuf(pixbuf);
    G_GNUC_END_IGNORE_DEPRECATIONS
}

void bocka_pixbuf_unref(GdkPixbuf *pixbuf) {
    if (pixbuf) g_object_unref(pixbuf);
}

GdkTexture *bocka_texture_from_file(const char *path, int *out_w, int *out_h) {
    if (!path) return NULL;
    GdkTexture *tex = gdk_texture_new_from_filename(path, NULL);
    if (!tex) return NULL;
    if (out_w) *out_w = gdk_texture_get_width(tex);
    if (out_h) *out_h = gdk_texture_get_height(tex);
    return tex;
}

GtkWidget *bocka_picture_from_texture(GdkTexture *tex) {
    if (!tex) return NULL;
    GtkWidget *pic = gtk_picture_new_for_paintable(GDK_PAINTABLE(tex));
    g_object_unref(tex);
    gtk_picture_set_content_fit(GTK_PICTURE(pic), GTK_CONTENT_FIT_CONTAIN);
    gtk_picture_set_can_shrink(GTK_PICTURE(pic), TRUE);
    return pic;
}

void bocka_label_set_text(GtkWidget *label, const char *text) {
    if (label && GTK_IS_LABEL(label)) {
        gtk_label_set_text(GTK_LABEL(label), text ? text : "");
    }
}

int bocka_label_has_selection(GtkWidget *widget) {
    if (!widget || !GTK_IS_LABEL(widget)) return 0;
    int s = 0, e = 0;
    return gtk_label_get_selection_bounds(GTK_LABEL(widget), &s, &e) ? 1 : 0;
}

int bocka_screenshot(GtkWidget *window, const char *png_path) {
    if (!window || !png_path) return 0;
    int width = gtk_widget_get_width(window), height = gtk_widget_get_height(window);
    GskRenderer *renderer = gtk_native_get_renderer(GTK_NATIVE(window));
    if (!renderer || width <= 0 || height <= 0) return 0;
    GdkPaintable *paintable = gtk_widget_paintable_new(window);
    GtkSnapshot *snapshot = gtk_snapshot_new();
    gdk_paintable_snapshot(paintable, snapshot, width, height);
    GskRenderNode *node = gtk_snapshot_free_to_node(snapshot);
    g_object_unref(paintable);
    if (!node) return 0;
    GdkTexture *texture = gsk_renderer_render_texture(renderer, node, NULL);
    gsk_render_node_unref(node);
    if (!texture) return 0;
    gboolean written = gdk_texture_save_to_png(texture, png_path);
    g_object_unref(texture);
    return written ? 1 : 0;
}

// MARK: - Recursive inotify watcher

struct BockaWatcher {
    int fd;
    guint fd_source;
    guint debounce_source;
    guint retry_source;
    char *root;
    GHashTable *wd_to_path;
    void *ctx;
    BockaVoidFn on_change;
    BockaFreeFn free_ctx;
};

static const uint32_t WATCH_MASK = IN_CLOSE_WRITE | IN_MOVED_TO | IN_MOVED_FROM | IN_CREATE | IN_DELETE | IN_MODIFY;

static gboolean watcher_retry(gpointer data);

static void watcher_missing(BockaWatcher *w) {
    if (!w->retry_source) w->retry_source = g_timeout_add_seconds(5, watcher_retry, w);
}

static void watcher_add_tree(BockaWatcher *w, const char *dir_path, int depth) {
    if (depth > 4) return;
    int wd = inotify_add_watch(w->fd, dir_path, WATCH_MASK);
    if (wd < 0) {
        watcher_missing(w);
        return;
    }
    g_hash_table_replace(w->wd_to_path, GINT_TO_POINTER(wd), g_strdup(dir_path));

    DIR *d = opendir(dir_path);
    if (!d) return;
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (ent->d_name[0] == '.') continue;
        // Register folders on the window thread. Skip ordinary item files
        // before allocating paths or issuing a separate lookup for each.
        // Some filesystems give no type, so keep the lstat fallback.
        if (ent->d_type != DT_DIR && ent->d_type != DT_UNKNOWN) continue;
        char *sub = g_build_filename(dir_path, ent->d_name, NULL);
        struct stat st;
        if (lstat(sub, &st) == 0 && S_ISDIR(st.st_mode)) {
            watcher_add_tree(w, sub, depth + 1);
        }
        g_free(sub);
    }
    closedir(d);
}

static gboolean watcher_debounce_fire(gpointer user_data) {
    BockaWatcher *w = (BockaWatcher *)user_data;
    w->debounce_source = 0;
    if (w->on_change) w->on_change(w->ctx);
    return G_SOURCE_REMOVE;
}

static gboolean watcher_on_readable(gint fd, GIOCondition cond, gpointer user_data) {
    (void)cond;
    BockaWatcher *w = (BockaWatcher *)user_data;
    char buf[4096] __attribute__((aligned(__alignof__(struct inotify_event))));
    gboolean relevant = FALSE;
    for (;;) {
        ssize_t len = read(fd, buf, sizeof buf);
        if (len <= 0) break;
        for (char *ptr = buf; ptr < buf + len; ) {
            const struct inotify_event *ev = (const struct inotify_event *)ptr;
            ptr += sizeof(struct inotify_event) + ev->len;
            if ((ev->mask & IN_ISDIR) && (ev->mask & (IN_CREATE | IN_MOVED_TO)) && ev->len > 0) {
                const char *parent = (const char *)g_hash_table_lookup(w->wd_to_path, GINT_TO_POINTER(ev->wd));
                if (parent) {
                    char *sub = g_build_filename(parent, ev->name, NULL);
                    watcher_add_tree(w, sub, 1);
                    g_free(sub);
                }
            }
            if (ev->mask & IN_IGNORED) {
                g_hash_table_remove(w->wd_to_path, GINT_TO_POINTER(ev->wd));
            } else {
                relevant = TRUE;
            }
        }
    }
    if (relevant) {
        if (w->debounce_source) g_source_remove(w->debounce_source);
        w->debounce_source = g_timeout_add(200, watcher_debounce_fire, w);
    }
    return G_SOURCE_CONTINUE;
}

static void watcher_start(BockaWatcher *w) {
    if (w->fd < 0) {
        w->fd = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
        if (w->fd < 0) {
            watcher_missing(w);
            return;
        }
        w->fd_source = g_unix_fd_add(w->fd, G_IO_IN, watcher_on_readable, w);
    }
    watcher_add_tree(w, w->root, 0);
}

// A full inotify quota must not freeze the inbox. Refresh through the normal
// background reader while coverage is missing and once after it is restored.
static gboolean watcher_retry(gpointer data) {
    BockaWatcher *w = data;
    w->retry_source = 0;
    watcher_start(w);
    if (w->on_change) w->on_change(w->ctx);
    return G_SOURCE_REMOVE;
}

BockaWatcher *bocka_watcher_new(const char *root_path, void *ctx, BockaVoidFn on_change, BockaFreeFn free_ctx) {
    if (!root_path) return NULL;
    BockaWatcher *w = g_new0(BockaWatcher, 1);
    w->fd = -1;
    w->root = g_strdup(root_path);
    w->wd_to_path = g_hash_table_new_full(g_direct_hash, g_direct_equal, NULL, g_free);
    w->ctx = ctx;
    w->on_change = on_change;
    w->free_ctx = free_ctx;
    watcher_start(w);
    return w;
}

void bocka_watcher_free(BockaWatcher *w) {
    if (!w) return;
    if (w->debounce_source) g_source_remove(w->debounce_source);
    if (w->retry_source) g_source_remove(w->retry_source);
    if (w->fd_source) g_source_remove(w->fd_source);
    if (w->fd >= 0) close(w->fd);
    g_hash_table_destroy(w->wd_to_path);
    g_free(w->root);
    if (w->free_ctx && w->ctx) w->free_ctx(w->ctx);
    g_free(w);
}

// An immutable snapshot, addressed by position. GTK asks for rows near the
// viewport and can bind the same list item to another position as it scrolls.
typedef struct {
    void *ctx;
    BockaRowFn build;
    int outline;
    BockaFreeFn release;
} RowFactory;

static void rows_free(gpointer data, GClosure *closure) {
    (void)closure;
    RowFactory *rows = data;
    rows->release(rows->ctx);
    g_free(rows);
}

// GTK binds hundreds of list items ahead of the visible ones. Reserve
// the height of the single line and its padding. Create the controls
// only when GTK maps the row. The snapshot stays fixed until unbind.
static gboolean fill_outline(gpointer data) {
    GtkWidget *box = data;
    RowFactory *rows = g_object_get_data(G_OBJECT(box), "rows");
    if (rows && gtk_widget_get_mapped(box) && !gtk_widget_get_first_child(box)) {
        unsigned position = GPOINTER_TO_UINT(g_object_get_data(G_OBJECT(box), "position"));
        gtk_box_append(GTK_BOX(box), rows->build(rows->ctx, position));
    }
    return G_SOURCE_REMOVE;
}

static void map_outline(GtkWidget *box, gpointer data) {
    (void)data;
    // At first even the offscreen rows map, until the first allocation.
    if (!gtk_widget_get_first_child(box))
        g_idle_add_full(G_PRIORITY_HIGH_IDLE + 30, fill_outline, g_object_ref(box), g_object_unref);
}

static void bind_row(GtkSignalListItemFactory *factory, GtkListItem *item, gpointer data) {
    (void)factory;
    RowFactory *rows = data;
    gtk_list_item_set_activatable(item, FALSE);
    gtk_list_item_set_selectable(item, FALSE);
    unsigned position = gtk_list_item_get_position(item);
    if (rows->outline) {
        GtkWidget *box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
        gtk_widget_set_size_request(box, 1, 34);
        g_object_set_data(G_OBJECT(box), "position", GUINT_TO_POINTER(position));
        g_object_set_data(G_OBJECT(box), "rows", rows);
        g_signal_connect(box, "map", G_CALLBACK(map_outline), NULL);
        gtk_list_item_set_child(item, box);
    } else {
        gtk_list_item_set_child(item, rows->build(rows->ctx, position));
    }
}

static void unbind_row(GtkSignalListItemFactory *factory, GtkListItem *item, gpointer data) {
    (void)factory;
    (void)data;
    // A queued fill may still hold the box after its factory is gone.
    GtkWidget *child = gtk_list_item_get_child(item);
    if (child) g_object_set_data(G_OBJECT(child), "rows", NULL);
    gtk_list_item_set_child(item, NULL);
}

GtkWidget *bocka_rows(unsigned count, int outline, void *ctx, BockaRowFn build, BockaFreeFn release) {
    const char **places = g_new0(const char *, count + 1);
    for (unsigned i = 0; i < count; ++i) places[i] = "";
    GtkStringList *model = gtk_string_list_new(places);
    g_free(places);
    GtkListItemFactory *factory = gtk_signal_list_item_factory_new();
    RowFactory *rows = g_new(RowFactory, 1);
    *rows = (RowFactory){ctx, build, outline, release};
    g_signal_connect_data(factory, "bind", G_CALLBACK(bind_row), rows, rows_free, 0);
    g_signal_connect(factory, "unbind", G_CALLBACK(unbind_row), NULL);
    GtkWidget *view = gtk_list_view_new(GTK_SELECTION_MODEL(gtk_no_selection_new(G_LIST_MODEL(model))), factory);
    gtk_widget_add_css_class(view, "bocka-rows");
    return view;
}

static gboolean scroll_allocated(GtkWidget *view, GdkFrameClock *clock, gpointer data) {
    (void)clock;
    GtkAdjustment *adj = gtk_scrollable_get_vadjustment(GTK_SCROLLABLE(view));
    if (!adj || gtk_adjustment_get_page_size(adj) <= 0) return G_SOURCE_CONTINUE;
    unsigned position = GPOINTER_TO_UINT(data);
#if GTK_CHECK_VERSION(4, 12, 0)
    gtk_list_view_scroll_to(GTK_LIST_VIEW(view), position, GTK_LIST_SCROLL_NONE, NULL);
#else
    gtk_widget_activate_action(view, "list.scroll-to-item", "u", position);
#endif
    return G_SOURCE_REMOVE;
}

void bocka_show_row(GtkWidget *view, unsigned position) {
    // When jumping straight to a project its first allocation may still
    // be pending. Wait until there is a viewport to scroll.
    gtk_widget_add_tick_callback(view, scroll_allocated, GUINT_TO_POINTER(position), NULL);
}
