// The Linux window: GTK 4, a VTE terminal in each pane. See dojo_ui.h.
#include "dojo_ui.h"

#include <gtk/gtk.h>
#include <vte/vte.h>
#include <glib-unix.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

struct DojoApp {
    GtkApplication *gtk;
    GtkWidget *window;
    GtkWidget *stack;
    GtkWidget *grid;
    GtkWidget *tabs;
    GtkWidget *all_tab;
    DojoPane *solo;
    GtkWidget *problem;
    GtkWidget *saved_bar;
    GtkWidget *saved_label;
    GPtrArray *panes;
    DojoAppCallbacks cb;
    guint size_timer;
    double font_points;
};

struct DojoPane {
    DojoApp *app;
    GtkWidget *box;
    GtkWidget *dot;
    GtkWidget *name;
    GtkWidget *detail;
    GtkWidget *term;
    GtkWidget *tab;
    GtkWidget *tab_dot;
    GtkWidget *tab_name;
    DojoPaneCallbacks cb;
    int columns;
    int rows;
    gboolean live;
};

// The Mac app's colours (Theme.swift): paper, ink, Novel's sixteen and the state dots.
static const char *STYLE =
    "window.dojo { background: #E8E3CD; color: #16232A; }"
    ".dojo-pane { border: 1px solid alpha(#16232A, 0.22); border-radius: 6px; background: #DFDBC3; }"
    ".dojo-pane.focused { border-color: #14A08F; }"
    ".dojo-header { padding: 3px 8px; }"
    ".dojo-pane vte-terminal { padding: 2px 8px 6px 8px; }"
    ".dojo-name { font-weight: bold; color: #0B5E54; }"
    ".dojo-detail { color: alpha(#16232A, 0.72); font-size: 0.9em; }"
    ".dojo-dot { font-size: 0.8em; }"
    ".dot-starting { color: #8C8672; }"
    ".dot-running { color: #4F6BD8; }"
    ".dot-idle { color: #0E7C6E; }"
    ".dot-prompt { color: #FF7A5C; }"
    ".dot-exited { color: #C8532F; }"
    ".dojo-bar { padding: 5px 10px; background: alpha(#FF7A5C, 0.22); }"
    ".dojo-saved { padding: 5px 10px; background: alpha(#14A08F, 0.16); }"
    ".dojo-empty { color: alpha(#16232A, 0.6); font-size: 1.2em; }"
    ".dojo-tabs { padding: 4px 6px 0 6px; }"
    ".dojo-tabs button { padding: 2px 10px; min-height: 0; }"
    ".dojo-tabs button.unseen label { font-weight: bold; color: #8C3A21; }"
    ".dojo-error { color: #8C3A21; }";

static const guint32 ANSI[16] = {
    0x000000, 0xCC0000, 0x00A600, 0x999900, 0x0000B2, 0xB200B2, 0x00A6B2, 0xBFBFBF,
    0x666666, 0xE50000, 0x00D900, 0xE5E500, 0x0000FF, 0xE500E5, 0x00E5E5, 0xE5E5E5,
};

static GdkRGBA rgb(guint32 value) {
    GdkRGBA c = { ((value >> 16) & 0xFF) / 255.0f, ((value >> 8) & 0xFF) / 255.0f, (value & 0xFF) / 255.0f, 1.0f };
    return c;
}

// MARK: the grid

static int columns_for(guint count) {
    if (count <= 1) return 1;
    if (count <= 4) return 2;
    if (count <= 9) return 3;
    return 4;
}

// Every pane back in its place: a row fills before the next begins. With a pane's tab showing, that pane
// alone fills the grid. The tabs follow: All, and one for each pane, once there are two panes.
static void reflow(DojoApp *app) {
    for (guint i = 0; i < app->panes->len; i++) {
        DojoPane *pane = g_ptr_array_index(app->panes, i);
        if (gtk_widget_get_parent(pane->box) == app->grid) gtk_grid_remove(GTK_GRID(app->grid), pane->box);
    }
    if (app->solo) {
        gtk_grid_attach(GTK_GRID(app->grid), app->solo->box, 0, 0, 1, 1);
    } else {
        int columns = columns_for(app->panes->len);
        for (guint i = 0; i < app->panes->len; i++) {
            DojoPane *pane = g_ptr_array_index(app->panes, i);
            gtk_grid_attach(GTK_GRID(app->grid), pane->box, i % columns, i / columns, 1, 1);
        }
    }
    gtk_stack_set_visible_child_name(GTK_STACK(app->stack), app->panes->len == 0 ? "empty" : "grid");
    gtk_widget_set_visible(app->tabs, app->panes->len >= 2);
    gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(app->all_tab), app->solo == NULL);
    for (guint i = 0; i < app->panes->len; i++) {
        DojoPane *pane = g_ptr_array_index(app->panes, i);
        gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(pane->tab), pane == app->solo);
    }
}

// Shows one pane's tab, or the grid of all for NULL, and gives a pane the keys.
static void show_tab(DojoApp *app, DojoPane *pane) {
    DojoPane *before = app->solo;
    app->solo = pane;
    reflow(app);
    DojoPane *keys = pane ? pane : before;
    if (!keys && app->panes->len) keys = g_ptr_array_index(app->panes, 0);
    if (keys) gtk_widget_grab_focus(keys->term);
}

// The tab `step` places on from the one showing, through All and round.
static void step_tab(DojoApp *app, int step) {
    int count = (int)app->panes->len + 1, now = 0;
    for (guint i = 0; i < app->panes->len; i++) if (g_ptr_array_index(app->panes, i) == app->solo) now = (int)i + 1;
    int next = ((now + step) % count + count) % count;
    show_tab(app, next == 0 ? NULL : g_ptr_array_index(app->panes, next - 1));
}

static void on_all_tab_clicked(GtkButton *button, gpointer data) {
    show_tab(data, NULL);
}

static void on_pane_tab_clicked(GtkButton *button, gpointer data) {
    DojoPane *pane = data;
    if (pane->live) show_tab(pane->app, pane);
}

// A pane's size in cells is asked ten times a second: VTE has no signal for it without a pty of its own.
static gboolean watch_sizes(gpointer data) {
    DojoApp *app = data;
    for (guint i = 0; i < app->panes->len; i++) {
        DojoPane *pane = g_ptr_array_index(app->panes, i);
        int columns = (int)vte_terminal_get_column_count(VTE_TERMINAL(pane->term));
        int rows = (int)vte_terminal_get_row_count(VTE_TERMINAL(pane->term));
        if (columns != pane->columns || rows != pane->rows) {
            pane->columns = columns;
            pane->rows = rows;
            if (pane->live && pane->cb.resized) pane->cb.resized(pane->cb.ctx, columns, rows);
        }
    }
    return G_SOURCE_CONTINUE;
}

// MARK: a pane

static void on_commit(VteTerminal *terminal, const char *text, guint size, gpointer data) {
    DojoPane *pane = data;
    if (pane->live && pane->cb.input) pane->cb.input(pane->cb.ctx, text, size);
}

static void on_focus_enter(GtkEventControllerFocus *controller, gpointer data) {
    DojoPane *pane = data;
    gtk_widget_add_css_class(pane->box, "focused");
    if (pane->live && pane->cb.focused) pane->cb.focused(pane->cb.ctx);
}

static void on_focus_leave(GtkEventControllerFocus *controller, gpointer data) {
    DojoPane *pane = data;
    gtk_widget_remove_css_class(pane->box, "focused");
}

static void on_close_clicked(GtkButton *button, gpointer data) {
    DojoPane *pane = data;
    if (pane->live && pane->cb.close) pane->cb.close(pane->cb.ctx);
}

// Copy and paste as terminals have them on Linux: Ctrl-Shift-C and Ctrl-Shift-V.
static gboolean on_pane_key(GtkEventControllerKey *controller, guint keyval, guint keycode, GdkModifierType state, gpointer data) {
    DojoPane *pane = data;
    GdkModifierType wanted = GDK_CONTROL_MASK | GDK_SHIFT_MASK;
    if ((state & (wanted | GDK_ALT_MASK | GDK_SUPER_MASK)) != wanted) return FALSE;
    if (keyval == GDK_KEY_C || keyval == GDK_KEY_c) {
        vte_terminal_copy_clipboard_format(VTE_TERMINAL(pane->term), VTE_FORMAT_TEXT);
        return TRUE;
    }
    if (keyval == GDK_KEY_V || keyval == GDK_KEY_v) {
        vte_terminal_paste_clipboard(VTE_TERMINAL(pane->term));
        return TRUE;
    }
    return FALSE;
}

static gboolean on_drop(GtkDropTarget *target, const GValue *value, double x, double y, gpointer data) {
    DojoPane *pane = data;
    if (!G_VALUE_HOLDS(value, GDK_TYPE_FILE_LIST)) return FALSE;
    GString *paths = g_string_new(NULL);
    for (GSList *item = g_value_get_boxed(value); item; item = item->next) {
        char *path = g_file_get_path(G_FILE(item->data));
        if (!path) continue;
        if (paths->len) g_string_append_c(paths, '\n');
        g_string_append(paths, path);
        g_free(path);
    }
    gboolean taken = paths->len > 0;
    if (taken) {
        gtk_widget_grab_focus(pane->term);
        if (pane->live && pane->cb.dropped) pane->cb.dropped(pane->cb.ctx, paths->str);
    }
    g_string_free(paths, TRUE);
    return taken;
}

static void apply_font(DojoPane *pane, double points) {
    char spec[64];
    g_snprintf(spec, sizeof spec, "Monospace %.1f", points);
    // the C locale writes the point as a point
    for (char *c = spec; *c; c++) if (*c == ',') *c = '.';
    PangoFontDescription *font = pango_font_description_from_string(spec);
    vte_terminal_set_font(VTE_TERMINAL(pane->term), font);
    pango_font_description_free(font);
}

DojoPane *dojo_pane_new(DojoApp *app, const char *kind, DojoPaneCallbacks callbacks) {
    DojoPane *pane = g_new0(DojoPane, 1);
    pane->app = app;
    pane->cb = callbacks;
    pane->live = TRUE;

    pane->box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_widget_add_css_class(pane->box, "dojo-pane");
    gtk_widget_set_overflow(pane->box, GTK_OVERFLOW_HIDDEN);
    gtk_widget_set_hexpand(pane->box, TRUE);
    gtk_widget_set_vexpand(pane->box, TRUE);
    // the struct lives as long as its widgets, so a signal on the way out finds it
    g_object_set_data_full(G_OBJECT(pane->box), "dojo-pane", pane, g_free);

    GtkWidget *header = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
    gtk_widget_add_css_class(header, "dojo-header");
    pane->dot = gtk_label_new("●");
    gtk_widget_add_css_class(pane->dot, "dojo-dot");
    gtk_widget_add_css_class(pane->dot, "dot-starting");
    pane->name = gtk_label_new("");
    gtk_widget_add_css_class(pane->name, "dojo-name");
    pane->detail = gtk_label_new("");
    gtk_widget_add_css_class(pane->detail, "dojo-detail");
    gtk_label_set_ellipsize(GTK_LABEL(pane->detail), PANGO_ELLIPSIZE_END);
    gtk_label_set_xalign(GTK_LABEL(pane->detail), 0);
    gtk_widget_set_hexpand(pane->detail, TRUE);
    GtkWidget *close = gtk_button_new_from_icon_name("window-close-symbolic");
    gtk_button_set_has_frame(GTK_BUTTON(close), FALSE);
    gtk_widget_set_tooltip_text(close, "Close this pane");
    gtk_widget_set_focus_on_click(close, FALSE);
    g_signal_connect(close, "clicked", G_CALLBACK(on_close_clicked), pane);
    gtk_box_append(GTK_BOX(header), pane->dot);
    gtk_box_append(GTK_BOX(header), pane->name);
    gtk_box_append(GTK_BOX(header), pane->detail);
    gtk_box_append(GTK_BOX(header), close);

    pane->term = vte_terminal_new();
    VteTerminal *terminal = VTE_TERMINAL(pane->term);
    gtk_widget_set_hexpand(pane->term, TRUE);
    gtk_widget_set_vexpand(pane->term, TRUE);
    vte_terminal_set_scrollback_lines(terminal, 10000);
    vte_terminal_set_mouse_autohide(terminal, TRUE);
    vte_terminal_set_audible_bell(terminal, FALSE);
    GdkRGBA paper = rgb(0xDFDBC3), ink = rgb(0x4D2F2D), teal = rgb(0x14A08F), palette[16];
    for (int i = 0; i < 16; i++) palette[i] = rgb(ANSI[i]);
    vte_terminal_set_colors(terminal, &ink, &paper, palette, 16);
    vte_terminal_set_color_cursor(terminal, &teal);
    apply_font(pane, app->font_points);
    g_signal_connect(terminal, "commit", G_CALLBACK(on_commit), pane);

    GtkEventController *focus = gtk_event_controller_focus_new();
    g_signal_connect(focus, "enter", G_CALLBACK(on_focus_enter), pane);
    g_signal_connect(focus, "leave", G_CALLBACK(on_focus_leave), pane);
    gtk_widget_add_controller(pane->term, focus);

    GtkEventController *keys = gtk_event_controller_key_new();
    gtk_event_controller_set_propagation_phase(keys, GTK_PHASE_CAPTURE);
    g_signal_connect(keys, "key-pressed", G_CALLBACK(on_pane_key), pane);
    gtk_widget_add_controller(pane->term, keys);

    GtkDropTarget *drop = gtk_drop_target_new(GDK_TYPE_FILE_LIST, GDK_ACTION_COPY);
    gtk_event_controller_set_propagation_phase(GTK_EVENT_CONTROLLER(drop), GTK_PHASE_CAPTURE);
    g_signal_connect(drop, "drop", G_CALLBACK(on_drop), pane);
    gtk_widget_add_controller(pane->term, GTK_EVENT_CONTROLLER(drop));

    gtk_box_append(GTK_BOX(pane->box), header);
    gtk_box_append(GTK_BOX(pane->box), pane->term);

    pane->tab = gtk_toggle_button_new();
    gtk_widget_set_focus_on_click(pane->tab, FALSE);
    GtkWidget *tab_row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 5);
    pane->tab_dot = gtk_label_new("\u25CF");
    gtk_widget_add_css_class(pane->tab_dot, "dojo-dot");
    gtk_widget_add_css_class(pane->tab_dot, "dot-starting");
    pane->tab_name = gtk_label_new("");
    gtk_box_append(GTK_BOX(tab_row), pane->tab_dot);
    gtk_box_append(GTK_BOX(tab_row), pane->tab_name);
    gtk_button_set_child(GTK_BUTTON(pane->tab), tab_row);
    g_signal_connect(pane->tab, "clicked", G_CALLBACK(on_pane_tab_clicked), pane);
    gtk_box_append(GTK_BOX(app->tabs), pane->tab);

    g_object_ref_sink(pane->box);
    g_ptr_array_add(app->panes, pane);
    reflow(app);
    return pane;
}

void dojo_pane_feed(DojoPane *pane, const char *bytes, size_t length) {
    if (pane->live) vte_terminal_feed(VTE_TERMINAL(pane->term), bytes, (gssize)length);
}

void dojo_pane_set_header(DojoPane *pane, const char *name, const char *detail, const char *state, int unseen) {
    if (!pane->live) return;
    gtk_label_set_text(GTK_LABEL(pane->name), name);
    gtk_label_set_text(GTK_LABEL(pane->detail), detail);
    gtk_label_set_text(GTK_LABEL(pane->tab_name), name);
    static const char *states[] = { "starting", "running", "idle", "prompt", "exited" };
    for (size_t i = 0; i < G_N_ELEMENTS(states); i++) {
        char *class = g_strconcat("dot-", states[i], NULL);
        if (g_strcmp0(states[i], state) == 0) {
            gtk_widget_add_css_class(pane->dot, class);
            gtk_widget_add_css_class(pane->tab_dot, class);
        } else {
            gtk_widget_remove_css_class(pane->dot, class);
            gtk_widget_remove_css_class(pane->tab_dot, class);
        }
        g_free(class);
    }
    if (unseen) gtk_widget_add_css_class(pane->tab, "unseen");
    else gtk_widget_remove_css_class(pane->tab, "unseen");
}

void dojo_pane_show_alone(DojoPane *pane) {
    if (pane->live) show_tab(pane->app, pane);
}

int dojo_pane_is_alone(DojoPane *pane) {
    return pane->live && pane->app->solo == pane;
}

int dojo_app_shows_one(DojoApp *app) {
    return app->solo != NULL;
}

int dojo_pane_has_keys(DojoPane *pane) {
    return pane->live && gtk_widget_has_focus(pane->term) && gtk_window_is_active(GTK_WINDOW(pane->app->window));
}

void dojo_pane_get_size(DojoPane *pane, int *columns, int *rows) {
    *columns = (int)vte_terminal_get_column_count(VTE_TERMINAL(pane->term));
    *rows = (int)vte_terminal_get_row_count(VTE_TERMINAL(pane->term));
}

void dojo_pane_focus(DojoPane *pane) {
    if (pane->live) gtk_widget_grab_focus(pane->term);
}

void dojo_pane_set_font_size(DojoPane *pane, double points) {
    if (pane->live) apply_font(pane, points);
}

void dojo_pane_remove(DojoPane *pane) {
    if (!pane->live) return;
    pane->live = FALSE;
    memset(&pane->cb, 0, sizeof pane->cb);
    DojoApp *app = pane->app;
    g_ptr_array_remove(app->panes, pane);
    if (gtk_widget_get_parent(pane->box) == app->grid) gtk_grid_remove(GTK_GRID(app->grid), pane->box);
    gtk_box_remove(GTK_BOX(app->tabs), pane->tab);
    // Its tab goes with it; the grid shows what is left.
    if (app->solo == pane) app->solo = NULL;
    reflow(app);
    // the last reference: the widgets go, and the struct with them
    g_object_unref(pane->box);
}

// MARK: the picker

typedef struct {
    DojoApp *app;
    GtkWidget *window;
    GtkWidget *kind;
    GtkWidget *host;
    GtkWidget *folder;
    GtkWidget *name;
    GtkWidget *unrestricted;
    GtkWidget *error;
} Picker;

static const char *KIND_TITLES[] = { "Claude", "Codex", "pi", "Antigravity", "Runner", NULL };
static const char *KIND_NAMES[] = { "claude", "codex", "pi", "agy", "runner" };

static void picker_open(GtkWidget *widget, gpointer data) {
    Picker *picker = data;
    guint chosen = gtk_drop_down_get_selected(GTK_DROP_DOWN(picker->kind));
    if (chosen >= G_N_ELEMENTS(KIND_NAMES)) return;
    DojoApp *app = picker->app;
    char *problem = app->cb.add ? app->cb.add(app->cb.ctx, KIND_NAMES[chosen],
                                              gtk_editable_get_text(GTK_EDITABLE(picker->host)),
                                              gtk_editable_get_text(GTK_EDITABLE(picker->folder)),
                                              gtk_editable_get_text(GTK_EDITABLE(picker->name)),
                                              gtk_check_button_get_active(GTK_CHECK_BUTTON(picker->unrestricted))) : NULL;
    if (problem) {
        gtk_label_set_text(GTK_LABEL(picker->error), problem);
        gtk_widget_set_visible(picker->error, TRUE);
        free(problem);
        return;
    }
    gtk_window_destroy(GTK_WINDOW(picker->window));
}

static void picker_cancel(GtkWidget *widget, gpointer data) {
    Picker *picker = data;
    gtk_window_destroy(GTK_WINDOW(picker->window));
}

static void folder_chosen(GObject *source, GAsyncResult *result, gpointer data) {
    GtkWidget *entry = data;
    GFile *folder = gtk_file_dialog_select_folder_finish(GTK_FILE_DIALOG(source), result, NULL);
    if (folder) {
        char *path = g_file_get_path(folder);
        if (path) gtk_editable_set_text(GTK_EDITABLE(entry), path);
        g_free(path);
        g_object_unref(folder);
    }
    g_object_unref(entry);
}

static void picker_choose_folder(GtkWidget *widget, gpointer data) {
    Picker *picker = data;
    GtkFileDialog *dialog = gtk_file_dialog_new();
    gtk_file_dialog_set_title(dialog, "Start folder");
    gtk_file_dialog_select_folder(dialog, GTK_WINDOW(picker->window), NULL, folder_chosen, g_object_ref(picker->folder));
    g_object_unref(dialog);
}

static gboolean picker_key(GtkEventControllerKey *controller, guint keyval, guint keycode, GdkModifierType state, gpointer data) {
    if (keyval != GDK_KEY_Escape) return FALSE;
    picker_cancel(NULL, data);
    return TRUE;
}

static GtkWidget *field_label(const char *text) {
    GtkWidget *label = gtk_label_new(text);
    gtk_label_set_xalign(GTK_LABEL(label), 1);
    return label;
}

static GtkWidget *field_entry(const char *placeholder) {
    GtkWidget *entry = gtk_entry_new();
    gtk_entry_set_placeholder_text(GTK_ENTRY(entry), placeholder);
    gtk_entry_set_activates_default(GTK_ENTRY(entry), TRUE);
    gtk_widget_set_hexpand(entry, TRUE);
    return entry;
}

void dojo_app_open_picker(DojoApp *app) {
    Picker *picker = g_new0(Picker, 1);
    picker->app = app;
    picker->window = gtk_window_new();
    gtk_window_set_title(GTK_WINDOW(picker->window), "Add a pane");
    gtk_window_set_transient_for(GTK_WINDOW(picker->window), GTK_WINDOW(app->window));
    gtk_window_set_modal(GTK_WINDOW(picker->window), TRUE);
    gtk_window_set_default_size(GTK_WINDOW(picker->window), 460, -1);
    gtk_window_set_resizable(GTK_WINDOW(picker->window), FALSE);
    g_object_set_data_full(G_OBJECT(picker->window), "dojo-picker", picker, g_free);

    GtkWidget *grid = gtk_grid_new();
    gtk_grid_set_row_spacing(GTK_GRID(grid), 8);
    gtk_grid_set_column_spacing(GTK_GRID(grid), 10);
    gtk_widget_set_margin_top(grid, 16);
    gtk_widget_set_margin_bottom(grid, 16);
    gtk_widget_set_margin_start(grid, 16);
    gtk_widget_set_margin_end(grid, 16);

    picker->kind = gtk_drop_down_new_from_strings(KIND_TITLES);
    picker->host = field_entry("this machine, or an ssh host such as user@box");
    picker->folder = field_entry("the home folder");
    picker->name = field_entry("named for you, such as claude-1");
    picker->unrestricted = gtk_check_button_new_with_label("Skip permission prompts");
    picker->error = gtk_label_new("");
    gtk_widget_add_css_class(picker->error, "dojo-error");
    gtk_label_set_wrap(GTK_LABEL(picker->error), TRUE);
    gtk_label_set_xalign(GTK_LABEL(picker->error), 0);
    gtk_widget_set_visible(picker->error, FALSE);

    GtkWidget *choose = gtk_button_new_with_label("Choose");
    g_signal_connect(choose, "clicked", G_CALLBACK(picker_choose_folder), picker);
    GtkWidget *folder_row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
    gtk_box_append(GTK_BOX(folder_row), picker->folder);
    gtk_box_append(GTK_BOX(folder_row), choose);

    GtkWidget *cancel = gtk_button_new_with_label("Cancel");
    GtkWidget *open = gtk_button_new_with_label("Open");
    gtk_widget_add_css_class(open, "suggested-action");
    g_signal_connect(cancel, "clicked", G_CALLBACK(picker_cancel), picker);
    g_signal_connect(open, "clicked", G_CALLBACK(picker_open), picker);
    GtkWidget *buttons = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    gtk_widget_set_halign(buttons, GTK_ALIGN_END);
    gtk_box_append(GTK_BOX(buttons), cancel);
    gtk_box_append(GTK_BOX(buttons), open);

    int row = 0;
    gtk_grid_attach(GTK_GRID(grid), field_label("Agent"), 0, row, 1, 1);
    gtk_grid_attach(GTK_GRID(grid), picker->kind, 1, row++, 1, 1);
    gtk_grid_attach(GTK_GRID(grid), field_label("Host"), 0, row, 1, 1);
    gtk_grid_attach(GTK_GRID(grid), picker->host, 1, row++, 1, 1);
    gtk_grid_attach(GTK_GRID(grid), field_label("Folder"), 0, row, 1, 1);
    gtk_grid_attach(GTK_GRID(grid), folder_row, 1, row++, 1, 1);
    gtk_grid_attach(GTK_GRID(grid), field_label("Name"), 0, row, 1, 1);
    gtk_grid_attach(GTK_GRID(grid), picker->name, 1, row++, 1, 1);
    gtk_grid_attach(GTK_GRID(grid), picker->unrestricted, 1, row++, 1, 1);
    gtk_grid_attach(GTK_GRID(grid), picker->error, 0, row++, 2, 1);
    gtk_grid_attach(GTK_GRID(grid), buttons, 0, row++, 2, 1);

    GtkEventController *keys = gtk_event_controller_key_new();
    g_signal_connect(keys, "key-pressed", G_CALLBACK(picker_key), picker);
    gtk_widget_add_controller(picker->window, keys);

    gtk_window_set_child(GTK_WINDOW(picker->window), grid);
    gtk_window_set_default_widget(GTK_WINDOW(picker->window), open);
    gtk_window_present(GTK_WINDOW(picker->window));
}

// MARK: the window

static void on_add_clicked(GtkButton *button, gpointer data) {
    dojo_app_open_picker(data);
}

static void on_reopen_clicked(GtkButton *button, gpointer data) {
    DojoApp *app = data;
    if (app->cb.saved) app->cb.saved(app->cb.ctx, 1);
}

static void on_dismiss_clicked(GtkButton *button, gpointer data) {
    DojoApp *app = data;
    if (app->cb.saved) app->cb.saved(app->cb.ctx, 0);
}

static gboolean on_close_request(GtkWindow *window, gpointer data) {
    DojoApp *app = data;
    if (app->cb.closing && !app->cb.closing(app->cb.ctx)) return TRUE;
    if (app->size_timer) { g_source_remove(app->size_timer); app->size_timer = 0; }
    return FALSE;
}

// Ctrl-Shift-T adds a pane, as it adds a tab in a terminal. Alt-1 is All and Alt-2 to Alt-9 the first
// eight panes; Ctrl-PageDown and Ctrl-PageUp step through the tabs.
static gboolean on_window_key(GtkEventControllerKey *controller, guint keyval, guint keycode, GdkModifierType state, gpointer data) {
    DojoApp *app = data;
    GdkModifierType held = state & (GDK_CONTROL_MASK | GDK_SHIFT_MASK | GDK_ALT_MASK | GDK_SUPER_MASK);
    if (held == (GDK_CONTROL_MASK | GDK_SHIFT_MASK) && (keyval == GDK_KEY_T || keyval == GDK_KEY_t)) {
        dojo_app_open_picker(app);
        return TRUE;
    }
    if (held == GDK_ALT_MASK && keyval >= GDK_KEY_1 && keyval <= GDK_KEY_9 && app->panes->len >= 2) {
        guint place = keyval - GDK_KEY_1;
        if (place == 0) show_tab(app, NULL);
        else if (place - 1 < app->panes->len) show_tab(app, g_ptr_array_index(app->panes, place - 1));
        return TRUE;
    }
    if (held == GDK_CONTROL_MASK && (keyval == GDK_KEY_Page_Down || keyval == GDK_KEY_Page_Up) && app->panes->len >= 2) {
        step_tab(app, keyval == GDK_KEY_Page_Down ? 1 : -1);
        return TRUE;
    }
    return FALSE;
}

static void on_active_changed(GObject *window, GParamSpec *spec, gpointer data) {
    DojoApp *app = data;
    if (gtk_window_is_active(GTK_WINDOW(window)) && app->cb.active) app->cb.active(app->cb.ctx);
}

// A click on a notification: the window in front, and the pane it was for.
static void on_open_pane(GSimpleAction *action, GVariant *parameter, gpointer data) {
    DojoApp *app = data;
    if (!app->window) return;
    gtk_window_present(GTK_WINDOW(app->window));
    if (parameter && app->cb.open_pane) app->cb.open_pane(app->cb.ctx, g_variant_get_string(parameter, NULL));
}

static void on_activate(GtkApplication *gtk, gpointer data) {
    DojoApp *app = data;
    if (app->window) {
        gtk_window_present(GTK_WINDOW(app->window));
        return;
    }
    GtkCssProvider *style = gtk_css_provider_new();
    gtk_css_provider_load_from_string(style, STYLE);
    gtk_style_context_add_provider_for_display(gdk_display_get_default(), GTK_STYLE_PROVIDER(style),
                                               GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    g_object_unref(style);

    app->window = gtk_application_window_new(gtk);
    gtk_widget_add_css_class(app->window, "dojo");
    gtk_window_set_title(GTK_WINDOW(app->window), "Xyntetik Dojo");
    gtk_window_set_default_size(GTK_WINDOW(app->window), 1500, 950);

    GtkWidget *bar = gtk_header_bar_new();
    GtkWidget *add = gtk_button_new_from_icon_name("list-add-symbolic");
    gtk_widget_set_tooltip_text(add, "Add a pane (Ctrl+Shift+T)");
    g_signal_connect(add, "clicked", G_CALLBACK(on_add_clicked), app);
    gtk_header_bar_pack_start(GTK_HEADER_BAR(bar), add);
    gtk_window_set_titlebar(GTK_WINDOW(app->window), bar);

    GtkWidget *column = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);

    app->problem = gtk_label_new("");
    gtk_widget_add_css_class(app->problem, "dojo-bar");
    gtk_label_set_wrap(GTK_LABEL(app->problem), TRUE);
    gtk_label_set_xalign(GTK_LABEL(app->problem), 0);
    gtk_label_set_selectable(GTK_LABEL(app->problem), TRUE);
    gtk_widget_set_visible(app->problem, FALSE);

    app->saved_bar = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    gtk_widget_add_css_class(app->saved_bar, "dojo-saved");
    app->saved_label = gtk_label_new("");
    gtk_label_set_xalign(GTK_LABEL(app->saved_label), 0);
    gtk_label_set_ellipsize(GTK_LABEL(app->saved_label), PANGO_ELLIPSIZE_END);
    gtk_widget_set_hexpand(app->saved_label, TRUE);
    GtkWidget *reopen = gtk_button_new_with_label("Reopen");
    GtkWidget *dismiss = gtk_button_new_with_label("Dismiss");
    g_signal_connect(reopen, "clicked", G_CALLBACK(on_reopen_clicked), app);
    g_signal_connect(dismiss, "clicked", G_CALLBACK(on_dismiss_clicked), app);
    gtk_box_append(GTK_BOX(app->saved_bar), app->saved_label);
    gtk_box_append(GTK_BOX(app->saved_bar), reopen);
    gtk_box_append(GTK_BOX(app->saved_bar), dismiss);
    gtk_widget_set_visible(app->saved_bar, FALSE);

    app->tabs = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4);
    gtk_widget_add_css_class(app->tabs, "dojo-tabs");
    app->all_tab = gtk_toggle_button_new_with_label("All");
    gtk_widget_set_focus_on_click(app->all_tab, FALSE);
    g_signal_connect(app->all_tab, "clicked", G_CALLBACK(on_all_tab_clicked), app);
    gtk_box_append(GTK_BOX(app->tabs), app->all_tab);
    gtk_widget_set_visible(app->tabs, FALSE);

    app->grid = gtk_grid_new();
    gtk_grid_set_row_spacing(GTK_GRID(app->grid), 6);
    gtk_grid_set_column_spacing(GTK_GRID(app->grid), 6);
    gtk_grid_set_row_homogeneous(GTK_GRID(app->grid), TRUE);
    gtk_grid_set_column_homogeneous(GTK_GRID(app->grid), TRUE);
    gtk_widget_set_margin_top(app->grid, 6);
    gtk_widget_set_margin_bottom(app->grid, 6);
    gtk_widget_set_margin_start(app->grid, 6);
    gtk_widget_set_margin_end(app->grid, 6);

    GtkWidget *empty = gtk_label_new("Press + to add a pane.");
    gtk_widget_add_css_class(empty, "dojo-empty");

    app->stack = gtk_stack_new();
    gtk_widget_set_vexpand(app->stack, TRUE);
    gtk_stack_add_named(GTK_STACK(app->stack), empty, "empty");
    gtk_stack_add_named(GTK_STACK(app->stack), app->grid, "grid");

    gtk_box_append(GTK_BOX(column), app->problem);
    gtk_box_append(GTK_BOX(column), app->saved_bar);
    gtk_box_append(GTK_BOX(column), app->tabs);
    gtk_box_append(GTK_BOX(column), app->stack);
    gtk_window_set_child(GTK_WINDOW(app->window), column);

    GtkEventController *keys = gtk_event_controller_key_new();
    gtk_event_controller_set_propagation_phase(keys, GTK_PHASE_CAPTURE);
    g_signal_connect(keys, "key-pressed", G_CALLBACK(on_window_key), app);
    gtk_widget_add_controller(app->window, keys);

    g_signal_connect(app->window, "close-request", G_CALLBACK(on_close_request), app);
    g_signal_connect(app->window, "notify::is-active", G_CALLBACK(on_active_changed), app);
    app->size_timer = g_timeout_add(100, watch_sizes, app);
    gtk_window_present(GTK_WINDOW(app->window));
    if (app->cb.activate) app->cb.activate(app->cb.ctx, app);
}

int dojo_app_run(const char *application_id, int unique, DojoAppCallbacks callbacks) {
    DojoApp *app = g_new0(DojoApp, 1);
    app->cb = callbacks;
    app->panes = g_ptr_array_new();
    app->font_points = 10.5;
    // Unique, the app is one a machine, and a notification's click finds it. A launch proof is not, so
    // that it runs beside a Dojo that is open.
    app->gtk = gtk_application_new(application_id, unique ? G_APPLICATION_DEFAULT_FLAGS : G_APPLICATION_NON_UNIQUE);
    g_signal_connect(app->gtk, "activate", G_CALLBACK(on_activate), app);
    GSimpleAction *open = g_simple_action_new("open-pane", G_VARIANT_TYPE_STRING);
    g_signal_connect(open, "activate", G_CALLBACK(on_open_pane), app);
    g_action_map_add_action(G_ACTION_MAP(app->gtk), G_ACTION(open));
    g_object_unref(open);
    int status = g_application_run(G_APPLICATION(app->gtk), 0, NULL);
    g_object_unref(app->gtk);
    return status;
}

void dojo_app_quit(DojoApp *app) {
    if (app->size_timer) { g_source_remove(app->size_timer); app->size_timer = 0; }
    if (app->window) gtk_window_destroy(GTK_WINDOW(app->window));
}

void dojo_app_set_problem(DojoApp *app, const char *text) {
    gtk_label_set_text(GTK_LABEL(app->problem), text);
    gtk_widget_set_visible(app->problem, text && *text);
}

void dojo_app_set_saved(DojoApp *app, const char *text) {
    gtk_label_set_text(GTK_LABEL(app->saved_label), text);
    gtk_widget_set_visible(app->saved_bar, text && *text);
}

int dojo_app_is_active(DojoApp *app) {
    return app->window && gtk_window_is_active(GTK_WINDOW(app->window)) && gtk_widget_get_mapped(app->window);
}

void dojo_app_notify(DojoApp *app, const char *pane, const char *body) {
    GNotification *notification = g_notification_new(pane);
    g_notification_set_body(notification, body);
    g_notification_set_default_action_and_target_value(notification, "app.open-pane", g_variant_new_string(pane));
    g_application_send_notification(G_APPLICATION(app->gtk), NULL, notification);
    g_object_unref(notification);
}

int dojo_app_screenshot(DojoApp *app, const char *png_path) {
    int width = gtk_widget_get_width(app->window), height = gtk_widget_get_height(app->window);
    GskRenderer *renderer = gtk_native_get_renderer(GTK_NATIVE(app->window));
    if (!renderer || width <= 0 || height <= 0) return 0;
    GdkPaintable *paintable = gtk_widget_paintable_new(app->window);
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

// MARK: libdispatch's main queue on GLib's loop

// libdispatch's own hooks for a foreign run loop, the ones CoreFoundation uses: a descriptor that is
// readable when the main queue has work, and the call that does that work.
extern int _dispatch_get_main_queue_handle_4CF(void);
extern void _dispatch_main_queue_callback_4CF(void *message);

static gboolean drain_main_queue(gint fd, GIOCondition condition, gpointer data) {
    uint64_t count;
    ssize_t got = read(fd, &count, sizeof count);
    (void)got;
    _dispatch_main_queue_callback_4CF(NULL);
    return G_SOURCE_CONTINUE;
}

void dojo_dispatch_attach(void) {
    static gboolean attached = FALSE;
    if (attached) return;
    attached = TRUE;
    g_unix_fd_add(_dispatch_get_main_queue_handle_4CF(), G_IO_IN, drain_main_queue, NULL);
}
