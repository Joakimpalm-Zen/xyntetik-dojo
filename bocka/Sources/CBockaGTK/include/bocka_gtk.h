#ifndef BOCKA_GTK_H
#define BOCKA_GTK_H

#include <gtk/gtk.h>
#include <stddef.h>

typedef void (*BockaFreeFn)(void *ctx);
typedef void (*BockaVoidFn)(void *ctx);
typedef void (*BockaIntFn)(void *ctx, int value);
typedef void (*BockaStrFn)(void *ctx, const char *value);
typedef int (*BockaBoolReturnFn)(void *ctx);
typedef int (*BockaKeyFn)(void *ctx, unsigned int keyval, unsigned int keycode, unsigned int state);
typedef void (*BockaClickFn)(void *ctx, int n_press, double x, double y, int button);
typedef void (*BockaPopoverFn)(void *ctx, GtkWidget *popover);
typedef int (*BockaDropMotionFn)(void *ctx, double x, double y, int width, int height);
typedef void (*BockaDropFn)(void *ctx, const char *text, double x, double y, int width, int height);

typedef GtkWidget *(*BockaRowFn)(void *ctx, unsigned position);
GtkWidget *bocka_rows(unsigned count, int outline, void *ctx, BockaRowFn build, BockaFreeFn release);
void bocka_show_row(GtkWidget *view, unsigned position);

// libdispatch main queue <-> GLib main loop bridge
void bocka_dispatch_attach(void);

// CSS & styling
void bocka_apply_css(const char *css);
void bocka_widget_add_class(GtkWidget *widget, const char *name);
void bocka_widget_remove_class(GtkWidget *widget, const char *name);

// Application & window lifecycle
GtkApplication *bocka_app_new(const char *app_id, int unique);
void bocka_app_on_activate(GtkApplication *app, void *ctx, BockaVoidFn cb, BockaFreeFn free_ctx);
void bocka_app_on_shutdown(GtkApplication *app, void *ctx, BockaVoidFn cb, BockaFreeFn free_ctx);
int bocka_app_run(GtkApplication *app);
void bocka_window_on_close(GtkWindow *window, void *ctx, BockaBoolReturnFn cb, BockaFreeFn free_ctx);

// Common widget signals
void bocka_on_clicked(GtkWidget *button, void *ctx, BockaVoidFn cb, BockaFreeFn free_ctx);
void bocka_on_toggled(GtkWidget *check, void *ctx, BockaIntFn cb, BockaFreeFn free_ctx);
void bocka_on_entry_changed(GtkWidget *entry, void *ctx, BockaStrFn cb, BockaFreeFn free_ctx);
void bocka_on_entry_activate(GtkWidget *entry, void *ctx, BockaStrFn cb, BockaFreeFn free_ctx);
void bocka_on_textview_changed(GtkWidget *textview, void *ctx, BockaVoidFn cb, BockaFreeFn free_ctx);
void bocka_on_key_pressed(GtkWidget *widget, int capture, void *ctx, BockaKeyFn cb, BockaFreeFn free_ctx);
void bocka_on_click(GtkWidget *widget, int button, void *ctx, BockaClickFn cb, BockaFreeFn free_ctx);
void bocka_on_press_seen(GtkWidget *widget, void *ctx, BockaVoidFn cb, BockaFreeFn free_ctx);
// Gives `widget` the keys as soon as it is on the screen: at once when it is, else when it gets there.
// For a field made for something the user just asked for, before it has been put into the window.
void bocka_focus_when_shown(GtkWidget *widget);
int bocka_is_editable(GtkWidget *widget);
const char *bocka_editable_text(GtkWidget *widget);

// For a test that runs the real window (BOCKA_TEST_STATE). The middle of the `nth` widget under `root`
// that is on the screen, carries `css_class` (when one is given) and, when `label` is given, is a
// button or a label with that text: in the coordinates of the window's surface, which are the
// screen's in an X server that has no window manager. Returns 0 when there is none.
int bocka_test_find(GtkWidget *root, const char *css_class, const char *label, int nth, double *x, double *y);
// What the field that has the keys in `window` holds: an entry's text or a text view's. The caller
// frees it with g_free. NULL when the keys are with nothing that holds text.
char *bocka_test_focus_text(GtkWindow *window);
void bocka_on_context_menu(GtkWidget *widget, void *ctx, BockaPopoverFn builder, BockaFreeFn free_ctx);
void bocka_on_popover_button(GtkWidget *button, void *ctx, BockaPopoverFn builder, BockaFreeFn free_ctx);
void bocka_show_popover_at(GtkWidget *parent, double x, double y, GtkWidget *popover);

// Drag & Drop (text ID payload)
void bocka_enable_drag_source(GtkWidget *widget, const char *text, void *ctx, BockaVoidFn on_begin, BockaVoidFn on_end, BockaFreeFn free_ctx);
void bocka_enable_drop_target(GtkWidget *widget, void *ctx, BockaDropMotionFn on_motion, BockaVoidFn on_leave, BockaDropFn on_drop, BockaFreeFn free_ctx);

// Custom wrapping layout container (FlowLayout equivalent)
GtkWidget *bocka_wrap_box_new(int h_spacing, int v_spacing);
void bocka_wrap_box_append(GtkWidget *box, GtkWidget *child);

// Custom Cairo drawings (exact Xyntetik Bocka visual identity)
GtkWidget *bocka_mark_new(int size, double opacity);
GtkWidget *bocka_status_glyph_new(const char *status, int size);
GtkWidget *bocka_sidebar_icon_new(const char *kind, int size);
GtkWidget *bocka_status_dot_new(const char *hex_color, int hollow, int size);

// TextView & widget helpers
char *bocka_textview_get_text(GtkWidget *tv);
void bocka_textview_set_text(GtkWidget *tv, const char *text);
int bocka_widget_is_text_input(GtkWidget *w);
int bocka_widget_in_popover(GtkWidget *w);
void bocka_label_set_markup_safe(GtkWidget *label, const char *markup, const char *fallback);

// Scrolling & focus
double bocka_scrolled_get_vscroll(GtkWidget *widget);
void bocka_scrolled_set_vscroll(GtkWidget *widget, double value);
void bocka_box_clear(GtkWidget *box);

// Dialogs, clipboard, desktop integration
void bocka_pick_folder(GtkWindow *parent, const char *title, const char *initial, void *ctx, BockaStrFn cb, BockaFreeFn free_ctx);
void bocka_pick_file(GtkWindow *parent, const char *title, void *ctx, BockaStrFn cb, BockaFreeFn free_ctx);
void bocka_alert_unsaved(GtkWindow *parent, const char *heading, const char *body, void *ctx, BockaIntFn cb, BockaFreeFn free_ctx);
void bocka_set_clipboard(GtkWidget *widget, const char *text);
void bocka_open_in_files(const char *path);

// Timers & idle
unsigned int bocka_timeout_add(unsigned int ms, void *ctx, BockaBoolReturnFn cb, BockaFreeFn free_ctx);
void bocka_source_remove(unsigned int id);
void bocka_idle_add(void *ctx, BockaVoidFn cb, BockaFreeFn free_ctx);

// Images & Screenshots
GdkPixbuf *bocka_decode_pixbuf(const char *path, int max_pixels, int *out_w, int *out_h);
GdkTexture *bocka_texture_from_pixbuf(GdkPixbuf *pixbuf);
void bocka_pixbuf_unref(GdkPixbuf *pixbuf);
GdkTexture *bocka_texture_from_file(const char *path, int *out_w, int *out_h);
GtkWidget *bocka_picture_from_texture(GdkTexture *tex);
void bocka_label_set_text(GtkWidget *label, const char *text);
int bocka_label_has_selection(GtkWidget *widget);
int bocka_screenshot(GtkWidget *window, const char *png_path);

// Recursive inotify watcher for a Bocka store folder (debounced on GLib main loop)
typedef struct BockaWatcher BockaWatcher;
BockaWatcher *bocka_watcher_new(const char *root_path, void *ctx, BockaVoidFn on_change, BockaFreeFn free_ctx);
void bocka_watcher_free(BockaWatcher *watcher);

#endif
