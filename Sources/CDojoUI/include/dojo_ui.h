// The Linux window, in GTK 4 with a VTE terminal in each pane. Swift drives it through these calls and
// hears back through the callbacks; nothing here knows the bus.
#ifndef DOJO_UI_H
#define DOJO_UI_H

#include <stddef.h>

typedef struct DojoApp DojoApp;
typedef struct DojoPane DojoPane;

// What the picker shows for the agent chosen and the host typed. Every string is malloc'd by the one who
// fills it and freed by the picker; NULL reads as empty. Lists have one entry a line.
typedef struct {
    // What the tickbox does, in plain words, for this agent.
    char *note;
    // 0: this agent has no prompts to skip, so the box is ticked and cannot be changed.
    int can_ask;
    // The tick this agent was last opened with.
    int ticked;
    // Hosts and start folders used before, latest first.
    char *recent_hosts;
    char *recent_folders;
    // For Pi and Deshi: one line on which Runner the pane will use. Empty for the other agents.
    char *runner_line;
    char *name_hint;
} DojoPickerInfo;

typedef struct {
    void *ctx;
    // 0 follows the desktop, 1 is light and 2 is dark.
    int appearance;
    void (*palette_changed)(void *ctx);
    void (*appearance_changed)(void *ctx, int choice);
    // The window is up.
    void (*activate)(void *ctx, DojoApp *app);
    // The picker's Open: kind is a harness's raw name. Returns NULL when the pane opened, or a message
    // (malloc'd, freed here) that the picker shows.
    char *(*add)(void *ctx, const char *kind, const char *host, const char *folder, const char *name, int unrestricted, int unattended);
    // The saved-panes bar: reopen (1) or dismiss (0).
    void (*saved)(void *ctx, int reopen);
    // The window is asked to close, before anything else is asked or ended: 0 keeps it open, and the app
    // has said why.
    int (*may_close)(void *ctx);
    // The window is closing: 1 lets it.
    int (*closing)(void *ctx);
    // The window came to the front.
    void (*active)(void *ctx);
    // A click on a notification for the pane of that name.
    void (*open_pane)(void *ctx, const char *name);
    // The picker asks what to show. `opening` is 1 as it opens: the time to ask Runner what it serves, and
    // to call dojo_app_refresh_picker once that is known.
    void (*picker)(void *ctx, const char *kind, const char *host, int opening, DojoPickerInfo *info);
    // The text size keys: 1 bigger, -1 smaller, 0 the default size.
    void (*zoom)(void *ctx, int step);
    // The plan's tab came to show: the time to give the plan the keys.
    void (*plan_shown)(void *ctx);
    // The Runner tab came to show, or its Refresh was pressed: the time to look, and to give the rows with
    // dojo_app_runner_clear and dojo_app_runner_line once the answer is known. Nothing asks without this.
    void (*runner_hidden)(void *ctx);
    void (*runner_asked)(void *ctx);
    void (*runner_manage)(void *ctx, int group, int action);
    // The card at the top of the Runner tab: a choice in one of its lists (`key` "model" or "context", the
    // option's id), or a press on one of its buttons (by its id). Called once the list has closed.
    void (*runner_choice)(void *ctx, const char *key, const char *id);
    void (*runner_card_action)(void *ctx, const char *id);
    void (*runner_status_open)(void *ctx);
    void (*runner_status_action)(void *ctx);
    void (*shown_changed)(void *ctx);
    void (*window_visible)(void *ctx, int visible);
    // How many sessions are still running, for the question before the window closes.
    int (*live)(void *ctx);
    // D77: the screen's state changed, as the session bus says it: mutter's PowerSaveMode (-1 unsupported,
    // 0 on, 1 standby, 2 suspend, 3 off) and whether the screen shield is up. Called as each is first known,
    // then on each change; dojo_app_set_painting is the answer.
    void (*screen)(void *ctx, int power_save_mode, int shielded);
} DojoAppCallbacks;

// What the menu on a pane's name offers. Strings are malloc'd by the one who fills it and freed by the
// window; lists have one name a line.
typedef struct {
    // A coding agent, which the coordinator's roles apply to.
    int agent;
    // The pane's role: the coordinator, or a worker (another pane is the coordinator), or neither.
    int coordinator;
    int worker;
    // Every other pane, and those of them this worker may read.
    char *others;
    char *reads;
} DojoPaneMenu;

typedef struct {
    void *ctx;
    // Bytes for the pane's program: the owner's keys and the terminal's own answers.
    void (*input)(void *ctx, const char *bytes, size_t length);
    // D80: Ctrl-Enter, the owner's send-now key.
    void (*send_now)(void *ctx);
    void (*resized)(void *ctx, int columns, int rows);
    void (*close)(void *ctx);
    void (*focused)(void *ctx);
    // Files dropped on the pane: their paths, one per line.
    void (*dropped)(void *ctx, const char *paths);
    // The owner typed a new name in the header. Returns NULL when the pane has it now, or a message
    // (malloc'd, freed here) that the header shows.
    char *(*rename)(void *ctx, const char *name);
    // Another pane's header was dropped on this pane: the two swap places. `other` is that pane's ctx.
    void (*swap_with)(void *ctx, void *other);
    // The menu on the name asks what to offer, and its choices: this pane is the coordinator from now on
    // (1) or no pane is (0); this worker may read `other` (1) or no longer (0).
    void (*menu)(void *ctx, DojoPaneMenu *menu);
    void (*coordinator)(void *ctx, int make);
    void (*set_read)(void *ctx, const char *other, int allowed);
    // Reopen a disconnected remote agent and resume its session.
    void (*reopen)(void *ctx);
    void (*studio)(void *ctx, int action, const char *text);
    void (*issue)(void *ctx);
    // Deshi activity. A negative value closes the review, zero requests a list, one adds diffs.
    void (*activity)(void *ctx, int diffs);
    // A click for the displayed request only. 1 once, 0 deny, -1 use terminal.
    void (*decide)(void *ctx, const char *key, int button);
} DojoPaneCallbacks;

// Runs the application until its window closes. Returns its exit status. A unique application is one a
// machine: starting it again brings the window that is open to the front. The window opens at `width` by
// `height`, or at its usual size for 0, and maximized if asked.
int dojo_app_run(const char *application_id, int unique, int width, int height, int maximized, DojoAppCallbacks callbacks);
// The window's size as it is now, for the next start; a maximized window gives the size it had before.
void dojo_app_get_size(DojoApp *app, int *width, int *height, int *maximized);
// Keeps the machine from going to sleep by itself while agents run (1), or lets it again (0).
void dojo_app_hold_awake(DojoApp *app, int hold, const char *reason);
void dojo_app_quit(DojoApp *app);
// The app's window, a GtkWindow, for what opens a dialog of its own over it. Untyped, as the widgets
// below are: this header names no GTK type, and the plan's package reaches GTK by a way of its own.
void *dojo_app_window(DojoApp *app);
// The plan: Bocka's part of the window, on a tab of its own before All. `bar` is its controls and
// `content` everything else, two GtkWidgets made by Bocka's package, and `mark` Bocka's mark for the tab (or
// NULL); they are the window's from here on.
void dojo_app_set_plan(DojoApp *app, void *bar, void *content, void *mark);
// Shows the plan's tab, and whether it is the one that shows.
void dojo_app_show_plan(DojoApp *app);
int dojo_app_shows_plan(DojoApp *app);
// The Runner control plane: a tab of its own between the plan's and All, which only shows rows of text and
// has one button, Refresh. Without this call the window has no such tab.
void dojo_app_set_runner(DojoApp *app);
void dojo_app_runner_badge(DojoApp *app, const char *label, int tone, const char *detail);
const char *dojo_app_test_runner_badge(DojoApp *app);
void dojo_app_show_runner(DojoApp *app);
int dojo_app_shows_runner(DojoApp *app);
// The tab's rows: none, then one after the other. `warns` is for a row the owner should not miss.
void dojo_app_runner_clear(DojoApp *app);
void dojo_app_runner_meter(DojoApp *app, double runner, double other);
void dojo_app_runner_field(DojoApp *app, const char *key, const char *label, const char *value, int file, int enabled);
const char *dojo_app_runner_value(DojoApp *app, const char *key);
void dojo_app_runner_action(DojoApp *app, const char *title, int group, int action);
void dojo_app_runner_comparison(DojoApp *app, const char *label, const char *requested, const char *loaded, int heading);
void dojo_app_runner_line(DojoApp *app, const char *text, int warns);
// The card above the rows, in two parts that are drawn again apart, so that a reading does not close a list
// that is open: 0 the memory, 1 the models, the context, Runner's fit and the buttons. Begin empties the part
// and has the calls after it add to it. All text is plain: no markup is read.
void dojo_app_runner_card_begin(DojoApp *app, int part);
// tone: 0 plain, 1 muted, 2 a warning, 3 a heading.
void dojo_app_runner_search(DojoApp *app, const char *query);
void dojo_app_runner_selection(DojoApp *app, const char *text);
void dojo_app_runner_card_line(DojoApp *app, const char *text, int tone);
// One memory pool: fractions of its total. runner < 0 is a share not known; estimate < 0 is none; drawn 0 is a
// pool with no numbers, an empty track.
void dojo_app_runner_card_bar(DojoApp *app, double runner, double other, double estimate, int estimate_fits, int drawn);
void dojo_app_runner_card_choice(DojoApp *app, const char *key, const char *label, const char *const *ids,
                                 const char *const *titles, int count, int selected);
void dojo_app_runner_card_action(DojoApp *app, const char *id, const char *title, int enabled);
// The Studio layout's pieces. Containers: kind 0 a card, 1 a row of equal columns, 2 a column, 3 a row,
// 4 paired controls in the setup card; pop
// goes back to the one before. Line tones as above, and 4 good, 5 a caption, 6 a title, 7 small.
void dojo_app_runner_transfers(DojoApp *app, int create);
void dojo_app_runner_transfer(DojoApp *app, const char *title, const char *detail, double fraction);
void dojo_app_runner_folder(DojoApp *app, const char *id, const char *title, const char *path);
void dojo_app_runner_card_push(DojoApp *app, int kind);
void dojo_app_runner_diagnostics(DojoApp *app, const char *text, int create);
double dojo_app_runner_catalog_offset(DojoApp *app);
void dojo_app_runner_catalog(DojoApp *app, double offset, int rows);
void dojo_app_runner_card_pop(DojoApp *app);
// A part that opens and closes, with a title: what is added next goes into it, until pop. It stays open or closed
// as the owner left it when the card is drawn again.
void dojo_app_runner_card_disclosure(DojoApp *app, const char *title);
// A heading with words at its right, such as a pool's size or a hint.
void dojo_app_runner_card_heading(DojoApp *app, const char *text, const char *aside, int tone, int aside_tone);
// A title with a state beside it: mood 0 plain or good, 1 muted, 2 a warning.
void dojo_app_runner_card_title(DojoApp *app, const char *title, const char *state, int mood, const char *detail);
// A large figure and its unit, such as "41.4" "GiB free".
void dojo_app_runner_card_figure(DojoApp *app, const char *figure, const char *unit);
// A meter: `count` segments of the total from the left (part 0 Runner, 1 other, 2 used), and Runner's estimate for
// the choice from where they end (-1 none; fits 0 draws it as a warning). drawn 0: a pool with no numbers.
void dojo_app_runner_card_meter(DojoApp *app, const int *parts, const double *fractions, int count, double estimate, int fits, int drawn);
// Under a meter: one item of its legend, part 0 Runner, 1 other, 2 used. Items in a row share one line.
void dojo_app_runner_card_legend(DojoApp *app, int part, const char *text);
// One tile of a row of tiles: a title and a figure.
void dojo_app_runner_card_tile(DojoApp *app, const char *title, const char *figure);
// One local model, as a row that chooses it when pressed. mood 2 says its detail as a warning.
void dojo_app_runner_card_model(DojoApp *app, const char *id, const char *title, const char *detail, const char *size,
                                int selected, int mood);
// The rows below the card are the advanced controls, in a part that opens and closes.
void dojo_app_runner_advanced(DojoApp *app, int open);
int dojo_app_runner_advanced_open(DojoApp *app);
// For a check that drives the real window with clicks and keys (DOJO_SMOKE_DRIVEN). The middle of one
// of the window's own things, in the coordinates of the window's surface, which are the screen's in
// an X server with no window manager: "planTab", "runnerTab", "runnerRefresh", "allTab", "pane" (the first pane's terminal) or
// "close" (the window's close button). Returns 0 when it is not on the screen.
int dojo_app_is_dark(DojoApp *app);
int dojo_app_test_place(DojoApp *app, const char *what, double *x, double *y);
// How many of the app's windows are up: more than one while a question is asked.
int dojo_app_test_windows(void);
// D77: the window's content shows and paints (1), or is hidden so that the window commits no frames (0).
// The panes' programs and terminals run on; a hidden pane keeps its size.
void dojo_app_set_painting(DojoApp *app, int paints);
// The frames the window has rendered since it opened (its popovers' too), for the launch proof.
unsigned long dojo_app_frames(DojoApp *app);
// A line under the title bar for what the owner should see; empty hides it.
// The horizontally scrollable row of live budgets. Labels are plain text.
void dojo_usage_clear(DojoApp *app);
void dojo_usage_pane(DojoApp *app, const char *name, const char *summary);
void dojo_usage_field(DojoApp *app, const char *window, const char *amount, double fraction, int warn);

// The single local Runner status row along the bottom of the window.
void dojo_runner_status_clear(DojoApp *app);
void dojo_runner_status_trend(DojoApp *app, const double *values, const int *new_loads, int count);
void dojo_runner_status_set(DojoApp *app,
                            const char *scope,
                            const char *condition,
                            int tone,
                            const char *condition_detail,
                            const char *memory_label,
                            double memory_runner,
                            double memory_other,
                            const char *memory_figure,
                            const char *memory_detail,
                            int memory_stale,
                            const char *decode_rate,
                            const char *decode_detail,
                            int decode_stale,
                            const char *reuse_text,
                            const char *reuse_detail,
                            int reuse_stale,
                            const char *slots_text,
                            const char *slots_detail,
                            int slots_stale,
                            const char *action_title,
                            const char *action_detail,
                            int action_busy,
                            const char *summary);
int dojo_app_runner_status_step(DojoApp *app);

void dojo_app_set_problem(DojoApp *app, const char *text);
// The bar that offers the panes of the last run; empty hides it.
void dojo_app_set_saved(DojoApp *app, const char *text);
void dojo_app_open_picker(DojoApp *app);
// The picker, if it is open, asks again what to show.
void dojo_app_refresh_picker(DojoApp *app);
void dojo_app_close_picker(DojoApp *app);
// Writes a picture of the picker while it is open. Returns 1 when it was written.
int dojo_app_screenshot_picker(DojoApp *app, const char *png_path);
// For the launch proof: types `host` into the open picker's host field and gives the size the picker then
// asks for. Returns 1 when the picker is open.
int dojo_app_picker_size_with_host(DojoApp *app, const char *host, int *width, int *height);
// Whether the window is the one in front, with the keys.
int dojo_app_is_active(DojoApp *app);
// A desktop notification named for a pane; a click on it comes back as `open_pane`. A pane has one at a
// time: the next one for it takes the place of the last.
void dojo_app_notify(DojoApp *app, const char *pane, const char *body);
// The pane's notification taken off the desktop, so the dock no longer counts it.
void dojo_app_withdraw(DojoApp *app, const char *pane);
// Text for the clipboard, as a program in a pane asks with OSC 52.
void dojo_app_set_clipboard(DojoApp *app, const char *text);
// Writes a picture of the window. Returns 1 when it was written.
int dojo_app_screenshot(DojoApp *app, const char *png_path);

// A pane: a header and a terminal, in the grid. `kind` is the harness's raw name; "runner" is not in the
// grid and has no tab: it is a strip along the bottom of the window, one line with its log above it.
DojoPane *dojo_pane_new(DojoApp *app, const char *kind, int local, DojoPaneCallbacks callbacks);
// Bytes from the program, to the screen.
void dojo_studio_status(DojoPane *pane, const char *note, int locked, int clear, int reveal);
void dojo_studio_activity(DojoPane *pane, const char *title, const char *details, int replacing);
void dojo_studio_entry(DojoPane *pane, int kind, const char *text);
void dojo_pane_feed(DojoPane *pane, const char *bytes, size_t length);
// The header and the tab: the name; the words beside it and the note before the state, both as Pango
// markup; the state's raw name, which picks the dot's colour; the word shown for the state; and whether
// the pane has something the owner has not seen, which marks its tab.
void dojo_pane_link(DojoPane *pane, const char *id);
void dojo_pane_request(DojoPane *pane, const char *key, const char *title, const char *workspace, const char *preview);
void dojo_pane_activity(DojoPane *pane, const char *summary, const char *changes, int available);
void dojo_pane_set_header(DojoPane *pane, const char *name, const char *words_markup, const char *note_markup,
                          const char *state, const char *state_word, int unseen, int can_reopen);
// What the pane says it is working on (D15), in a capsule beside its name and, shorter, on its tab; empty
// for none. `idle` is how long a labelled pane has been idle, said in coral, or empty; `tip` is what the
// pointer shows.
void dojo_pane_set_label(DojoPane *pane, const char *label, const char *tab_label, const char *idle, const char *tip);
// A Runner strip's line: the phase word, state and status.
void dojo_pane_set_strip(DojoPane *pane, const char *phase, const char *state, const char *status);
// A Runner strip's log, open above its line or closed.
void dojo_pane_set_log_open(DojoPane *pane, int open);
// The two panes swap places in the grid, and their tabs with them.
void dojo_pane_swap(DojoPane *a, DojoPane *b);
// The pane's tab: it fills the window, alone.
void dojo_pane_show_alone(DojoPane *pane);
// Whether the pane's tab is the one showing; and whether any pane's is, rather than the grid of all.
int dojo_pane_is_alone(DojoPane *pane);
int dojo_app_shows_one(DojoApp *app);
// The All tab: the grid of every pane.
void dojo_app_show_all(DojoApp *app);
// Whether the pane has the keys, in the window in front; or holds focus/key_pane in this window.
int dojo_pane_has_keys(DojoPane *pane);
int dojo_pane_is_focused(DojoPane *pane);
void dojo_pane_get_size(DojoPane *pane, int *columns, int *rows);
void dojo_pane_focus(DojoPane *pane);
void dojo_pane_set_font_size(DojoPane *pane, double points);
// The text size a pane opens with from now on.
void dojo_app_set_font_size(DojoApp *app, double points);
// Takes the pane out of the grid and frees it.
void dojo_pane_remove(DojoPane *pane);

// Lets GLib's loop run what is put on libdispatch's main queue, which Swift's main actor is.
void dojo_dispatch_attach(void);

#endif
