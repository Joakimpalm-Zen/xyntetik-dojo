// The Linux window, in GTK 4 with a VTE terminal in each pane. Swift drives it through these calls and
// hears back through the callbacks; nothing here knows the bus.
#ifndef DOJO_UI_H
#define DOJO_UI_H

#include <stddef.h>

typedef struct DojoApp DojoApp;
typedef struct DojoPane DojoPane;

typedef struct {
    void *ctx;
    // The window is up.
    void (*activate)(void *ctx, DojoApp *app);
    // The picker's Open: kind is a harness's raw name. Returns NULL when the pane opened, or a message
    // (malloc'd, freed here) that the picker shows.
    char *(*add)(void *ctx, const char *kind, const char *host, const char *folder, const char *name, int unrestricted);
    // The saved-panes bar: reopen (1) or dismiss (0).
    void (*saved)(void *ctx, int reopen);
    // The window is closing: 1 lets it.
    int (*closing)(void *ctx);
    // The window came to the front.
    void (*active)(void *ctx);
    // A click on a notification for the pane of that name.
    void (*open_pane)(void *ctx, const char *name);
} DojoAppCallbacks;

typedef struct {
    void *ctx;
    // Bytes for the pane's program: the owner's keys and the terminal's own answers.
    void (*input)(void *ctx, const char *bytes, size_t length);
    void (*resized)(void *ctx, int columns, int rows);
    void (*close)(void *ctx);
    void (*focused)(void *ctx);
    // Files dropped on the pane: their paths, one per line.
    void (*dropped)(void *ctx, const char *paths);
} DojoPaneCallbacks;

// Runs the application until its window closes. Returns its exit status. A unique application is one a
// machine: starting it again brings the window that is open to the front.
int dojo_app_run(const char *application_id, int unique, DojoAppCallbacks callbacks);
void dojo_app_quit(DojoApp *app);
// A line under the title bar for what the owner should see; empty hides it.
void dojo_app_set_problem(DojoApp *app, const char *text);
// The bar that offers the panes of the last run; empty hides it.
void dojo_app_set_saved(DojoApp *app, const char *text);
void dojo_app_open_picker(DojoApp *app);
// Whether the window is the one in front, with the keys.
int dojo_app_is_active(DojoApp *app);
// A desktop notification named for a pane; a click on it comes back as `open_pane`.
void dojo_app_notify(DojoApp *app, const char *pane, const char *body);
// Writes a picture of the window. Returns 1 when it was written.
int dojo_app_screenshot(DojoApp *app, const char *png_path);

// A pane in the grid: a header and a terminal. `kind` is the harness's raw name.
DojoPane *dojo_pane_new(DojoApp *app, const char *kind, DojoPaneCallbacks callbacks);
// Bytes from the program, to the screen.
void dojo_pane_feed(DojoPane *pane, const char *bytes, size_t length);
// The header and the tab: the name, the line beside it, the state's raw name, which picks the dot's colour,
// and whether the pane has something the owner has not seen, which marks its tab.
void dojo_pane_set_header(DojoPane *pane, const char *name, const char *detail, const char *state, int unseen);
// The pane's tab: it fills the window, alone.
void dojo_pane_show_alone(DojoPane *pane);
// Whether the pane's tab is the one showing; and whether any pane's is, rather than the grid of all.
int dojo_pane_is_alone(DojoPane *pane);
int dojo_app_shows_one(DojoApp *app);
// Whether the pane has the keys, in the window in front.
int dojo_pane_has_keys(DojoPane *pane);
void dojo_pane_get_size(DojoPane *pane, int *columns, int *rows);
void dojo_pane_focus(DojoPane *pane);
void dojo_pane_set_font_size(DojoPane *pane, double points);
// Takes the pane out of the grid and frees it.
void dojo_pane_remove(DojoPane *pane);

// Lets GLib's loop run what is put on libdispatch's main queue, which Swift's main actor is.
void dojo_dispatch_attach(void);

#endif
