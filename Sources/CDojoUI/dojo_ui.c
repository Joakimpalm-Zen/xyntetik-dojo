// The Linux window: GTK 4, a VTE terminal in each pane. See dojo_ui.h.
//
// It follows the Mac's (ContentView.swift): the title bar with the mark and the name, the tabs, the grid of
// panes, each a card with rounded corners and a gap to the next, and a strip for each Runner pane along the
// bottom. The colours are Theme.swift's.
#include "dojo_ui.h"

#include <gtk/gtk.h>
#include <vte/vte.h>
#include <glib-unix.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef struct Picker Picker;

// What the window shows: the plan, the Runner control plane, every pane together, or one pane on its own
// tab. The strip of tabs holds them in that order: Bocka, Runner, All, then a tab for each pane.
typedef enum { DOJO_SHOWN_ALL, DOJO_SHOWN_PANE, DOJO_SHOWN_PLAN, DOJO_SHOWN_RUNNER } DojoShownKind;
typedef struct {
    DojoShownKind kind;
    // The pane, for DOJO_SHOWN_PANE.
    DojoPane *pane;
} DojoShown;

struct DojoApp {
    GtkApplication *gtk;
    // The plus button's sheet while it is open.
    Picker *picker;
    GtkWidget *window;
    GtkWidget *stack;
    GtkWidget *rows;
    GtkWidget *rail, *panes_tab, *view_title;
    GtkWidget *appearance, *choices[3];
    GtkCssProvider *style;
    GSettings *desktop;
    gboolean dark;
    int preference;
    GtkWidget *tabs;
    GtkWidget *tabs_view;
    GtkWidget *usage_view;
    GtkWidget *usage;
    GtkWidget *all_tab;
    // The plan's tab, NULL while the window has no plan.
    GtkWidget *plan_tab;
    // The Runner tab, its rows and its Refresh, NULL while the window has no control program to ask.
    GtkWidget *runner_tab, *runner_badge;
    GtkWidget *runner_rows;
    // The card above the rows: its two parts, the part being drawn, the row of buttons being filled, and the
    // part that holds the rows, which opens and closes.
    GtkWidget *runner_card[2];
    GtkWidget *runner_transfers;
    GtkWidget *runner_catalog;
    GtkWidget *runner_diagnostics;
    GtkAdjustment *runner_width;
    GtkWidget *runner_card_target;
    GtkWidget *runner_search;
    gboolean runner_refocus;
    int runner_caret;
    GtkWidget *runner_card_actions;
    // The containers the part is being drawn into, the run of legend items or tiles being filled, and how
    // many model rows the part has.
    GtkWidget *runner_card_stack[6];
    int runner_card_depth;
    GtkWidget *runner_card_run;
    int runner_card_run_kind;
    int runner_card_rows;
    // Whether the card's Fit details are open, kept across the card's redraws.
    gboolean runner_details_open;
    GtkWidget *runner_advanced;
    GtkWidget *runner_refresh, *runner_heading, *runner_playback;
    GtkWidget *runner_actions;
    GtkWidget *all_count;
    GtkWidget *all_waiting;
    GtkWidget *strips;
    GtkWidget *status_bar;
    GtkWidget *status_sensor;
    GtkWidget *status_line;
    GtkWidget *status_scope;
    GtkWidget *status_condition;
    GtkWidget *status_memory_box;
    GtkWidget *status_memory_label;
    GtkWidget *status_memory_area;
    GtkWidget *status_memory_figure;
    GtkWidget *status_decode_box;
    GtkWidget *status_decode_area;
    GtkWidget *status_decode_rate;
    GtkWidget *status_reuse;
    GtkWidget *status_slots;
    GtkWidget *status_action;
    double status_mem_runner;
    double status_mem_other;
    double status_spark_vals[60];
    int status_spark_loads[60];
    int status_spark_count;
    gboolean status_has_sparkline;
    gboolean status_has_action;
    int status_width;
    int status_step;
    int window_visible_reported;
    GtkWidget *problem;
    GtkWidget *saved_bar;
    GtkWidget *saved_label;
    // Every pane, the Runner strips too, in the order they opened or were swapped to.
    GPtrArray *panes;
    // What the window shows. All of it zero is the grid of all.
    DojoShown shown;
    // The pane that last had the keys: it stays lit while they are in a field for a moment.
    DojoPane *key_pane;
    DojoAppCallbacks cb;
    guint size_timer;
    double font_points;
    // The owner said to quit with sessions running: the window closes without asking again.
    gboolean quitting;
    // The size the window opens at, 0 for the usual one.
    int width, height;
    gboolean maximized;
    // The mark of the hold on the machine's sleep, 0 for none.
    guint awake;
    // D77: everything under the title bar, which hides while the screen is off; the session bus the screen's
    // state comes from, the two subscriptions on it, and that state as last heard.
    GtkWidget *content;
    GDBusConnection *bus;
    guint power_watch, shield_watch;
    int power_save, shielded;
    // The frames rendered since the window opened (the launch proof reads it).
    unsigned long frames;
};

// The pane that fills the window, when one does.
static DojoPane *solo(DojoApp *app) {
    return app->shown.kind == DOJO_SHOWN_PANE ? app->shown.pane : NULL;
}

struct DojoPane {
    DojoApp *app;
    // A Runner pane: a strip along the bottom, not a cell in the grid.
    gboolean strip;
    gboolean image_key;
    GtkWidget *box;
    GtkWidget *header;
    GtkWidget *dot;
    GtkWidget *name;
    GtkWidget *name_entry;
    GtkWidget *name_error;
    GtkWidget *label;
    GtkWidget *words;
    GtkWidget *note;
    GtkWidget *mark;
    GtkWidget *state_word;
    GtkWidget *reopen;
    GtkWidget *studio, *mode, *editor, *feed, *submit, *stop, *studio_spinner, *hint, *welcome, *placeholder;
    gboolean locked, manual_mode, preedit, following;
    GtkAdjustment *feed_scroll;
    guint follow_tick;
    guint entries;
    const char *initials;
    GtkWidget *activity, *summary, *changes, *diffs, *review_title, *request;
    GtkWidget *term;
    GtkWidget *expand;
    GtkWidget *tab;
    GtkWidget *tab_group;
    GtkWidget *tab_dot;
    GtkWidget *tab_name;
    GtkWidget *tab_label;
    GtkWidget *tab_mark;
    // A strip's own: the phase, the phrase after it, the log's rule and the chevron.
    GtkWidget *phase;
    GtkWidget *spinner;
    GtkWidget *status;
    GtkWidget *log_rule;
    GtkWidget *chevron;
    gboolean log_open;
    char state[12];
    DojoPaneCallbacks cb;
    int columns;
    int rows;
    gboolean live;
};

// The same roles are used by both appearances.
static const struct { const char *role, *light, *dark; } colors[] = {
    { "bg", "#F0F4F4", "#101719" },
    { "panel", "#FFFFFF", "#192326" },
    { "inset", "#F7F9FA", "#151E21" },
    { "ink", "#16272B", "#E5F0F0" },
    { "muted", "#536873", "#A1B5BD" },
    { "line", "#DCE4E6", "#324247" },
    { "rule", "#9DAFB7", "#657C85" },
    { "accent", "#007964", "#51D5BA" },
    { "tint", "#E2F2EE", "#163D38" },
    { "solid", "#007963", "#006F5F" },
    { "hover", "#006554", "#00594E" },
    { "alert", "#FF916F", "#FF9877" },
    { "warning", "#A64912", "#FFAE77" },
    { "blue", "#325BC0", "#93B9FF" },
};

// GTK resolves these names in the embedded plan as the host appearance changes.
static const char *PLAN_PALETTE =
    "@define-color bocka_canvas @dojo_panel;"
    "@define-color bocka_panel @dojo_panel;"
    "@define-color bocka_inset @dojo_inset;"
    "@define-color bocka_ink @dojo_ink;"
    "@define-color bocka_muted @dojo_muted;"
    "@define-color bocka_rule @dojo_rule;"
    "@define-color bocka_edge @dojo_line;"
    "@define-color bocka_line @dojo_line;"
    "@define-color bocka_accent @dojo_accent;"
    "@define-color bocka_brand @dojo_accent;"
    "@define-color bocka_mark @dojo_accent;"
    "@define-color bocka_hover @dojo_hover;"
    "@define-color bocka_blue @dojo_blue;"
    "@define-color bocka_warning @dojo_warning;"
    "@define-color bocka_claimed @dojo_tint;"
    "@define-color bocka_owner alpha(@dojo_blue,0.12);"
    "@define-color bocka_held alpha(@dojo_alert,0.23);"
    "@define-color bocka_blocked alpha(@dojo_warning,0.14);"
    "@define-color bocka_field @dojo_inset;"
    "@define-color bocka_entry @dojo_inset;"
    "@define-color bocka_solid @dojo_solid;"
    "@define-color bocka_sidebar @dojo_inset;"
    "@define-color bocka_highlight @dojo_bg;";

static const char *STYLE =
    "window.dojo { background: @dojo_bg; color: @dojo_ink; }"
    "window.dojo headerbar { background: @dojo_bg; color: @dojo_ink; border: none; box-shadow: none; min-height: 36px; }"
    "window.dojo headerbar:backdrop { background: @dojo_bg; }"
    ".dojo-title { font-weight: 700; font-size: 1.65em; color: @dojo_ink; }"
    ".dojo-tools { padding: 10px 16px; }"
    ".dojo-rail { background: @dojo_panel; border-right: 1px solid @dojo_line; padding: 18px 8px; }"
    ".dojo-rail > button, .dojo-rail > menubutton > button { border: none; box-shadow: none; border-radius: 12px;"
    "  background: transparent; padding: 12px 4px; min-width: 62px; color: @dojo_muted; font-size: 0.9em; }"
    ".dojo-rail > button:hover, .dojo-rail > menubutton > button:hover { background: @dojo_inset; }"
    ".dojo-rail > button:checked { background: @dojo_tint; color: @dojo_accent; font-weight: 600; }"
    ".dojo-rail .dojo-status-cond { font-size: 0.9em; padding: 2px 4px; }"
    ".dojo-plan { border: 1px solid @dojo_line; background: @dojo_panel; margin: 0 14px 12px; border-radius: 12px; }"
    ".dojo-appearance contents { background: @dojo_panel; color: @dojo_ink; padding: 8px; }"
    ".dojo-appearance checkbutton { padding: 8px; color: @dojo_ink; }"
    ".dojo-appearance checkbutton:hover { background: @dojo_tint; border-radius: 8px; }"
    ".dojo-rule { background: @dojo_rule; min-height: 2px; }"
    ".dojo-line { background: @dojo_line; min-height: 1px; }"
    ".dojo-tabs { padding: 3px; border-radius: 10px; background: @dojo_line; }"
    ".dojo-tabs button { padding: 4px 11px; min-height: 20px; border-radius: 8px; border: none;"
    "  background: transparent; box-shadow: none; color: @dojo_muted; }"
    ".dojo-tabs button:hover { background: @dojo_inset; }"
    ".dojo-tabs button:checked { background: @dojo_panel; color: @dojo_accent; }"
    ".dojo-usage { padding: 2px 18px 5px; background: @dojo_bg; color: @dojo_muted; font-size: 0.9em; }"
    ".dojo-usage .amount { color: @dojo_ink; }"
    ".dojo-usage .low { color: @dojo_warning; font-weight: bold; }"
    ".dojo-usage progressbar trough { min-height: 6px; min-width: 34px; background: @dojo_line; }"
    ".dojo-usage progressbar progress { min-height: 6px; min-width: 0; background: @dojo_accent; }"
    ".dojo-usage progressbar.low progress { background: @dojo_warning; }"
    ".dojo-tab-name { font-weight: 550; color: @dojo_ink; }"
    ".dojo-tabs button:checked .dojo-tab-name { font-weight: bold; }"
    ".dojo-label { font-family: monospace; font-size: 0.88em; color: @dojo_ink; background: @dojo_panel;"
    "  border: 1px solid @dojo_rule; border-radius: 9px; padding: 0 6px; }"
    ".dojo-label.flagged { color: @dojo_warning; background: alpha(@dojo_alert, 0.18); border-color: @dojo_alert; }"
    ".dojo-count { font-weight: bold; }"
    ".dojo-waiting { background: @dojo_alert; color: #16272B; border-radius: 9px; padding: 0 6px; font-size: 0.85em; }"
    ".dojo-grid { background: @dojo_bg; padding: 6px 15px 12px; }"
    ".dojo-pane { background: @dojo_inset; border: 1px solid @dojo_line; border-radius: 12px; }"
    ".dojo-pane.focused { border-color: @dojo_accent; background: @dojo_panel; }"
    ".dojo-pane.prompt { border-color: @dojo_alert; outline: 2px solid @dojo_alert; outline-offset: -2px; }"
    ".dojo-header { padding: 7px 12px; background: @dojo_panel; border-bottom: 1px solid @dojo_line; }"
    ".dojo-header button { min-height: 0; min-width: 0; padding: 1px 3px; color: @dojo_muted; }"
    ".dojo-header button.dojo-quiet { padding: 0 6px; border: none; box-shadow: inset 0 0 0 1px @dojo_line; }"
    ".dojo-header button.dojo-quiet:hover { background: @dojo_tint; }"
    ".dojo-initials { font-weight: bold; font-size: 0.81em; border-radius: 8px; padding: 5px; background: @dojo_tint; color: @dojo_accent; }"
    ".dojo-initials.CL { color: @dojo_warning; background: alpha(@dojo_alert, 0.13); }"
    ".dojo-initials.DE { color: mix(@dojo_blue, #bd6bfa, 0.6); background: alpha(#b085ed, 0.15); }"
    ".dojo-initials.pi { color: @dojo_blue; background: alpha(@dojo_blue, 0.12); }"
    ".dojo-studio { background: @dojo_panel; padding: 0 12px 12px; }"
    ".dojo-conversation { padding: 14px 6px; }"
    ".dojo-heading { color: @dojo_ink; font-size: 1.12em; font-weight: bold; }"
    ".dojo-message { color: @dojo_ink; }"
    ".dojo-author { color: @dojo_accent; font-weight: bold; }"
    ".dojo-peer { background: @dojo_tint; border-radius: 9px; padding: 9px 12px; }"
    ".dojo-owner { color: @dojo_muted; font-weight: 600; }"
    ".dojo-tool { background: @dojo_inset; border-radius: 9px; padding: 9px 12px; }"
    ".dojo-code { color: @dojo_ink; font-family: monospace; font-size: 0.94em; }"
    ".dojo-compose { border-radius: 11px; border: 1px solid @dojo_line; padding: 5px 7px 5px 12px; }"
    ".dojo-compose:focus-within { border-color: @dojo_accent; }"
    ".dojo-compose textview, .dojo-compose text { color: @dojo_ink; background: @dojo_panel; caret-color: @dojo_accent; }"
    ".dojo-compose button { min-width: 20px; min-height: 20px; padding: 4px; border-radius: 8px; }"
    ".dojo-compose .dojo-submit { color: @dojo_panel; background: @dojo_accent; }"
    ".dojo-compose .dojo-submit:disabled { color: @dojo_accent; background: @dojo_tint; opacity: 1; }"
    ".dojo-name { font-weight: bold; color: @dojo_ink; }"
    ".dojo-name-entry { font-family: monospace; min-height: 0; padding: 0 6px; }"
    ".dojo-words { color: @dojo_muted; }"
    ".dojo-note { color: @dojo_warning; font-size: 0.88em; }"
    ".dojo-state { font-size: 0.88em; }"
    ".dojo-state.state-starting { color: @dojo_muted; }"
    ".dojo-state.state-running { color: @dojo_blue; }"
    ".dojo-state.state-idle { color: @dojo_accent; }"
    ".dojo-state.state-prompt { color: @dojo_warning; }"
    ".dojo-state.state-exited { color: @dojo_warning; }"
    ".dojo-pane vte-terminal { padding: 8px 12px 10px; }"
    ".dojo-strip-line { padding: 3px 8px; background: @dojo_inset; }"
    ".dojo-strip-line button { min-height: 0; min-width: 0; padding: 1px 3px; color: @dojo_muted; }"
    ".dojo-strip-name { font-weight: bold; }"
    ".dojo-phase { font-weight: bold; font-size: 0.82em; letter-spacing: 1px; border-radius: 9px; padding: 1px 7px; }"
    ".dojo-phase.state-running { background: alpha(@dojo_accent, 0.18); color: @dojo_accent; }"
    ".dojo-phase.state-starting, .dojo-phase.state-idle, .dojo-phase.state-prompt, .dojo-phase.state-exited"
    "  { background: alpha(@dojo_warning, 0.18); color: @dojo_warning; }"
    ".dojo-strip vte-terminal { padding: 2px 8px 4px 8px; }"
    ".dojo-bar { padding: 6px 10px; background: @dojo_alert; color: #16272B; }"
    ".dojo-saved { padding: 6px 10px; background: @dojo_inset; }"
    "window.dojo-sheet { background: @dojo_inset; color: @dojo_ink; }"
    // The entries and the check boxes Dojo makes itself, by a class each carries: a rule for every
    // entry under the window would also style a part of the window that is not Dojo's own.
    "entry.dojo-entry { background: @dojo_panel; color: @dojo_ink; border-radius: 6px; }"
    "entry.dojo-entry:focus-within { outline-color: @dojo_accent; }"
    "checkbutton.dojo-check { color: @dojo_ink; }"
    ".dojo-card { background: @dojo_panel; border: 1px solid @dojo_line; border-radius: 8px; padding: 12px; }"
    ".dojo-headline { font-weight: bold; font-size: 1.08em; color: @dojo_ink; }"
    ".dojo-caption { font-size: 0.88em; color: @dojo_muted; }"
    ".dojo-segments button, button.dojo-quiet, menubutton.dojo-quiet > button {"
    "  padding: 3px 13px; min-height: 0; border-radius: 7px; border: 1px solid @dojo_line; background: @dojo_panel;"
    "  background-image: none; box-shadow: none; color: @dojo_ink; }"
    ".dojo-segments button:hover, button.dojo-quiet:hover, menubutton.dojo-quiet > button:hover { border-color: @dojo_rule; }"
    ".dojo-segments button:checked { background: alpha(@dojo_accent, 0.18); border-color: @dojo_accent; color: @dojo_accent; font-weight: 500; }"
    "button.dojo-quiet:disabled { color: alpha(@dojo_ink, 0.4); }"
    "button.dojo-primary { padding: 3px 13px; min-height: 0; border-radius: 7px; border: 1px solid @dojo_solid;"
    "  background: @dojo_solid; background-image: none; box-shadow: none; color: #FFFFFF; font-weight: 500; }"
    "button.dojo-primary:hover { background: @dojo_hover; }"
    ".dojo-wordmark { font-weight: 600; font-size: 1.9em; letter-spacing: -1px; }"
    ".dojo-sub { font-weight: 500; font-size: 1.1em; color: @dojo_muted; }"
    ".dojo-muted { color: @dojo_muted; }"
    ".dojo-runner-log { font-family: monospace; background: @dojo_inset; border-radius: 8px; padding: 8px; }"
    ".dojo-runner-heading { font-weight: bold; }"
    ".dojo-runner-card { background: @dojo_panel; border: 1px solid @dojo_line; border-radius: 12px; padding: 14px 16px; }"
    ".dojo-runner-caption { font-size: 0.82em; font-weight: bold; letter-spacing: 1px; color: @dojo_muted; }"
    ".dojo-runner-title { font-size: 1.35em; font-weight: bold; }"
    ".dojo-runner-figure { font-size: 2em; font-weight: 600; }"
    ".dojo-runner-aside { font-size: 0.88em; color: @dojo_muted; }"
    ".dojo-runner-small { font-size: 0.88em; }"
    ".dojo-runner-good { color: @dojo_accent; }"
    ".dojo-runner-warn { color: @dojo_warning; }"
    ".dojo-runner-pill { border-radius: 9px; padding: 1px 8px; font-size: 0.85em; font-weight: 600;"
    "  background: @dojo_tint; color: @dojo_accent; }"
    ".dojo-runner-pill.muted { background: @dojo_inset; color: @dojo_muted; }"
    ".dojo-runner-pill.warn { background: alpha(@dojo_alert, 0.18); color: @dojo_warning; }"
    ".dojo-runner-tile { background: @dojo_inset; border-radius: 8px; padding: 8px 12px; }"
    ".dojo-runner-tile-figure { font-family: monospace; font-size: 1.3em; font-weight: 600; }"
    ".dojo-runner-dot.runner { color: @dojo_accent; }"
    ".dojo-runner-dot.other, .dojo-runner-dot.used { color: @dojo_rule; }"
    ".dojo-runner-model { padding: 8px 10px; border-radius: 10px; background: transparent; border: none; box-shadow: none; }"
    ".dojo-runner-model:hover { background: @dojo_inset; }"
    ".dojo-runner-model.selected { background: @dojo_tint; }"
    ".dojo-runner-model.selected .dojo-runner-model-name { color: @dojo_accent; }"
    ".dojo-runner-symbol { background: @dojo_tint; border-radius: 9px; }"
    ".dojo-runner-symbol.selected { background: @dojo_solid; }"
    ".dojo-runner-card dropdown > button { background: @dojo_inset; border: 1px solid @dojo_line; box-shadow: none; padding: 8px; }"
    ".dojo-runner-card dropdown > button:hover { border-color: @dojo_accent; }"
    ".dojo-runner-model-name { font-weight: bold; }"
    ".dojo-runner-primary { background: @dojo_solid; color: #FFFFFF; }"
    ".dojo-runner-primary:disabled { background: @dojo_inset; color: @dojo_muted; }"
    ".dojo-error { color: @dojo_warning; }"
    ".dojo-runner-status { padding: 4px 10px; background: @dojo_inset; font-size: 0.88em; }"
    ".dojo-status-scope { font-weight: 600; color: @dojo_ink; }"
    ".dojo-status-cond { font-weight: 600; font-size: 0.92em; border-radius: 9px; padding: 1px 7px; }"
    ".dojo-status-cond.tone-ready { background: alpha(@dojo_accent, 0.14); color: @dojo_accent; }"
    ".dojo-status-cond.tone-active { background: alpha(@dojo_blue, 0.14); color: @dojo_blue; }"
    ".dojo-status-cond.tone-warning { background: alpha(@dojo_warning, 0.16); color: @dojo_warning; }"
    ".dojo-status-cond.tone-muted { background: alpha(@dojo_muted, 0.14); color: @dojo_muted; }"
    "button.dojo-add { padding: 7px 15px; border-radius: 9px; }"
    ".dojo-status-stale { opacity: 0.65; color: @dojo_muted; }";

static const guint32 DARK_ANSI[16] = {
    0x101719, 0xFF907D, 0x59D6AD, 0xF3CC79, 0x93B9FF, 0xD6A5FF, 0x67D6E6, 0xD5DFE3,
    0x90A8B1, 0xFFA698, 0x78EAB6, 0xFFE2A4, 0xAECFFF, 0xEDBBFE, 0x8EE9FD, 0xFFFFFF,
};
static const guint32 ANSI[16] = {
    0x000000, 0xCC0000, 0x00A600, 0x999900, 0x0000B2, 0xB200B2, 0x00A6B2, 0xBFBFBF,
    0x666666, 0xE50000, 0x00D900, 0xE5E500, 0x0000FF, 0xE500E5, 0x00E5E5, 0xE5E5E5,
};

static GtkWidget *quiet_button(const char *label);

static const char *STATES[] = { "starting", "running", "idle", "prompt", "exited" };

static GdkRGBA rgb(guint32 value) {
    GdkRGBA c = { ((value >> 16) & 0xFF) / 255.0f, ((value >> 8) & 0xFF) / 255.0f, (value & 0xFF) / 255.0f, 1.0f };
    return c;
}

// A colour of the palette, as the window shows it now.
static void palette_ink(cairo_t *cr, DojoApp *app, const char *role, double alpha) {
    for (size_t i = 0; i < G_N_ELEMENTS(colors); i++) {
        if (!g_str_equal(colors[i].role, role)) continue;
        GdkRGBA c;
        if (gdk_rgba_parse(&c, app->dark ? colors[i].dark : colors[i].light)) cairo_set_source_rgba(cr, c.red, c.green, c.blue, alpha);
        return;
    }
}

static double channel(guint32 value) {
    double v = (value & 0xFF) / 255.0;
    return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4);
}

// The contrast of two colours, as WCAG counts it.
static double contrast(guint32 a, guint32 b) {
    double la = 0.2126 * channel(a >> 16) + 0.7152 * channel(a >> 8) + 0.0722 * channel(a);
    double lb = 0.2126 * channel(b >> 16) + 0.7152 * channel(b >> 8) + 0.0722 * channel(b);
    return (MAX(la, lb) + 0.05) / (MIN(la, lb) + 0.05);
}

// VTE lacks a per-cell minimum contrast. Lift the standard ANSI colors against the dimmed
// background, except for whites that a program may use on a colored background.
static guint32 readable(int index, guint32 colour) {
    if (index == 7 || index == 15) return colour;
    guint32 out = colour;
    for (int k = 99; k >= 0 && contrast(out, 0xF7F9FA) < 4.5; k--) {
        out = ((((colour >> 16) & 0xFF) * k / 100) << 16) | ((((colour >> 8) & 0xFF) * k / 100) << 8) | ((colour & 0xFF) * k / 100);
    }
    return out;
}

// Only indexed colors and terminal defaults change. The program still owns its stream.
static void set_palette(VteTerminal *terminal, gboolean lit, gboolean dark) {
    static const int levels[6] = { 0, 95, 135, 175, 215, 255 };
    GdkRGBA palette[256];
    for (int i = 0; i < 16; i++) palette[i] = rgb(dark ? DARK_ANSI[i] : readable(i, ANSI[i]));
    for (int i = 16; i < 232; i++) {
        int n = i - 16;
        palette[i] = rgb(((guint32)levels[n / 36] << 16) | ((guint32)levels[(n / 6) % 6] << 8) | (guint32)levels[n % 6]);
    }
    for (int i = 232; i < 256; i++) {
        guint32 grey = (guint32)(8 + 10 * (i - 232));
        palette[i] = rgb((grey << 16) | (grey << 8) | grey);
    }
    // The background for input echoed by the harness. See Repaint.bandSlot.
    palette[137] = rgb(dark ? (lit ? 0x24423F : 0x1D3535) : (lit ? 0xE2F2EE : 0xDCEBE9));
    GdkRGBA ink = rgb(dark ? 0xE5F0F0 : 0x16272B);
    GdkRGBA ground = rgb(dark ? (lit ? 0x192326 : 0x151E21) : (lit ? 0xFFFFFF : 0xF7F9FA));
    vte_terminal_set_colors(terminal, &ink, &ground, palette, 256);
}

// One of the classes `prefix`-<state> on a widget, the others off.
static void set_state_class(GtkWidget *widget, const char *prefix, const char *state) {
    for (size_t i = 0; i < G_N_ELEMENTS(STATES); i++) {
        char *class = g_strconcat(prefix, STATES[i], NULL);
        if (g_strcmp0(STATES[i], state) == 0) gtk_widget_add_css_class(widget, class);
        else gtk_widget_remove_css_class(widget, class);
        g_free(class);
    }
}

// MARK: the mark

// The Enso with Dojo's torii inside the ring, from Theme.Enso's numbers: a 100 by 100 box, y down.
static void draw_mark(GtkDrawingArea *area, cairo_t *cr, int width, int height, gpointer data) {
    double side = MIN(width, height), scale = side / 100.0;
    cairo_translate(cr, (width - side) / 2, (height - side) / 2);
    cairo_scale(cr, scale, scale);

    cairo_pattern_t *teal = cairo_pattern_create_linear(10, 0, 90, 0);
    cairo_pattern_add_color_stop_rgb(teal, 0, 0x15 / 255.0, 0x9A / 255.0, 0x89 / 255.0);
    cairo_pattern_add_color_stop_rgb(teal, 1, 0x2F / 255.0, 0xD0 / 255.0, 0xB9 / 255.0);
    cairo_set_source(cr, teal);
    cairo_set_line_width(cr, 9);
    cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND);
    cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND);
    // From the upper left (245 degrees) the long way round to the upper right (300), the angle decreasing.
    for (int degrees = 245; degrees >= -60; degrees--) {
        double a = degrees * G_PI / 180.0, x = 50 + 40 * cos(a), y = 50 + 40 * sin(a);
        if (degrees == 245) cairo_move_to(cr, x, y); else cairo_line_to(cr, x, y);
    }
    cairo_stroke(cr);
    cairo_pattern_destroy(teal);

    cairo_set_source_rgb(cr, 0xD8 / 255.0, 0x43 / 255.0, 0x2B / 255.0);
    cairo_set_line_cap(cr, CAIRO_LINE_CAP_BUTT);
    // The curved top beam: a quadratic from (29, 30) to (71, 30) through (50, 36), as a cubic.
    cairo_set_line_width(cr, 4.5);
    cairo_move_to(cr, 29, 30);
    cairo_curve_to(cr, 29 + 2.0 / 3 * 21, 30 + 2.0 / 3 * 6, 71 - 2.0 / 3 * 21, 30 + 2.0 / 3 * 6, 71, 30);
    cairo_stroke(cr);
    cairo_set_line_width(cr, 3.5);
    cairo_move_to(cr, 34, 44);
    cairo_line_to(cr, 66, 44);
    cairo_stroke(cr);
    cairo_set_line_width(cr, 4.5);
    cairo_move_to(cr, 39, 36); cairo_line_to(cr, 39, 70);
    cairo_move_to(cr, 61, 36); cairo_line_to(cr, 61, 70);
    cairo_stroke(cr);

    static const double dots[3][3] = { { 70.5, 14.9, 5.4 }, { 77.8, 9.2, 2.7 }, { 82.6, 4.8, 1.6 } };
    static const guint32 corals[3] = { 0xFF7A5C, 0xFF9A80, 0xFFBBA8 };
    for (int i = 0; i < 3; i++) {
        GdkRGBA c = rgb(corals[i]);
        cairo_set_source_rgb(cr, c.red, c.green, c.blue);
        cairo_arc(cr, dots[i][0], dots[i][1], dots[i][2], 0, 2 * G_PI);
        cairo_fill(cr);
    }
}

// The Runner mark (RunnerMark on the Mac): the same Enso, three amber speed lines fading in from the left and the
// one coral dot, as Runner's own marks draw it.
static void draw_runner_mark(GtkDrawingArea *area, cairo_t *cr, int width, int height, gpointer data) {
    double side = MIN(width, height), scale = side / 100.0;
    cairo_translate(cr, (width - side) / 2, (height - side) / 2);
    cairo_scale(cr, scale, scale);

    cairo_pattern_t *teal = cairo_pattern_create_linear(10, 0, 90, 0);
    cairo_pattern_add_color_stop_rgb(teal, 0, 0x15 / 255.0, 0x9A / 255.0, 0x89 / 255.0);
    cairo_pattern_add_color_stop_rgb(teal, 1, 0x2F / 255.0, 0xD0 / 255.0, 0xB9 / 255.0);
    cairo_set_source(cr, teal);
    cairo_set_line_width(cr, 9);
    cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND);
    cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND);
    for (int degrees = 245; degrees >= -60; degrees--) {
        double a = degrees * G_PI / 180.0, x = 50 + 40 * cos(a), y = 50 + 40 * sin(a);
        if (degrees == 245) cairo_move_to(cr, x, y); else cairo_line_to(cr, x, y);
    }
    cairo_stroke(cr);
    cairo_pattern_destroy(teal);

    // Each line: left x, right x, top and bottom y at the left, top and bottom y at the right (a round end).
    static const double lines[3][6] = { { 27, 63, 38, 39, 35.9, 41.1 }, { 21, 72, 49.5, 50.5, 46.7, 53.3 },
                                        { 29, 59, 61, 62, 58.9, 64.1 } };
    for (int i = 0; i < 3; i++) {
        const double *l = lines[i];
        double radius = (l[5] - l[4]) / 2;
        cairo_pattern_t *amber = cairo_pattern_create_linear(l[0], 0, l[1], 0);
        cairo_pattern_add_color_stop_rgba(amber, 0, 1, 0xA2 / 255.0, 0x3A / 255.0, 0);
        cairo_pattern_add_color_stop_rgba(amber, 0.6, 1, 0xA2 / 255.0, 0x3A / 255.0, 0.9);
        cairo_pattern_add_color_stop_rgba(amber, 1, 1, 0xA2 / 255.0, 0x3A / 255.0, 1);
        cairo_move_to(cr, l[0], l[2]);
        cairo_line_to(cr, l[1], l[4]);
        cairo_arc(cr, l[1], l[4] + radius, radius, -G_PI / 2, G_PI / 2);
        cairo_line_to(cr, l[0], l[3]);
        cairo_close_path(cr);
        cairo_set_source(cr, amber);
        cairo_fill(cr);
        cairo_pattern_destroy(amber);
    }

    GdkRGBA c = rgb(0xFF7A5C);
    cairo_set_source_rgb(cr, c.red, c.green, c.blue);
    cairo_arc(cr, 70.5, 14.9, 5.4, 0, 2 * G_PI);
    cairo_fill(cr);
}

static GtkWidget *runner_mark_new(int size) {
    GtkWidget *area = gtk_drawing_area_new();
    gtk_drawing_area_set_content_width(GTK_DRAWING_AREA(area), size);
    gtk_drawing_area_set_content_height(GTK_DRAWING_AREA(area), size);
    gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(area), draw_runner_mark, NULL, NULL);
    gtk_widget_set_valign(area, GTK_ALIGN_CENTER);
    return area;
}

static GtkWidget *mark_new(int size) {
    GtkWidget *area = gtk_drawing_area_new();
    gtk_drawing_area_set_content_width(GTK_DRAWING_AREA(area), size);
    gtk_drawing_area_set_content_height(GTK_DRAWING_AREA(area), size);
    gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(area), draw_mark, NULL, NULL);
    gtk_widget_set_valign(area, GTK_ALIGN_CENTER);
    return area;
}

// The state as a shape, so it reads without the colour (StateDot on the Mac): a dot idle, a triangle
// running, a mark on a coral disc at a prompt, a dashed ring while starting, a hollow ring when exited.
static void draw_state(GtkDrawingArea *area, cairo_t *cr, int width, int height, gpointer data) {
    const char *state = g_object_get_data(G_OBJECT(area), "dojo-state");
    double cx = width / 2.0, cy = height / 2.0;
    GdkRGBA c;
    if (g_strcmp0(state, "idle") == 0) {
        palette_ink(cr, data, "accent", 1);
        cairo_arc(cr, cx, cy, 4.5, 0, 2 * G_PI);
        cairo_fill(cr);
    } else if (g_strcmp0(state, "running") == 0) {
        palette_ink(cr, data, "blue", 1);
        cairo_move_to(cr, cx - 4.5, cy - 5);
        cairo_line_to(cr, cx + 4.5, cy);
        cairo_line_to(cr, cx - 4.5, cy + 5);
        cairo_close_path(cr);
        cairo_fill(cr);
    } else if (g_strcmp0(state, "prompt") == 0) {
        c = rgb(0xFF7A5C);
        cairo_set_source_rgb(cr, c.red, c.green, c.blue);
        cairo_arc(cr, cx, cy, 6, 0, 2 * G_PI);
        cairo_fill(cr);
        // the mark: a stem and a dot, in ink
        c = rgb(0x16232A);
        cairo_set_source_rgb(cr, c.red, c.green, c.blue);
        cairo_rectangle(cr, cx - 0.9, cy - 3.8, 1.8, 4.6);
        cairo_fill(cr);
        cairo_arc(cr, cx, cy + 2.8, 1.05, 0, 2 * G_PI);
        cairo_fill(cr);
    } else {
        gboolean exited = g_strcmp0(state, "exited") == 0;
        palette_ink(cr, data, exited ? "warning" : "muted", 1);
        cairo_set_line_width(cr, 1.5);
        if (!exited) {
            const double dash[] = { 2, 2 };
            cairo_set_dash(cr, dash, 2, 0);
        }
        cairo_arc(cr, cx, cy, 3.75, 0, 2 * G_PI);
        cairo_stroke(cr);
    }
}

static GtkWidget *shape_new(DojoApp *app) {
    GtkWidget *area = gtk_drawing_area_new();
    gtk_drawing_area_set_content_width(GTK_DRAWING_AREA(area), 12);
    gtk_drawing_area_set_content_height(GTK_DRAWING_AREA(area), 12);
    gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(area), draw_state, app, NULL);
    gtk_widget_set_valign(area, GTK_ALIGN_CENTER);
    g_object_set_data_full(G_OBJECT(area), "dojo-state", g_strdup("starting"), g_free);
    return area;
}

static void shape_set(GtkWidget *area, const char *state) {
    g_object_set_data_full(G_OBJECT(area), "dojo-state", g_strdup(state), g_free);
    gtk_widget_set_tooltip_text(area, state);
    gtk_widget_queue_draw(area);
}

// A small filled dot: finished, not yet seen (UnseenMark on the Mac).
static void draw_unseen(GtkDrawingArea *area, cairo_t *cr, int width, int height, gpointer data) {
    palette_ink(cr, data, "accent", 1);
    cairo_arc(cr, width / 2.0, height / 2.0, 3, 0, 2 * G_PI);
    cairo_fill(cr);
}

static GtkWidget *unseen_new(DojoApp *app) {
    GtkWidget *area = gtk_drawing_area_new();
    gtk_drawing_area_set_content_width(GTK_DRAWING_AREA(area), 6);
    gtk_drawing_area_set_content_height(GTK_DRAWING_AREA(area), 6);
    gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(area), draw_unseen, app, NULL);
    gtk_widget_set_valign(area, GTK_ALIGN_CENTER);
    gtk_widget_set_tooltip_text(area, "Finished, not yet seen");
    gtk_widget_set_visible(area, FALSE);
    return area;
}

static GtkWidget *rule_new(const char *class) {
    GtkWidget *rule = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
    gtk_widget_add_css_class(rule, class);
    return rule;
}

// MARK: the grid and the tabs

// The panes of the grid, in order: every pane but the Runner strips. The caller frees the array.
static GPtrArray *agents(DojoApp *app) {
    GPtrArray *list = g_ptr_array_new();
    for (guint i = 0; i < app->panes->len; i++) {
        DojoPane *pane = g_ptr_array_index(app->panes, i);
        if (!pane->strip) g_ptr_array_add(list, pane);
    }
    return list;
}

// The pane with the keys is lit; the others are one step down, their ground with them.
static void light_panes(DojoApp *app) {
    for (guint i = 0; i < app->panes->len; i++) {
        DojoPane *pane = g_ptr_array_index(app->panes, i);
        if (pane->strip) continue;
        gboolean lit = pane == app->key_pane;
        if (lit) gtk_widget_add_css_class(pane->box, "focused");
        else gtk_widget_remove_css_class(pane->box, "focused");
        set_palette(VTE_TERMINAL(pane->term), lit || !app->key_pane, app->dark);
        GdkRGBA teal = rgb(0x14A08F);
        vte_terminal_set_color_cursor(VTE_TERMINAL(pane->term), &teal);
    }
}

// The All tab's numbers: how many panes there are, and how many wait at a prompt. No pane moves for this.
static void count_panes(DojoApp *app) {
    GPtrArray *list = agents(app);
    guint waiting = 0;
    for (guint i = 0; i < list->len; i++) {
        DojoPane *pane = g_ptr_array_index(list, i);
        if (g_strcmp0(pane->state, "prompt") == 0) waiting++;
    }
    char count[16];
    g_snprintf(count, sizeof count, "%u", list->len);
    gtk_label_set_text(GTK_LABEL(app->all_count), count);
    g_snprintf(count, sizeof count, "%u", waiting);
    gtk_label_set_text(GTK_LABEL(app->all_waiting), count);
    gtk_widget_set_visible(app->all_waiting, waiting > 0);
    g_ptr_array_free(list, TRUE);
}

// A keyboard shortcut can select a tab outside the viewport. Keep it in view as
// the strip shrinks too, without taking keyboard focus from the terminal.
static gboolean reveal_tab(GtkWidget *tabs, GdkFrameClock *clock, gpointer data) {
    DojoApp *app = data;
    if (app->shown.kind != DOJO_SHOWN_ALL && !solo(app)) return G_SOURCE_REMOVE;
    GtkWidget *tab = solo(app) ? solo(app)->tab : app->all_tab;
    GtkAdjustment *scroll = gtk_scrolled_window_get_hadjustment(GTK_SCROLLED_WINDOW(app->tabs_view));
    graphene_rect_t bounds;
    if (gtk_widget_compute_bounds(tab, tabs, &bounds)) {
        // Leave the strip's padding visible alongside the button.
        double left = bounds.origin.x;
        gtk_adjustment_clamp_page(scroll, left, left + MIN(bounds.size.width + 6, gtk_adjustment_get_page_size(scroll)));
    }
    return G_SOURCE_REMOVE;
}

static void tabs_resized(GtkAdjustment *scroll, DojoApp *app) {
    // During allocation GTK is still positioning the tab strip at its old offset.
    gtk_widget_add_tick_callback(app->tabs, reveal_tab, app, NULL);
}

static GtkWidget *pane_input(DojoPane *p) {
    return p->studio && gtk_widget_get_visible(p->studio) ? p->editor : p->term;
}

// Every pane back in its place, in the Mac's arrangement: as many columns as the square root of the count,
// rounded up, and a row that is not full shares the whole width among its panes. With a pane's tab showing,
// that pane alone fills the grid. The tabs follow: All, and one for each pane.
//
// This takes every pane out of its row and puts it back, so it is for when the panes or their order change
// (one opens, closes, swaps, or a tab is chosen) and never for a pane's state: a window whose panes were
// taken apart under the pointer each time an agent started or finished a turn closed a pane the owner had
// not clicked (2026-11-28).
static void reflow(DojoApp *app) {
    GPtrArray *list = agents(app);
    gboolean had_keys = app->key_pane && gtk_widget_has_focus(pane_input(app->key_pane));
    for (guint i = 0; i < list->len; i++) {
        DojoPane *pane = g_ptr_array_index(list, i);
        GtkWidget *parent = gtk_widget_get_parent(pane->box);
        if (parent) gtk_box_remove(GTK_BOX(parent), pane->box);
    }
    GtkWidget *row;
    while ((row = gtk_widget_get_first_child(app->rows))) gtk_box_remove(GTK_BOX(app->rows), row);

    guint columns = MAX(1, (guint)ceil(sqrt((double)list->len)));
    row = NULL;
    guint in_row = 0;
    for (guint i = 0; i < list->len; i++) {
        DojoPane *pane = g_ptr_array_index(list, i);
        if (solo(app) && pane != solo(app)) continue;
        if (!row || in_row == columns) {
            row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 11);
            gtk_box_set_homogeneous(GTK_BOX(row), TRUE);
            gtk_widget_set_vexpand(row, TRUE);
            gtk_box_append(GTK_BOX(app->rows), row);
            in_row = 0;
        }
        gtk_box_append(GTK_BOX(row), pane->box);
        in_row++;
    }

    gtk_stack_set_visible_child_name(GTK_STACK(app->stack),
                                     app->shown.kind == DOJO_SHOWN_PLAN ? "plan" : app->shown.kind == DOJO_SHOWN_RUNNER ? "runner"
                                     : list->len == 0 ? "empty" : "grid");
    gboolean panes = app->shown.kind == DOJO_SHOWN_ALL || solo(app);
    gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(app->panes_tab), panes);
    gtk_label_set_text(GTK_LABEL(app->view_title), panes ? "Panes" : app->shown.kind == DOJO_SHOWN_PLAN ? "Bocka" : "Runner");
    gtk_widget_set_visible(app->tabs_view, list->len > 0);
    if (app->plan_tab) gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(app->plan_tab), app->shown.kind == DOJO_SHOWN_PLAN);
    if (app->runner_tab) gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(app->runner_tab), app->shown.kind == DOJO_SHOWN_RUNNER);
    gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(app->all_tab), app->shown.kind == DOJO_SHOWN_ALL);
    for (guint i = 0; i < list->len; i++) {
        DojoPane *pane = g_ptr_array_index(list, i);
        gboolean expanded = pane == solo(app);
        gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(pane->tab), expanded);
        gtk_button_set_icon_name(GTK_BUTTON(pane->expand), expanded ? "view-restore-symbolic" : "view-fullscreen-symbolic");
        gtk_widget_set_tooltip_text(pane->expand, expanded ? "Show all panes" : "Focus this pane");
        gtk_box_reorder_child_after(GTK_BOX(app->tabs), pane->tab_group,
                                    i == 0 ? app->all_tab : ((DojoPane *)g_ptr_array_index(list, i - 1))->tab_group);
    }
    g_ptr_array_free(list, TRUE);
    count_panes(app);
    light_panes(app);
    // Taking a pane out of its row drops the keys; the pane that had them takes them back.
    if (had_keys && app->key_pane && gtk_widget_get_parent(app->key_pane->box)) gtk_widget_grab_focus(pane_input(app->key_pane));
    if (app->cb.shown_changed) app->cb.shown_changed(app->cb.ctx);
}

// Shows one pane's tab, or the grid of all for NULL, and gives a pane the keys.
static void show_tab(DojoApp *app, DojoPane *pane) {
    DojoPane *before = solo(app);
    app->shown = pane ? (DojoShown){DOJO_SHOWN_PANE, pane} : (DojoShown){DOJO_SHOWN_ALL, NULL};
    reflow(app);
    gtk_widget_add_tick_callback(app->tabs, reveal_tab, app, NULL);
    DojoPane *keys = pane ? pane : before ? before : app->key_pane;
    if (!keys || keys->strip) {
        GPtrArray *list = agents(app);
        keys = list->len ? g_ptr_array_index(list, 0) : NULL;
        g_ptr_array_free(list, TRUE);
    }
    if (keys) gtk_widget_grab_focus(pane_input(keys));
    else if (app->window) gtk_window_set_focus(GTK_WINDOW(app->window), NULL);
}

// Shows the plan's tab. The keys go to the plan, which the app's other side sees to.
void dojo_app_show_plan(DojoApp *app) {
    if (!app->plan_tab) return;
    app->shown = (DojoShown){DOJO_SHOWN_PLAN, NULL};
    reflow(app);
    if (app->cb.plan_shown) app->cb.plan_shown(app->cb.ctx);
}

int dojo_app_shows_plan(DojoApp *app) {
    return app->shown.kind == DOJO_SHOWN_PLAN;
}

// Shows the Runner tab, and says that it came to show: the look is the other side's, and it is asked for
// here and by Refresh, never by a timer.
void dojo_app_show_runner(DojoApp *app) {
    if (!app->runner_tab) return;
    app->shown = (DojoShown){DOJO_SHOWN_RUNNER, NULL};
    reflow(app);
    if (app->window) gtk_window_set_focus(GTK_WINDOW(app->window), NULL);
    if (app->cb.runner_asked) app->cb.runner_asked(app->cb.ctx);
}

int dojo_app_shows_runner(DojoApp *app) {
    return app->shown.kind == DOJO_SHOWN_RUNNER;
}

void dojo_app_runner_clear(DojoApp *app) {
    if (!app->runner_rows) return;
    // The scrolled window follows keyboard focus across layout changes.
    // Move it to a stable control before removing a focused row.
    GtkWidget *focus = gtk_window_get_focus(GTK_WINDOW(app->window));
    if (focus && gtk_widget_is_ancestor(focus, app->runner_rows))
        gtk_widget_grab_focus(app->runner_refresh);
    app->runner_actions = NULL;
    for (GtkWidget *row = gtk_widget_get_first_child(app->runner_rows); row; row = gtk_widget_get_first_child(app->runner_rows))
        gtk_box_remove(GTK_BOX(app->runner_rows), row);
}

// A row is text and nothing else: no markup is read in it, whatever the control program said.
void dojo_app_runner_comparison(DojoApp *app, const char *label, const char *requested, const char *loaded, int heading) {
    if (!app->runner_rows) return;
    GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12);
    gtk_box_set_homogeneous(GTK_BOX(row), TRUE);
    const char *cells[] = {label, requested, loaded};
    for (size_t i = 0; i < G_N_ELEMENTS(cells); i++) {
        GtkWidget *cell = gtk_label_new(cells[i]);
        gtk_label_set_selectable(GTK_LABEL(cell), TRUE);
        gtk_label_set_xalign(GTK_LABEL(cell), 0);
        gtk_label_set_wrap(GTK_LABEL(cell), TRUE);
        gtk_label_set_wrap_mode(GTK_LABEL(cell), PANGO_WRAP_WORD_CHAR);
        gtk_widget_set_hexpand(cell, TRUE);
        if (heading) gtk_widget_add_css_class(cell, "heading");
        gtk_box_append(GTK_BOX(row), cell);
    }
    gtk_box_append(GTK_BOX(app->runner_rows), row);
}

void dojo_app_runner_line(DojoApp *app, const char *text, int warns) {
    if (!app->runner_rows) return;
    GtkWidget *row = gtk_label_new(text ? text : "");
    gtk_label_set_use_markup(GTK_LABEL(row), FALSE);
    gtk_label_set_xalign(GTK_LABEL(row), 0);
    gtk_label_set_wrap(GTK_LABEL(row), TRUE);
    gtk_label_set_wrap_mode(GTK_LABEL(row), PANGO_WRAP_WORD_CHAR);
    gtk_label_set_selectable(GTK_LABEL(row), TRUE);
    if (warns) gtk_widget_add_css_class(row, "dojo-note");
    gtk_box_append(GTK_BOX(app->runner_rows), row);
}

typedef struct {
    double runner;
    double other;
} RunnerMeter;

static void draw_runner_meter(GtkDrawingArea *area, cairo_t *cr, int w, int h, gpointer data) {
    const RunnerMeter *meter = data;
    double a = w * meter->runner;
    double b = w * meter->other;
    cairo_set_source_rgba(cr, 0.50, 0.55, 0.62, 0.22);
    cairo_paint(cr);
    cairo_set_source_rgb(cr, 0.16, 0.64, 0.55);
    cairo_rectangle(cr, 0, 0, a, h);
    cairo_fill(cr);
    cairo_set_source_rgb(cr, 0.48, 0.52, 0.65);
    cairo_rectangle(cr, a, 0, b, h);
    cairo_fill(cr);
}

void dojo_app_runner_meter(DojoApp *app, double runner, double other) {
    RunnerMeter *meter = g_new(RunnerMeter, 1);
    *meter = (RunnerMeter){ runner, other };
    GtkWidget *drawing = gtk_drawing_area_new();
    gtk_drawing_area_set_content_height(GTK_DRAWING_AREA(drawing), 8);
    gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(drawing), draw_runner_meter, meter, g_free);
    gtk_box_append(GTK_BOX(app->runner_rows), drawing);
}

static void runner_model_chosen(GObject *source, GAsyncResult *result, gpointer entry) {
    GFile *file = gtk_file_dialog_open_finish(GTK_FILE_DIALOG(source), result, NULL);
    if (file) {
        char *path = g_file_get_path(file);
        if (path) gtk_editable_set_text(GTK_EDITABLE(entry), path);
        g_free(path);
        g_object_unref(file);
    }
    g_object_unref(entry);
}

static void runner_browse(GtkButton *button, gpointer entry) {
    GtkFileDialog *dialog = gtk_file_dialog_new();
    gtk_file_dialog_set_title(dialog, "Choose a local file");
    gtk_file_dialog_open(dialog, GTK_WINDOW(gtk_widget_get_root(GTK_WIDGET(button))), NULL,
                         runner_model_chosen, g_object_ref(entry));
    g_object_unref(dialog);
}

void dojo_app_runner_field(DojoApp *app, const char *key, const char *label, const char *value, int file, int enabled) {
    GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    GtkWidget *name = gtk_label_new(label);
    GtkWidget *entry = gtk_entry_new();
    gtk_widget_set_size_request(name, 285, -1);
    gtk_label_set_xalign(GTK_LABEL(name), 0);
    gtk_label_set_mnemonic_widget(GTK_LABEL(name), entry);
    gtk_widget_set_hexpand(entry, TRUE);
    gtk_editable_set_text(GTK_EDITABLE(entry), value);
    if (g_str_equal(key, "server.cpu_moe")) gtk_widget_add_css_class(entry, "runner-cpu");
    if (g_str_equal(key, "context")) gtk_widget_add_css_class(entry, "runner-context");
    if (g_str_equal(key, "model")) gtk_widget_add_css_class(entry, "runner-model");
    gtk_box_append(GTK_BOX(row), name);
    gtk_box_append(GTK_BOX(row), entry);
    g_object_set_data_full(G_OBJECT(row), "field", g_strdup(key), g_free);
    g_object_set_data(G_OBJECT(row), "entry", entry);
    gtk_widget_set_sensitive(row, enabled);
    if (file) {
        GtkWidget *choose = gtk_button_new_with_label("Browse…");
        g_signal_connect_object(choose, "clicked", G_CALLBACK(runner_browse), entry, 0);
        gtk_box_append(GTK_BOX(row), choose);
    }
    gtk_box_append(GTK_BOX(app->runner_rows), row);
}

const char *dojo_app_runner_value(DojoApp *app, const char *key) {
    for (GtkWidget *row = gtk_widget_get_first_child(app->runner_rows); row; row = gtk_widget_get_next_sibling(row)) {
        if (g_strcmp0(key, g_object_get_data(G_OBJECT(row), "field")) == 0) {
            GtkEditable *entry = g_object_get_data(G_OBJECT(row), "entry");
            return gtk_editable_get_text(entry);
        }
    }
    return NULL;
}

// ---- the card

void dojo_app_runner_card_begin(DojoApp *app, int part) {
    if (part < 0 || part > 1 || !app->runner_card[part]) return;
    if (part == 1) {
        GtkWidget *focus = gtk_window_get_focus(GTK_WINDOW(app->window));
        app->runner_refocus = app->runner_search && focus &&
            (focus == app->runner_search || gtk_widget_is_ancestor(focus, app->runner_search));
        if (app->runner_refocus) app->runner_caret = gtk_editable_get_position(GTK_EDITABLE(app->runner_search));
        app->runner_search = NULL;
        app->runner_transfers = NULL;
        app->runner_catalog = NULL;
        app->runner_diagnostics = NULL;
    }
    GtkWidget *box = app->runner_card[part];
    GtkWidget *focus = gtk_window_get_focus(GTK_WINDOW(app->window));
    if (focus && gtk_widget_is_ancestor(focus, box)) gtk_widget_grab_focus(app->runner_refresh);
    for (GtkWidget *row = gtk_widget_get_first_child(box); row; row = gtk_widget_get_first_child(box))
        gtk_box_remove(GTK_BOX(box), row);
    app->runner_card_target = box;
    app->runner_card_actions = NULL;
    app->runner_card_depth = 0;
    app->runner_card_run = NULL;
    app->runner_card_rows = 0;
}

// What is added next starts a new row of buttons, legend items or tiles.
static void runner_card_add(DojoApp *app, GtkWidget *widget) {
    gtk_box_append(GTK_BOX(app->runner_card_target), widget);
    app->runner_card_actions = NULL;
    app->runner_card_run = NULL;
}

// tone: 0 plain, 1 muted, 2 a warning, 3 a heading, 4 good, 5 a caption, 6 a title, 7 small.
static GtkWidget *runner_card_label(const char *text, int tone) {
    GtkWidget *label = gtk_label_new(text ? text : "");
    gtk_label_set_use_markup(GTK_LABEL(label), FALSE);
    gtk_label_set_xalign(GTK_LABEL(label), 0);
    gtk_label_set_wrap(GTK_LABEL(label), TRUE);
    gtk_label_set_wrap_mode(GTK_LABEL(label), PANGO_WRAP_WORD_CHAR);
    static const char *classes[] = {NULL, "dojo-muted", "dojo-note", "dojo-runner-heading", "dojo-runner-good",
                                    "dojo-runner-caption", "dojo-runner-title", "dojo-runner-small", "dojo-runner-log"};
    if (tone > 0 && tone < (int)G_N_ELEMENTS(classes)) gtk_widget_add_css_class(label, classes[tone]);
    return label;
}

void dojo_app_runner_card_line(DojoApp *app, const char *text, int tone) {
    if (!app->runner_card_target) return;
    GtkWidget *row = runner_card_label(text, tone);
    gtk_label_set_selectable(GTK_LABEL(row), TRUE);
    gtk_widget_set_hexpand(row, TRUE);
    runner_card_add(app, row);
}

// Byte updates must leave the pickers, disclosures and keyboard focus alone.
void dojo_app_runner_transfers(DojoApp *app, int create) {
    if (create) {
        app->runner_transfers = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6);
        runner_card_add(app, app->runner_transfers);
    }
    GtkWidget *box = app->runner_transfers;
    if (!box) return;
    GtkWidget *row;
    while ((row = gtk_widget_get_first_child(box))) gtk_box_remove(GTK_BOX(box), row);
    gtk_widget_set_visible(box, FALSE);
}

void dojo_app_runner_transfer(DojoApp *app, const char *title, const char *detail, double fraction) {
    if (!app->runner_transfers) return;
    GtkBox *box = GTK_BOX(app->runner_transfers);
    GtkWidget *name = runner_card_label(title, 0);
    gtk_widget_add_css_class(name, "dojo-runner-model-name");
    gtk_box_append(box, name);
    if (fraction >= 0) {
        GtkWidget *bar = gtk_progress_bar_new();
        gtk_progress_bar_set_fraction(GTK_PROGRESS_BAR(bar), fraction);
        gtk_box_append(box, bar);
    }
    gtk_box_append(box, runner_card_label(detail, 1));
    gtk_widget_set_visible(app->runner_transfers, TRUE);
}

static void runner_open_folder(GtkButton *button, gpointer data) {
    DojoApp *app = data;
    const char *path = g_object_get_data(G_OBJECT(button), "folder");
    if (!g_file_test(path, G_FILE_TEST_IS_DIR)) {
        gtk_button_set_label(button, "Folder unavailable");
        return;
    }
    GFile *folder = g_file_new_for_path(path);
    char *uri = g_file_get_uri(folder);
    gtk_show_uri(GTK_WINDOW(app->window), uri, GDK_CURRENT_TIME);
    g_free(uri);
    g_object_unref(folder);
}

void dojo_app_runner_folder(DojoApp *app, const char *id, const char *title, const char *path) {
    GtkWidget *button = gtk_button_new_with_label(title);
    gtk_widget_set_halign(button, GTK_ALIGN_START);
    gtk_widget_set_tooltip_text(button, path);
    gtk_widget_add_css_class(button, id);
    g_object_set_data_full(G_OBJECT(button), "folder", g_strdup(path), g_free);
    g_signal_connect(button, "clicked", G_CALLBACK(runner_open_folder), app);
    runner_card_add(app, button);
}

void dojo_app_runner_card_push(DojoApp *app, int kind) {
    if (!app->runner_card_target || app->runner_card_depth >= (int)G_N_ELEMENTS(app->runner_card_stack)) return;
    gboolean row = kind == 1 || kind == 3 || kind == 4;
    GtkWidget *box = gtk_box_new(row ? GTK_ORIENTATION_HORIZONTAL : GTK_ORIENTATION_VERTICAL, kind == 1 || kind == 4 ? 14 : kind == 0 ? 8 : 6);
    if (kind == 0) gtk_widget_add_css_class(box, "dojo-runner-card");
    if (kind == 1 || kind == 4) gtk_box_set_homogeneous(GTK_BOX(box), TRUE);
    if (kind == 4) g_object_set_data(G_OBJECT(box), "paired-fields", GINT_TO_POINTER(1));
    gtk_widget_set_hexpand(box, TRUE);
    if (kind == 0) gtk_widget_set_valign(box, GTK_ALIGN_START);
    runner_card_add(app, box);
    app->runner_card_stack[app->runner_card_depth++] = app->runner_card_target;
    app->runner_card_target = box;
}

// Readings may arrive several times a second. Leave the scroller and all
// model controls in place while replacing the text.
void dojo_app_runner_diagnostics(DojoApp *app, const char *text, int create) {
    if (create) {
        GtkWidget *scroll = gtk_scrolled_window_new();
        gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(scroll), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
        gtk_scrolled_window_set_min_content_height(GTK_SCROLLED_WINDOW(scroll), 190);
        GtkWidget *label = runner_card_label(text, 7);
        gtk_widget_add_css_class(label, "dojo-runner-log");
        gtk_label_set_selectable(GTK_LABEL(label), TRUE);
        gtk_label_set_yalign(GTK_LABEL(label), 0);
        gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(scroll), label);
        runner_card_add(app, scroll);
        app->runner_diagnostics = label;
    } else if (app->runner_diagnostics) {
        gtk_label_set_text(GTK_LABEL(app->runner_diagnostics), text);
    }
}

double dojo_app_runner_catalog_offset(DojoApp *app) {
    if (!app->runner_catalog) return 0;
    GtkAdjustment *v = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(app->runner_catalog));
    double *pending = g_object_get_data(G_OBJECT(v), "catalog-offset");
    if (pending) return *pending;
    return gtk_adjustment_get_value(v);
}

// GTK only knows the new list height after allocating its rows.
static void runner_catalog_allocated(GtkAdjustment *v, gpointer data) {
    if (gtk_adjustment_get_page_size(v) <= 0 || gtk_adjustment_get_upper(v) <= 0) return;
    double offset = *(double *)data;
    g_signal_handlers_disconnect_by_func(v, runner_catalog_allocated, data);
    gtk_adjustment_set_value(v, offset);
    g_object_set_data(G_OBJECT(v), "catalog-offset", NULL);
}

void dojo_app_runner_catalog(DojoApp *app, double offset, int rows) {
    if (!app->runner_card_target || app->runner_card_depth >= (int)G_N_ELEMENTS(app->runner_card_stack)) return;
    GtkWidget *scroll = gtk_scrolled_window_new();
    GtkScrolledWindow *window = GTK_SCROLLED_WINDOW(scroll);
    gtk_widget_add_css_class(scroll, "runner-card-catalog");
    gtk_scrolled_window_set_policy(window, GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
    gtk_scrolled_window_set_propagate_natural_height(window, TRUE);
    gtk_scrolled_window_set_max_content_height(window, 340);
    gtk_scrolled_window_set_min_content_height(window, MIN(5, rows) * 64);
    GtkWidget *box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4);
    gtk_scrolled_window_set_child(window, box);
    if (offset > 0) {
        GtkAdjustment *v = gtk_scrolled_window_get_vadjustment(window);
        double *wanted = g_new(double, 1);
        *wanted = offset;
        g_object_set_data_full(G_OBJECT(v), "catalog-offset", wanted, g_free);
        g_signal_connect(v, "changed", G_CALLBACK(runner_catalog_allocated), wanted);
    }
    app->runner_catalog = scroll;
    runner_card_add(app, scroll);
    app->runner_card_stack[app->runner_card_depth++] = app->runner_card_target;
    app->runner_card_target = box;
}

static void runner_details_toggled(GObject *expander, GParamSpec *spec, gpointer data) {
    ((DojoApp *)data)->runner_details_open = gtk_expander_get_expanded(GTK_EXPANDER(expander));
}

void dojo_app_runner_card_disclosure(DojoApp *app, const char *title) {
    if (!app->runner_card_target || app->runner_card_depth >= (int)G_N_ELEMENTS(app->runner_card_stack)) return;
    GtkWidget *label = runner_card_label(title, 0);
    GtkWidget *expander = gtk_expander_new(NULL);
    gtk_expander_set_label_widget(GTK_EXPANDER(expander), label);
    gtk_widget_add_css_class(expander, "runner-card-details");
    GtkWidget *box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4);
    gtk_widget_set_margin_top(box, 4);
    gtk_expander_set_child(GTK_EXPANDER(expander), box);
    gtk_expander_set_expanded(GTK_EXPANDER(expander), app->runner_details_open);
    g_signal_connect(expander, "notify::expanded", G_CALLBACK(runner_details_toggled), app);
    runner_card_add(app, expander);
    app->runner_card_stack[app->runner_card_depth++] = app->runner_card_target;
    app->runner_card_target = box;
}

// Stack the cards when equal columns cannot fit. Use the viewport's width, since a
// wide child (for example an advanced control) can make the content wider than it.
static gboolean fit_runner_cards(gpointer data) {
    GtkBox *box = GTK_BOX(data);
    int available = GPOINTER_TO_INT(g_object_get_data(G_OBJECT(box), "available-width"));
    g_object_set_data(G_OBJECT(box), "available-width", NULL);
    // Word wrapping alone would allow individual digits of a memory figure to wrap.
    int count = 0, widest = 210;
    for (GtkWidget *card = gtk_widget_get_first_child(GTK_WIDGET(box)); card; card = gtk_widget_get_next_sibling(card)) {
        int minimum;
        gtk_widget_measure(card, GTK_ORIENTATION_HORIZONTAL, -1, &minimum, NULL, NULL, NULL);
        widest = MAX(widest, minimum);
        count++;
    }
    // The setup panel shares a row with the local models. Break its fields
    // into a column before they could force either panel off the viewport.
    if (g_object_get_data(G_OBJECT(box), "paired-fields")) available = (available - 14) / 2 - 34;
    else if (count == 2) widest = MAX(widest, 380);
    gboolean across = widest * count + gtk_box_get_spacing(box) * (count - 1) <= available;
    gtk_orientable_set_orientation(GTK_ORIENTABLE(box), across ? GTK_ORIENTATION_HORIZONTAL : GTK_ORIENTATION_VERTICAL);
    gtk_box_set_homogeneous(box, across);
    return G_SOURCE_REMOVE;
}

static void runner_width_changed(GtkAdjustment *width, GParamSpec *spec, GtkBox *box) {
    int available = gtk_adjustment_get_page_size(width);
    if (!available) return;
    // The viewport reports its size during allocation. Change layout after that pass.
    if (!g_object_get_data(G_OBJECT(box), "available-width"))
        g_idle_add_full(G_PRIORITY_HIGH_IDLE, fit_runner_cards, g_object_ref(box), g_object_unref);
    g_object_set_data(G_OBJECT(box), "available-width", GINT_TO_POINTER(available));
}

void dojo_app_runner_card_pop(DojoApp *app) {
    if (app->runner_card_depth <= 0) return;
    GtkBox *box = GTK_BOX(app->runner_card_target);
    if (gtk_box_get_homogeneous(box)) {
        g_signal_connect_object(app->runner_width, "notify::page-size", G_CALLBACK(runner_width_changed), box, 0);
        runner_width_changed(app->runner_width, NULL, box);
    }
    app->runner_card_target = app->runner_card_stack[--app->runner_card_depth];
    app->runner_card_actions = NULL;
    app->runner_card_run = NULL;
}

// A model is the same cube in the header and in the local list.
static void draw_model(GtkDrawingArea *area, cairo_t *cr, int w, int h, gpointer data) {
    if (gtk_widget_has_css_class(GTK_WIDGET(area), "selected")) cairo_set_source_rgb(cr, 1, 1, 1);
    else palette_ink(cr, data, "accent", 1);
    cairo_translate(cr, w * 0.5, h * 0.5);
    cairo_scale(cr, w / 36., h / 36.);
    cairo_set_line_width(cr, 1.6);
    cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND);
    cairo_move_to(cr, 0, -10);
    cairo_line_to(cr, 9, -5); cairo_line_to(cr, 9, 5);
    cairo_line_to(cr, 0, 10); cairo_line_to(cr, -9, 5); cairo_line_to(cr, -9, -5);
    cairo_close_path(cr);
    cairo_move_to(cr, -9, -5); cairo_line_to(cr, 0, 0); cairo_line_to(cr, 9, -5);
    cairo_move_to(cr, 0, 0); cairo_line_to(cr, 0, 10);
    cairo_stroke(cr);
}

static GtkWidget *model_symbol(DojoApp *app, int size, gboolean selected) {
    GtkWidget *symbol = gtk_drawing_area_new();
    gtk_widget_set_size_request(symbol, size, size);
    gtk_widget_set_valign(symbol, GTK_ALIGN_CENTER);
    gtk_widget_add_css_class(symbol, "dojo-runner-symbol");
    if (selected) gtk_widget_add_css_class(symbol, "selected");
    gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(symbol), draw_model, app, NULL);
    return symbol;
}

void dojo_app_runner_card_heading(DojoApp *app, const char *text, const char *aside, int tone, int aside_tone) {
    if (!app->runner_card_target) return;
    GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    const char *icon = NULL;
    if (g_str_equal(text, "MODEL SETUP")) icon = "preferences-system-symbolic";
    else if (g_str_equal(text, "LOCAL MODELS")) icon = "view-list-symbolic";
    else if (g_str_equal(text, "Disk")) icon = "drive-harddisk-symbolic";
    else if (g_str_has_prefix(text, "VRAM")) icon = "video-display-symbolic";
    else if (g_str_equal(text, "RAM")) icon = "media-flash-symbolic";
    if (icon && gtk_icon_theme_has_icon(gtk_icon_theme_get_for_display(gtk_widget_get_display(app->window)), icon)) {
        GtkWidget *image = gtk_image_new_from_icon_name(icon);
        gtk_widget_add_css_class(image, "dojo-muted");
        gtk_box_append(GTK_BOX(row), image);
    }
    GtkWidget *name = runner_card_label(text, tone);
    gtk_widget_set_hexpand(name, TRUE);
    gtk_box_append(GTK_BOX(row), name);
    if (aside && *aside) {
        GtkWidget *right = runner_card_label(aside, aside_tone);
        gtk_label_set_xalign(GTK_LABEL(right), 1);
        gtk_widget_add_css_class(right, "dojo-runner-aside");
        gtk_box_append(GTK_BOX(row), right);
    }
    runner_card_add(app, row);
}

void dojo_app_runner_card_title(DojoApp *app, const char *title, const char *state, int mood, const char *detail) {
    GtkBox *heading = GTK_BOX(app->runner_heading);
    GtkWidget *old;
    while ((old = gtk_widget_get_first_child(app->runner_heading))) gtk_box_remove(heading, old);
    GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
    gtk_box_append(GTK_BOX(row), runner_card_label(title, 6));
    if (state && *state) {
        GtkWidget *pill = gtk_label_new(state);
        gtk_label_set_use_markup(GTK_LABEL(pill), FALSE);
        gtk_widget_add_css_class(pill, "dojo-runner-pill");
        if (mood == 1) gtk_widget_add_css_class(pill, "muted");
        if (mood == 2) gtk_widget_add_css_class(pill, "warn");
        gtk_widget_set_valign(pill, GTK_ALIGN_CENTER);
        gtk_box_append(GTK_BOX(row), pill);
    }
    gtk_box_append(heading, row);
    gtk_box_append(heading, runner_card_label(detail, 1));
}

void dojo_app_runner_card_figure(DojoApp *app, const char *figure, const char *unit) {
    if (!app->runner_card_target) return;
    GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4);
    GtkWidget *big = runner_card_label(figure, 0);
    gtk_widget_add_css_class(big, "dojo-runner-figure");
    gtk_widget_set_valign(big, GTK_ALIGN_BASELINE_FILL);
    GtkWidget *small = runner_card_label(unit, 1);
    gtk_label_set_wrap(GTK_LABEL(small), FALSE);
    gtk_widget_set_valign(small, GTK_ALIGN_BASELINE_FILL);
    gtk_box_append(GTK_BOX(row), big);
    gtk_box_append(GTK_BOX(row), small);
    runner_card_add(app, row);
}

typedef struct {
    DojoApp *app;
    int count;
    int parts[4];
    double fractions[4];
    double estimate;
    int fits, drawn;
} RunnerCardMeter;

// Measured use from the left: Runner's share in the accent, the rest in the rule colour, on a track of the line
// colour. Runner's estimate for the choice is a dashed outline from where the use ends, in the warning colour when
// Runner's fit says it does not fit, with a mark at the end when it runs past it. No numbers: a dashed empty track.
static void draw_runner_card_meter(GtkDrawingArea *area, cairo_t *cr, int w, int h, gpointer data) {
    const RunnerCardMeter *m = data;
    double r = h / 2.0;
    cairo_new_sub_path(cr);
    cairo_arc(cr, r, r, r, G_PI / 2, 3 * G_PI / 2);
    cairo_arc(cr, w - r, r, r, 3 * G_PI / 2, G_PI / 2);
    cairo_close_path(cr);
    if (!m->drawn) {
        static const double dash[] = {3, 3};
        palette_ink(cr, m->app, "rule", 1);
        cairo_set_dash(cr, dash, 2, 0);
        cairo_set_line_width(cr, 1);
        cairo_stroke(cr);
        return;
    }
    palette_ink(cr, m->app, "line", 1);
    cairo_fill_preserve(cr);
    cairo_clip(cr);
    double x = 0;
    for (int i = 0; i < m->count; i++) {
        double f = m->fractions[i] < 0 ? 0 : m->fractions[i];
        double width = w * f;
        if (x + width > w) width = w - x;
        palette_ink(cr, m->app, m->parts[i] == 0 ? "accent" : "rule", 1);
        cairo_rectangle(cr, x, 0, width, h);
        cairo_fill(cr);
        x += width;
    }
    if (m->estimate >= 0) {
        static const double dash[] = {4, 2};
        double width = w * m->estimate, end = x + width > w ? w : x + width;
        palette_ink(cr, m->app, m->fits ? "accent" : "warning", 1);
        cairo_set_dash(cr, dash, 2, 0);
        cairo_set_line_width(cr, 1.5);
        cairo_rectangle(cr, x + 0.75, 0.75, end - x - 1.5 > 1 ? end - x - 1.5 : 1, h - 1.5);
        cairo_stroke(cr);
        if (x + width > w) {
            cairo_set_dash(cr, NULL, 0, 0);
            palette_ink(cr, m->app, "warning", 1);
            cairo_rectangle(cr, w - 3, 0, 3, h);
            cairo_fill(cr);
        }
    }
}

void dojo_app_runner_card_meter(DojoApp *app, const int *parts, const double *fractions, int count, double estimate, int fits, int drawn) {
    if (!app->runner_card_target) return;
    RunnerCardMeter *m = g_new0(RunnerCardMeter, 1);
    m->app = app;
    m->count = count < 0 ? 0 : count > 4 ? 4 : count;
    for (int i = 0; i < m->count; i++) {
        m->parts[i] = parts[i];
        m->fractions[i] = fractions[i];
    }
    m->estimate = estimate;
    m->fits = fits;
    m->drawn = drawn;
    GtkWidget *drawing = gtk_drawing_area_new();
    gtk_drawing_area_set_content_height(GTK_DRAWING_AREA(drawing), 10);
    gtk_widget_set_hexpand(drawing, TRUE);
    gtk_widget_set_margin_top(drawing, 4);
    gtk_widget_set_margin_bottom(drawing, 4);
    gtk_widget_add_css_class(drawing, "runner-card-meter");
    gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(drawing), draw_runner_card_meter, m, g_free);
    runner_card_add(app, drawing);
}

// A run of small things side by side: legend items (kind 1) or tiles (kind 2).
static GtkWidget *runner_card_run(DojoApp *app, int kind) {
    if (!app->runner_card_run || app->runner_card_run_kind != kind) {
        GtkWidget *run = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, kind == 2 ? 10 : 14);
        if (kind == 2) gtk_box_set_homogeneous(GTK_BOX(run), TRUE);
        runner_card_add(app, run);
        app->runner_card_run = run;
        app->runner_card_run_kind = kind;
    }
    return app->runner_card_run;
}

void dojo_app_runner_card_legend(DojoApp *app, int part, const char *text) {
    if (!app->runner_card_target) return;
    GtkWidget *run = runner_card_run(app, 1);
    GtkWidget *item = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 5);
    GtkWidget *dot = gtk_label_new("\u25CF");
    gtk_widget_add_css_class(dot, "dojo-runner-dot");
    gtk_widget_add_css_class(dot, part == 0 ? "runner" : part == 1 ? "other" : "used");
    gtk_widget_add_css_class(dot, "dojo-runner-small");
    gtk_box_append(GTK_BOX(item), dot);
    gtk_box_append(GTK_BOX(item), runner_card_label(text, 7));
    gtk_box_append(GTK_BOX(run), item);
}

void dojo_app_runner_card_tile(DojoApp *app, const char *title, const char *figure) {
    if (!app->runner_card_target) return;
    GtkWidget *run = runner_card_run(app, 2);
    GtkWidget *tile = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2);
    gtk_widget_add_css_class(tile, "dojo-runner-tile");
    gtk_box_append(GTK_BOX(tile), runner_card_label(title, 1));
    GtkWidget *big = runner_card_label(figure, 0);
    gtk_widget_add_css_class(big, "dojo-runner-tile-figure");
    gtk_box_append(GTK_BOX(tile), big);
    gtk_box_append(GTK_BOX(run), tile);
}

typedef struct {
    double runner, other, estimate;
    int fits, drawn;
} RunnerCardBar;

// Measured use is filled: Runner's share teal, the rest grey. Runner's estimate for the choice is an outline from
// where the use ends, coral when Runner's fit says it does not fit, with a mark at the end when it runs past it. A
// pool with no numbers is an empty, dashed track.
static void draw_runner_card_bar(GtkDrawingArea *area, cairo_t *cr, int w, int h, gpointer data) {
    const RunnerCardBar *bar = data;
    cairo_set_source_rgba(cr, 0.50, 0.55, 0.62, 0.18);
    cairo_rectangle(cr, 0, 0, w, h);
    cairo_fill(cr);
    if (!bar->drawn) {
        static const double dash[] = {3, 3};
        cairo_set_source_rgba(cr, 0.32, 0.30, 0.27, 0.6);
        cairo_set_dash(cr, dash, 2, 0);
        cairo_set_line_width(cr, 1);
        cairo_rectangle(cr, 0.5, 0.5, w - 1, h - 1);
        cairo_stroke(cr);
        return;
    }
    double clamp_runner = bar->runner < 0 ? 0 : bar->runner > 1 ? 1 : bar->runner;
    double clamp_other = bar->other < 0 ? 0 : bar->other > 1 - clamp_runner ? 1 - clamp_runner : bar->other;
    double a = w * clamp_runner, b = w * clamp_other;
    cairo_set_source_rgb(cr, 0.08, 0.63, 0.56);
    cairo_rectangle(cr, 0, 0, a, h);
    cairo_fill(cr);
    cairo_set_source_rgb(cr, 0.48, 0.52, 0.60);
    cairo_rectangle(cr, a, 0, b, h);
    cairo_fill(cr);
    if (bar->estimate >= 0) {
        static const double dash[] = {4, 2};
        double x = a + b, width = w * bar->estimate, end = x + width;
        if (end > w) end = w;
        if (bar->fits) cairo_set_source_rgb(cr, 0.04, 0.37, 0.33);
        else cairo_set_source_rgb(cr, 1.0, 0.48, 0.36);
        cairo_set_dash(cr, dash, 2, 0);
        cairo_set_line_width(cr, 1.5);
        cairo_rectangle(cr, x + 0.75, 0.75, (end - x) - 1.5 > 1 ? (end - x) - 1.5 : 1, h - 1.5);
        cairo_stroke(cr);
        if (x + width > w) {
            cairo_set_dash(cr, NULL, 0, 0);
            cairo_set_source_rgb(cr, 1.0, 0.48, 0.36);
            cairo_rectangle(cr, w - 3, 0, 3, h);
            cairo_fill(cr);
        }
    }
}

void dojo_app_runner_card_bar(DojoApp *app, double runner, double other, double estimate, int estimate_fits, int drawn) {
    if (!app->runner_card_target) return;
    RunnerCardBar *bar = g_new(RunnerCardBar, 1);
    *bar = (RunnerCardBar){ runner, other, estimate, estimate_fits, drawn };
    GtkWidget *drawing = gtk_drawing_area_new();
    gtk_drawing_area_set_content_height(GTK_DRAWING_AREA(drawing), 12);
    gtk_widget_add_css_class(drawing, "runner-card-bar");
    gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(drawing), draw_runner_card_bar, bar, g_free);
    runner_card_add(app, drawing);
}

typedef struct {
    DojoApp *app;
    char *key;
    char *id;
} RunnerCardChoice;

static gboolean runner_choice_later(gpointer data) {
    RunnerCardChoice *choice = data;
    if (choice->app->cb.runner_choice) choice->app->cb.runner_choice(choice->app->cb.ctx, choice->key, choice->id);
    g_free(choice->key);
    g_free(choice->id);
    g_free(choice);
    return G_SOURCE_REMOVE;
}

// Told after the list has closed, from the main loop: the answer redraws the part this list is in.
static void runner_choice_changed(GObject *object, GParamSpec *spec, gpointer data) {
    DojoApp *app = data;
    char **ids = g_object_get_data(object, "ids");
    guint at = gtk_drop_down_get_selected(GTK_DROP_DOWN(object));
    if (!ids || at == GTK_INVALID_LIST_POSITION || at >= g_strv_length(ids)) return;
    RunnerCardChoice *choice = g_new(RunnerCardChoice, 1);
    *choice = (RunnerCardChoice){ app, g_strdup(g_object_get_data(object, "key")), g_strdup(ids[at]) };
    g_idle_add(runner_choice_later, choice);
}

// Keep the full label in the popup, but let the closed field
// shrink even for long quantized filenames and translated fit descriptions.
static void choice_label(GtkSignalListItemFactory *factory, GtkListItem *item, gpointer data) {
    GtkStringObject *value = GTK_STRING_OBJECT(gtk_list_item_get_item(item));
    const char *text = gtk_string_object_get_string(value);
    GtkWidget *label = gtk_label_new(text);
    gtk_label_set_xalign(GTK_LABEL(label), 0);
    gtk_label_set_ellipsize(GTK_LABEL(label), PANGO_ELLIPSIZE_END);
    gtk_list_item_set_child(item, label);
}

static void runner_search_changed(GtkSearchEntry *entry, gpointer data) {
    RunnerCardChoice *choice = g_new(RunnerCardChoice, 1);
    *choice = (RunnerCardChoice){ data, g_strdup("search"), g_strdup(gtk_editable_get_text(GTK_EDITABLE(entry))) };
    g_idle_add(runner_choice_later, choice);
}

static void runner_search_clear(GtkSearchEntry *entry, gpointer data) {
    gtk_editable_set_text(GTK_EDITABLE(entry), "");
}

void dojo_app_runner_search(DojoApp *app, const char *query) {
    GtkWidget *entry = gtk_search_entry_new();
    app->runner_search = entry;
    g_object_set(entry, "placeholder-text", "Search models or publishers", NULL);
    gtk_widget_add_css_class(entry, "runner-card-search");
    gtk_editable_set_text(GTK_EDITABLE(entry), query);
    runner_card_add(app, entry);
    if (app->runner_refocus) {
        gtk_widget_grab_focus(entry);
        gtk_editable_set_position(GTK_EDITABLE(entry), app->runner_caret);
    }
    // GtkSearchEntry schedules search-changed even for initial text. Ignore
    // that notification so restoring the field never starts a redraw loop.
    g_signal_connect(entry, "search-changed", G_CALLBACK(runner_search_changed), app);
    g_signal_connect(entry, "stop-search", G_CALLBACK(runner_search_clear), NULL);
}

void dojo_app_runner_selection(DojoApp *app, const char *text) {
    GtkWidget *label = runner_card_label(text, 0);
    gtk_widget_add_css_class(label, "runner-card-model");
    gtk_widget_set_vexpand(label, TRUE);
    gtk_widget_set_valign(label, GTK_ALIGN_CENTER);
    gtk_label_set_selectable(GTK_LABEL(label), TRUE);
    runner_card_add(app, label);
}

static void runner_family_clicked(GtkButton *button, gpointer data) {
    RunnerCardChoice *choice = g_new(RunnerCardChoice, 1);
    *choice = (RunnerCardChoice){ data, g_strdup(g_object_get_data(G_OBJECT(button), "key")), g_strdup(g_object_get_data(G_OBJECT(button), "id")) };
    g_idle_add(runner_choice_later, choice);
}

void dojo_app_runner_card_choice(DojoApp *app, const char *key, const char *label, const char *const *ids,
                                 const char *const *titles, int count, int selected) {
    if (!app->runner_card_target || count <= 0) return;
    if (g_str_equal(key, "family") || g_str_equal(key, "tab")) {
        GtkWidget *group = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
        gtk_widget_add_css_class(group, "linked");
        gtk_box_set_homogeneous(GTK_BOX(group), TRUE);
        for (int i = 0; i < count; ++i) {
            GtkWidget *option = gtk_button_new_with_label(titles[i]);
            if (i == selected) gtk_widget_add_css_class(option, "dojo-runner-primary");
            char *css = g_strconcat("runner-card-", ids[i], NULL);
            gtk_widget_add_css_class(option, css);
            g_free(css);
            g_object_set_data_full(G_OBJECT(option), "id", g_strdup(ids[i]), g_free);
            g_object_set_data_full(G_OBJECT(option), "key", g_strdup(key), g_free);
            g_signal_connect(option, "clicked", G_CALLBACK(runner_family_clicked), app);
            gtk_box_append(GTK_BOX(group), option);
        }
        runner_card_add(app, group);
        return;
    }
    GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    GtkWidget *name = gtk_label_new(label);
    gtk_widget_set_size_request(name, 80, -1);
    gtk_label_set_xalign(GTK_LABEL(name), 0);
    gtk_widget_set_visible(name, label && *label);
    GtkStringList *list = gtk_string_list_new(NULL);
    char **kept = g_new0(char *, count + 1);
    for (int i = 0; i < count; i++) {
        gtk_string_list_append(list, titles[i] ? titles[i] : "");
        kept[i] = g_strdup(ids[i] ? ids[i] : "");
    }
    GtkWidget *drop = gtk_drop_down_new(G_LIST_MODEL(list), NULL);
    gtk_drop_down_set_list_factory(GTK_DROP_DOWN(drop), gtk_drop_down_get_factory(GTK_DROP_DOWN(drop)));
    GtkListItemFactory *field = gtk_signal_list_item_factory_new();
    g_signal_connect(field, "bind", G_CALLBACK(choice_label), NULL);
    gtk_drop_down_set_factory(GTK_DROP_DOWN(drop), field);
    g_object_unref(field);
    gtk_widget_set_hexpand(drop, TRUE);
    char *css = g_strdup_printf("runner-%s-choice", key);
    gtk_widget_add_css_class(drop, css);
    g_free(css);
    gtk_drop_down_set_selected(GTK_DROP_DOWN(drop), selected >= 0 && selected < count ? (guint)selected : GTK_INVALID_LIST_POSITION);
    g_object_set_data_full(G_OBJECT(drop), "ids", kept, (GDestroyNotify)g_strfreev);
    g_object_set_data_full(G_OBJECT(drop), "key", g_strdup(key), g_free);
    gtk_label_set_mnemonic_widget(GTK_LABEL(name), drop);
    g_signal_connect(drop, "notify::selected", G_CALLBACK(runner_choice_changed), app);
    gtk_box_append(GTK_BOX(row), name);
    gtk_box_append(GTK_BOX(row), drop);
    runner_card_add(app, row);
}

static void runner_model_clicked(GtkButton *button, gpointer data) {
    DojoApp *app = data;
    const char *id = g_object_get_data(G_OBJECT(button), "id");
    if (!id) return;
    RunnerCardChoice *choice = g_new(RunnerCardChoice, 1);
    *choice = (RunnerCardChoice){ app, g_strdup("model"), g_strdup(id) };
    g_idle_add(runner_choice_later, choice);
}

void dojo_app_runner_card_model(DojoApp *app, const char *id, const char *title, const char *detail, const char *size,
                                int selected, int mood) {
    if (!app->runner_card_target) return;
    GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
    gtk_box_append(GTK_BOX(row), model_symbol(app, 36, selected));
    GtkWidget *words = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2);
    gtk_widget_set_hexpand(words, TRUE);
    GtkWidget *name = runner_card_label(title, 0);
    gtk_widget_add_css_class(name, "dojo-runner-model-name");
    gtk_box_append(GTK_BOX(words), name);
    GtkWidget *more = runner_card_label(detail, mood == 2 ? 2 : 1);
    gtk_widget_add_css_class(more, "dojo-runner-small");
    gtk_box_append(GTK_BOX(words), more);
    gtk_box_append(GTK_BOX(row), words);
    GtkWidget *bytes = runner_card_label(size, 1);
    gtk_label_set_wrap(GTK_LABEL(bytes), FALSE);
    gtk_widget_add_css_class(bytes, "dojo-runner-small");
    gtk_widget_set_valign(bytes, GTK_ALIGN_CENTER);
    gtk_box_append(GTK_BOX(row), bytes);
    GtkWidget *mark = gtk_label_new(selected ? "\u2713" : "\u2192");
    gtk_widget_add_css_class(mark, selected ? "dojo-runner-good" : "dojo-muted");
    gtk_widget_set_valign(mark, GTK_ALIGN_CENTER);
    gtk_box_append(GTK_BOX(row), mark);
    GtkWidget *button = gtk_button_new();
    gtk_button_set_child(GTK_BUTTON(button), row);
    gtk_widget_add_css_class(button, "dojo-runner-model");
    if (selected) gtk_widget_add_css_class(button, "selected");
    char *css = g_strdup_printf("runner-card-row%d", app->runner_card_rows++);
    gtk_widget_add_css_class(button, css);
    g_free(css);
    g_object_set_data_full(G_OBJECT(button), "id", g_strdup(id), g_free);
    g_signal_connect(button, "clicked", G_CALLBACK(runner_model_clicked), app);
    runner_card_add(app, button);
}

static void runner_file_response(GtkNativeDialog *dialog, int response, gpointer data) {
    if (response == GTK_RESPONSE_ACCEPT) {
        GFile *file = gtk_file_chooser_get_file(GTK_FILE_CHOOSER(dialog));
        char *path = file ? g_file_get_path(file) : NULL;
        if (path) {
            RunnerCardChoice *choice = g_new(RunnerCardChoice, 1);
            *choice = (RunnerCardChoice){ data, g_strdup("import"), path };
            g_idle_add(runner_choice_later, choice);
        }
        g_clear_object(&file);
    }
    g_object_unref(dialog);
}

static void runner_card_clicked(GtkButton *button, gpointer data) {
    DojoApp *app = data;
    const char *id = g_object_get_data(G_OBJECT(button), "id");
    if (id && g_str_equal(id, "import")) {
        GtkFileChooserNative *chooser = gtk_file_chooser_native_new("Link GGUF in place", GTK_WINDOW(app->window),
                                                                   GTK_FILE_CHOOSER_ACTION_OPEN, "Link file", "Cancel");
        GtkFileFilter *filter = gtk_file_filter_new();
        gtk_file_filter_add_suffix(filter, "gguf");
        gtk_file_chooser_add_filter(GTK_FILE_CHOOSER(chooser), filter);
        gtk_native_dialog_set_modal(GTK_NATIVE_DIALOG(chooser), TRUE);
        g_signal_connect(chooser, "response", G_CALLBACK(runner_file_response), app);
        gtk_native_dialog_show(GTK_NATIVE_DIALOG(chooser));
        return;
    }
    if (id && app->cb.runner_card_action) app->cb.runner_card_action(app->cb.ctx, id);
}

void dojo_app_runner_card_action(DojoApp *app, const char *id, const char *title, int enabled) {
    if (!app->runner_card_target) return;
    gboolean transport = g_str_equal(id, "play") || g_str_equal(id, "pause");
    if (transport && g_str_equal(id, "play")) {
        GtkWidget *old;
        while ((old = gtk_widget_get_first_child(app->runner_playback))) gtk_box_remove(GTK_BOX(app->runner_playback), old);
    }
    if (!transport && !app->runner_card_actions) {
        GtkWidget *actions = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
        runner_card_add(app, actions);
        app->runner_card_actions = actions;
    }
    gboolean cuda = g_str_equal(id, "cudaOn") || g_str_equal(id, "cudaOff");
    GtkWidget *button = cuda ? gtk_check_button_new_with_label(title) : gtk_button_new_with_label(title);
    if (cuda) gtk_check_button_set_active(GTK_CHECK_BUTTON(button), g_str_equal(id, "cudaOff"));
    char *css = g_strconcat("runner-card-", g_str_has_prefix(id, "cancel:") ? "cancelDownload" : id, NULL);
    gtk_widget_add_css_class(button, css);
    g_free(css);
    // The main button of the model setup: Set as default model, Start Primary, or Loaded.
    if (g_str_equal(id, "run") || g_str_equal(id, "download") || g_str_equal(id, "checkOnline") ||
        g_str_equal(id, "start") || g_str_equal(id, "loaded") || (g_str_equal(id, "save") && app->runner_card_depth > 3)) gtk_widget_add_css_class(button, "dojo-runner-primary");
    g_object_set_data_full(G_OBJECT(button), "id", g_strdup(id), g_free);
    gtk_widget_set_sensitive(button, enabled);
    g_signal_connect(button, cuda ? "toggled" : "clicked", G_CALLBACK(runner_card_clicked), app);
    if (transport) {
        gtk_widget_set_tooltip_text(button, g_str_equal(id, "play") ? "Resume the paused server or start Primary" :
            "Wait for pending requests and release memory until Play");
    }
    gtk_box_append(GTK_BOX(transport ? app->runner_playback : app->runner_card_actions), button);
}

void dojo_app_runner_advanced(DojoApp *app, int open) {
    if (app->runner_advanced) gtk_expander_set_expanded(GTK_EXPANDER(app->runner_advanced), open);
}

int dojo_app_runner_advanced_open(DojoApp *app) {
    return app->runner_advanced && gtk_expander_get_expanded(GTK_EXPANDER(app->runner_advanced));
}

static void runner_action_clicked(GtkButton *button, gpointer data) {
    DojoApp *app = data;
    int group = GPOINTER_TO_INT(g_object_get_data(G_OBJECT(button), "group"));
    int action = GPOINTER_TO_INT(g_object_get_data(G_OBJECT(button), "action"));
    if (app->cb.runner_manage) app->cb.runner_manage(app->cb.ctx, group, action);
}

void dojo_app_runner_action(DojoApp *app, const char *title, int group, int action) {
    if (!app->runner_rows) return;
    if (action <= 0) {
        app->runner_actions = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
        gtk_widget_set_margin_bottom(app->runner_actions, 10);
        gtk_box_append(GTK_BOX(app->runner_rows), app->runner_actions);
    }
    if (!app->runner_actions) return;
    GtkWidget *button = gtk_button_new_with_label(title);
    gtk_widget_add_css_class(button, group == -1 ? "runner-manage" : group == -2 ? "runner-start-primary" : "runner-choice");
    if (g_str_equal(title, "Review switch")) gtk_widget_add_css_class(button, "runner-switch");
    if (g_str_equal(title, "Review")) gtk_widget_add_css_class(button, "runner-review");
    if (g_str_equal(title, "Switch when they are idle")) gtk_widget_add_css_class(button, "runner-switch-confirm");
    if (g_str_equal(title, "View loaded settings")) gtk_widget_add_css_class(button, "runner-settings");
    if (g_str_equal(title, "View recent requests")) gtk_widget_add_css_class(button, "runner-history");
    if (g_str_equal(title, "Details")) gtk_widget_add_css_class(button, "runner-details");
    if (g_str_equal(title, "Manage Runner versions")) gtk_widget_add_css_class(button, "runner-versions");
    if (g_str_equal(title, "Download model")) gtk_widget_add_css_class(button, "runner-download");
    if (g_str_equal(title, "Check model headers")) gtk_widget_add_css_class(button, "runner-headers");
    if (g_str_equal(title, "Check a Hugging Face model")) gtk_widget_add_css_class(button, "runner-hub");
    if (g_str_has_prefix(title, "Install ")) gtk_widget_add_css_class(button, "runner-install");
    if (g_str_equal(title, "Monitor live usage")) gtk_widget_add_css_class(button, "runner-live");
    if (g_str_equal(title, "Edit profile")) gtk_widget_add_css_class(button, "runner-edit");
    if (g_str_equal(title, "More")) gtk_widget_add_css_class(button, "runner-more");
    if (g_str_equal(title, "Back")) gtk_widget_add_css_class(button, "runner-back");
    if (g_str_equal(title, "Check options")) gtk_widget_add_css_class(button, "runner-options");
    if (g_str_equal(title, "Save profile")) gtk_widget_add_css_class(button, "runner-save");
    if (group == -1) gtk_widget_set_tooltip_text(button, "Connect to the local supervisor, starting it if needed");
    if (group == -2) gtk_widget_set_tooltip_text(button, "Start the model set up for Primary, through the local supervisor");
    g_object_set_data(G_OBJECT(button), "group", GINT_TO_POINTER(group));
    g_object_set_data(G_OBJECT(button), "action", GINT_TO_POINTER(action));
    g_signal_connect(button, "clicked", G_CALLBACK(runner_action_clicked), app);
    gtk_box_append(GTK_BOX(app->runner_actions), button);
}

static GtkWidget *test_find_class(GtkWidget *widget, const char *css_class) {
    if (!gtk_widget_get_mapped(widget)) return NULL;
    if ((GTK_IS_BUTTON(widget) || GTK_IS_CHECK_BUTTON(widget) || GTK_IS_ENTRY(widget) || GTK_IS_LABEL(widget) || GTK_IS_SEARCH_ENTRY(widget) || GTK_IS_DROP_DOWN(widget) || GTK_IS_EXPANDER(widget))
        && gtk_widget_has_css_class(widget, css_class)) return widget;
    for (GtkWidget *child = gtk_widget_get_first_child(widget); child; child = gtk_widget_get_next_sibling(child)) {
        GtkWidget *found = test_find_class(child, css_class);
        if (found) return found;
    }
    return NULL;
}

int dojo_app_test_place(DojoApp *app, const char *what, double *x, double *y) {
    GtkWidget *widget = NULL;
    if (!app->window) return 0;
    if (g_strcmp0(what, "panesTab") == 0) widget = app->panes_tab;
    else if (g_strcmp0(what, "appearance") == 0) widget = app->appearance;
    else if (g_strcmp0(what, "themeSystem") == 0) widget = app->choices[0];
    else if (g_strcmp0(what, "themeLight") == 0) widget = app->choices[1];
    else if (g_strcmp0(what, "themeDark") == 0) widget = app->choices[2];
    else if (g_strcmp0(what, "issue") == 0) widget = test_find_class(app->tabs, "dojo-issue");
    else if (g_strcmp0(what, "planTab") == 0) widget = app->plan_tab;
    else if (g_strcmp0(what, "runnerTab") == 0) widget = app->runner_tab;
    else if (g_strcmp0(what, "runnerManage") == 0 && app->runner_rows) widget = test_find_class(app->runner_rows, "runner-manage");
    else if (g_strcmp0(what, "runnerSwitch") == 0 && app->runner_rows) widget = test_find_class(app->runner_rows, "runner-switch");
    else if (g_strcmp0(what, "runnerReview") == 0 && app->runner_rows) widget = test_find_class(app->runner_rows, "runner-review");
    else if (g_strcmp0(what, "runnerSwitchConfirm") == 0 && app->runner_rows) widget = test_find_class(app->runner_rows, "runner-switch-confirm");
    else if (g_strcmp0(what, "runnerSettings") == 0 && app->runner_rows) widget = test_find_class(app->runner_rows, "runner-settings");
    else if (g_strcmp0(what, "runnerHistory") == 0 && app->runner_rows) widget = test_find_class(app->runner_rows, "runner-history");
    else if (g_strcmp0(what, "runnerDetails") == 0 && app->runner_rows) widget = test_find_class(app->runner_rows, "runner-details");
    else if (g_strcmp0(what, "runnerVersions") == 0 && app->runner_rows) widget = test_find_class(app->runner_rows, "runner-versions");
    else if (g_strcmp0(what, "runnerDownload") == 0 && app->runner_rows) widget = test_find_class(app->runner_rows, "runner-download");
    else if (g_strcmp0(what, "runnerHeaders") == 0 && app->runner_rows) widget = test_find_class(app->runner_rows, "runner-headers");
    else if (g_strcmp0(what, "runnerModel") == 0 && app->runner_rows) widget = test_find_class(app->runner_rows, "runner-model");
    else if (g_strcmp0(what, "runnerHub") == 0 && app->runner_rows) widget = test_find_class(app->runner_rows, "runner-hub");
    else if (g_strcmp0(what, "runnerInstall") == 0 && app->runner_rows) widget = test_find_class(app->runner_rows, "runner-install");
    else if (g_strcmp0(what, "runnerLive") == 0 && app->runner_rows) widget = test_find_class(app->runner_rows, "runner-live");
    else if (g_strcmp0(what, "runnerEdit") == 0 && app->runner_rows) widget = test_find_class(app->runner_rows, "runner-edit");
    else if (g_strcmp0(what, "runnerContext") == 0 && app->runner_rows) widget = test_find_class(app->runner_rows, "runner-context");
    else if (g_strcmp0(what, "runnerMore") == 0 && app->runner_rows) widget = test_find_class(app->runner_rows, "runner-more");
    else if (g_strcmp0(what, "runnerBack") == 0 && app->runner_rows) widget = test_find_class(app->runner_rows, "runner-back");
    else if (g_strcmp0(what, "runnerOptions") == 0 && app->runner_rows) widget = test_find_class(app->runner_rows, "runner-options");
    else if (g_strcmp0(what, "runnerCPU") == 0 && app->runner_rows) widget = test_find_class(app->runner_rows, "runner-cpu");
    else if (g_strcmp0(what, "runnerSave") == 0 && app->runner_rows) widget = test_find_class(app->runner_rows, "runner-save");
    else if (g_strcmp0(what, "runnerChoice") == 0 && app->runner_rows) widget = test_find_class(app->runner_rows, "runner-choice");
    else if (g_strcmp0(what, "runnerRefresh") == 0) widget = app->runner_refresh;
    else if (g_strcmp0(what, "runnerAdvanced") == 0 && app->runner_advanced) widget = gtk_expander_get_label_widget(GTK_EXPANDER(app->runner_advanced));
    else if (g_strcmp0(what, "runnerCard:catalog") == 0) widget = app->runner_catalog;
    else if (g_strcmp0(what, "runnerCard:details") == 0 && app->runner_card[1]) {
        GtkWidget *row = test_find_class(app->runner_card[1], "runner-card-details");
        widget = row ? gtk_expander_get_label_widget(GTK_EXPANDER(row)) : NULL;
    }
    else if (g_str_has_prefix(what, "runnerCard:") && app->runner_card[0]) {
        // "runnerCard:<id>": a button of the card, or its "model" or "context" list.
        const char *id = what + strlen("runnerCard:");
        char *css = g_str_equal(id, "variant") || g_str_equal(id, "onlineContext") || g_str_equal(id, "context") || g_str_equal(id, "order") ? g_strconcat("runner-", id, "-choice", NULL)
                                                                           : g_strconcat("runner-card-", id, NULL);
        widget = test_find_class(gtk_widget_get_parent(app->runner_card[0]), css);
        if (!widget) widget = test_find_class(app->runner_playback, css);
        g_free(css);
    }
    else if (g_strcmp0(what, "runnerStartPrimary") == 0 && app->runner_rows) widget = test_find_class(app->runner_rows, "runner-start-primary");
    else if (g_strcmp0(what, "runnerStatus") == 0 && app->status_bar && gtk_widget_get_visible(app->status_bar)) widget = app->status_scope;
    else if (g_strcmp0(what, "runnerStatusAction") == 0 && app->status_bar && gtk_widget_get_visible(app->status_bar)) widget = app->status_action;
    else if (g_strcmp0(what, "allTab") == 0) widget = app->all_tab;
    else if (g_strcmp0(what, "visibleTab") == 0) {
        widget = solo(app) ? solo(app)->tab : app->all_tab;
        graphene_rect_t bounds;
        if (!gtk_widget_compute_bounds(widget, app->tabs_view, &bounds) || bounds.origin.x < -1 ||
            bounds.origin.x + bounds.size.width > gtk_widget_get_width(app->tabs_view) + 1) return 0;
    }
    else if (g_strcmp0(what, "pane") == 0) {
        GPtrArray *list = app->panes;
        if (list && list->len > 0) widget = ((DojoPane *)g_ptr_array_index(list, 0))->term;
    } else if (g_strcmp0(what, "focusPane") == 0 || g_strcmp0(what, "restoreGrid") == 0) {
        if (app->panes->len && (solo(app) != NULL) == g_str_equal(what, "restoreGrid"))
            widget = ((DojoPane *)g_ptr_array_index(app->panes, 0))->expand;
    } else if (g_strcmp0(what, "paneClose") == 0) {
        GPtrArray *list = app->panes;
        if (list && list->len > 0) {
            DojoPane *first = g_ptr_array_index(list, 0);
            if (first->header) widget = gtk_widget_get_last_child(first->header);
        }
    } else if (g_strcmp0(what, "close") == 0) widget = test_find_class(app->window, "close");
    if (!widget || !gtk_widget_get_mapped(widget)) return 0;
    // A mapped control can still be waiting for its first allocation.
    // Publishing its origin would send the click to the window corner.
    if (gtk_widget_get_width(widget) <= 0 || gtk_widget_get_height(widget) <= 0) return 0;
    GtkNative *native = gtk_widget_get_native(widget);
    if (!native) return 0;
    graphene_point_t middle = GRAPHENE_POINT_INIT(gtk_widget_get_width(widget) / 2.0f, gtk_widget_get_height(widget) / 2.0f), out;
    if (!gtk_widget_compute_point(widget, GTK_WIDGET(native), &middle, &out)) return 0;
    double sx = 0, sy = 0;
    gtk_native_get_surface_transform(native, &sx, &sy);
    *x = out.x + sx;
    *y = out.y + sy;
    // A popover has a native surface of its own. Driven clicks use window coordinates.
    GdkSurface *surface = gtk_native_get_surface(native);
    while (GDK_IS_POPUP(surface)) {
        *x += gdk_popup_get_position_x(GDK_POPUP(surface));
        *y += gdk_popup_get_position_y(GDK_POPUP(surface));
        surface = gdk_popup_get_parent(GDK_POPUP(surface));
    }
    return 1;
}

int dojo_app_test_windows(void) {
    GList *list = gtk_window_list_toplevels();
    int count = 0;
    for (GList *at = list; at; at = at->next) if (gtk_widget_get_visible(GTK_WIDGET(at->data))) count++;
    g_list_free(list);
    return count;
}

// The tab `step` places on from the one showing, round the strip: the plan and the Runner tab when there
// are any, All, the panes.
static void step_tab(DojoApp *app, int step) {
    GPtrArray *list = agents(app);
    // The tabs before the panes' own, in the strip's order; All is the last of them.
    int plan = app->plan_tab ? 0 : -1, runner = app->runner_tab ? plan + 1 : -1;
    int fixed = (app->plan_tab ? 1 : 0) + (app->runner_tab ? 1 : 0) + 1;
    int count = (int)list->len + fixed, now = fixed - 1;
    if (app->shown.kind == DOJO_SHOWN_PLAN) now = plan;
    if (app->shown.kind == DOJO_SHOWN_RUNNER) now = runner;
    for (guint i = 0; i < list->len; i++) if (g_ptr_array_index(list, i) == solo(app)) now = (int)i + fixed;
    int next = ((now + step) % count + count) % count;
    if (next == plan) dojo_app_show_plan(app);
    else if (next == runner) dojo_app_show_runner(app);
    else show_tab(app, next == fixed - 1 ? NULL : g_ptr_array_index(list, next - fixed));
    g_ptr_array_free(list, TRUE);
}

static GtkWidget *rail_button(const char *title, GtkWidget *icon, const char *tip, GCallback select, DojoApp *app) {
    GtkWidget *button = gtk_toggle_button_new();
    GtkWidget *column = gtk_box_new(GTK_ORIENTATION_VERTICAL, 5);
    gtk_widget_set_halign(column, GTK_ALIGN_CENTER);
    if (icon) {
        gtk_widget_set_halign(icon, GTK_ALIGN_CENTER);
        gtk_box_append(GTK_BOX(column), icon);
    }
    gtk_box_append(GTK_BOX(column), gtk_label_new(title));
    gtk_button_set_child(GTK_BUTTON(button), column);
    gtk_widget_set_focusable(button, FALSE);
    gtk_widget_set_focus_on_click(button, FALSE);
    gtk_widget_set_tooltip_text(button, tip);
    g_signal_connect(button, "clicked", select, app);
    return button;
}

static void on_plan_tab_clicked(GtkButton *button, gpointer data) {
    dojo_app_show_plan(data);
}

void *dojo_app_window(DojoApp *app) {
    return app->window;
}

void dojo_app_set_plan(DojoApp *app, void *plan_bar, void *plan_content, void *plan_mark) {
    if (app->plan_tab || !plan_bar || !plan_content) return;
    GtkWidget *bar = GTK_WIDGET(plan_bar), *content = GTK_WIDGET(plan_content);
    app->plan_tab = rail_button("Bocka", plan_mark, "The plan (Alt+B)", G_CALLBACK(on_plan_tab_clicked), app);
    gtk_box_insert_child_after(GTK_BOX(app->rail), app->plan_tab, app->runner_tab ? app->runner_tab : app->panes_tab);
    // The page: the plan's controls above everything else of it.
    GtkWidget *page = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_widget_add_css_class(page, "dojo-plan");
    gtk_widget_set_overflow(page, GTK_OVERFLOW_HIDDEN);
    gtk_widget_set_margin_start(bar, 8);
    gtk_widget_set_margin_end(bar, 8);
    gtk_widget_set_margin_top(bar, 4);
    gtk_widget_set_margin_bottom(bar, 4);
    gtk_box_append(GTK_BOX(page), bar);
    gtk_widget_set_vexpand(content, TRUE);
    gtk_box_append(GTK_BOX(page), content);
    gtk_stack_add_named(GTK_STACK(app->stack), page, "plan");
    reflow(app);
}

static void on_runner_tab_clicked(GtkButton *button, gpointer data) {
    dojo_app_show_runner(data);
}

static void on_runner_refresh_clicked(GtkButton *button, gpointer data) {
    DojoApp *app = data;
    if (app->cb.runner_asked) app->cb.runner_asked(app->cb.ctx);
}

static void runner_hidden(GtkWidget *page, gpointer data) {
    DojoApp *app = data;
    if (app->cb.runner_hidden) app->cb.runner_hidden(app->cb.ctx);
}

static void runner_window_state(GdkToplevel *surface, GParamSpec *pspec, gpointer data) {
    if (gdk_toplevel_get_state(surface) & GDK_TOPLEVEL_STATE_MINIMIZED) runner_hidden(NULL, data);
}

static void runner_realized(GtkWidget *page, gpointer data) {
    GdkSurface *surface = gtk_native_get_surface(gtk_widget_get_native(page));
    if (GDK_IS_TOPLEVEL(surface))
        g_signal_connect(surface, "notify::state", G_CALLBACK(runner_window_state), data);
}

static void runner_tone(GtkWidget *widget, int tone) {
    static const char *TONES[4] = { "tone-ready", "tone-active", "tone-warning", "tone-muted" };
    int tone_idx = CLAMP(tone, 0, 3);
    for (int i = 0; i < 4; i++) {
        if (i == tone_idx) gtk_widget_add_css_class(widget, TONES[i]);
        else gtk_widget_remove_css_class(widget, TONES[i]);
    }
}

void dojo_app_runner_badge(DojoApp *app, const char *label, int tone, const char *detail) {
    if (!app->runner_badge) return;
    gtk_label_set_text(GTK_LABEL(app->runner_badge), label);
    runner_tone(app->runner_badge, tone);
    gtk_widget_set_visible(app->runner_badge, *label != 0);
    gtk_widget_set_tooltip_text(app->runner_tab, detail);
}

const char *dojo_app_test_runner_badge(DojoApp *app) {
    return app->runner_badge && gtk_widget_get_visible(app->runner_badge)
        ? gtk_label_get_text(GTK_LABEL(app->runner_badge)) : "";
}

void dojo_app_set_runner(DojoApp *app) {
    if (app->runner_tab) return;
    app->runner_tab = rail_button("Runner", runner_mark_new(24), "Local Runner status and controls",
                                  G_CALLBACK(on_runner_tab_clicked), app);
    app->runner_badge = gtk_label_new("");
    gtk_widget_add_css_class(app->runner_badge, "dojo-status-cond");
    gtk_widget_set_visible(app->runner_badge, FALSE);
    gtk_box_append(GTK_BOX(gtk_button_get_child(GTK_BUTTON(app->runner_tab))), app->runner_badge);
    gtk_box_insert_child_after(GTK_BOX(app->rail), app->runner_tab, app->panes_tab);
    // Keep Refresh stable while the live header changes.
    GtkWidget *page = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8);
    gtk_widget_set_margin_start(page, 12);
    gtk_widget_set_margin_end(page, 12);
    gtk_widget_set_margin_top(page, 8);
    gtk_widget_set_margin_bottom(page, 8);
    app->runner_refresh = gtk_button_new_with_label("Refresh");
    gtk_widget_set_halign(app->runner_refresh, GTK_ALIGN_START);
    gtk_widget_set_tooltip_text(app->runner_refresh, "Look again. It starts nothing");
    g_signal_connect(app->runner_refresh, "clicked", G_CALLBACK(on_runner_refresh_clicked), app);
    GtkWidget *head = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 14);
    gtk_widget_add_css_class(head, "dojo-runner-card");
    gtk_box_append(GTK_BOX(head), model_symbol(app, 44, FALSE));
    app->runner_heading = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4);
    gtk_widget_set_hexpand(app->runner_heading, TRUE);
    gtk_box_append(GTK_BOX(head), app->runner_heading);
    app->runner_playback = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
    gtk_widget_set_valign(app->runner_playback, GTK_ALIGN_CENTER);
    gtk_box_append(GTK_BOX(head), app->runner_playback);
    gtk_widget_set_valign(app->runner_refresh, GTK_ALIGN_CENTER);
    gtk_box_append(GTK_BOX(head), app->runner_refresh);
    gtk_box_append(GTK_BOX(page), head);
    // Below it the card (memory, then models and buttons) and the advanced controls, which open and close.
    GtkWidget *content = gtk_box_new(GTK_ORIENTATION_VERTICAL, 10);
    for (int part = 0; part < 2; part++) {
        app->runner_card[part] = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8);
        gtk_box_append(GTK_BOX(content), app->runner_card[part]);
    }
    app->runner_rows = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4);
    gtk_widget_set_margin_top(app->runner_rows, 6);
    GtkWidget *advanced_label = gtk_label_new("Developer/advanced options");
    gtk_widget_add_css_class(advanced_label, "dojo-runner-heading");
    app->runner_advanced = gtk_expander_new(NULL);
    gtk_expander_set_label_widget(GTK_EXPANDER(app->runner_advanced), advanced_label);
    gtk_expander_set_child(GTK_EXPANDER(app->runner_advanced), app->runner_rows);
    gtk_box_append(GTK_BOX(content), app->runner_advanced);
    GtkWidget *scroll = gtk_scrolled_window_new();
    app->runner_width = gtk_scrolled_window_get_hadjustment(GTK_SCROLLED_WINDOW(scroll));
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(scroll), GTK_POLICY_AUTOMATIC, GTK_POLICY_AUTOMATIC);
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(scroll), content);
    gtk_widget_set_vexpand(scroll, TRUE);
    gtk_box_append(GTK_BOX(page), scroll);
    g_signal_connect(page, "unmap", G_CALLBACK(runner_hidden), app);
    g_signal_connect(page, "realize", G_CALLBACK(runner_realized), app);
    gtk_stack_add_named(GTK_STACK(app->stack), page, "runner");
    reflow(app);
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
        if (!gtk_widget_get_mapped(pane->term)) continue;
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
    if (!pane->live) return;
    if (!pane->strip) {
        pane->app->key_pane = pane;
        light_panes(pane->app);
    }
    if (pane->cb.focused) pane->cb.focused(pane->cb.ctx);
}

static gboolean studio_draft(DojoPane *p) {
    return p->editor && gtk_text_buffer_get_char_count(gtk_text_view_get_buffer(GTK_TEXT_VIEW(p->editor))) > 0;
}

static void studio_discard(GObject *source, GAsyncResult *result, gpointer data) {
    DojoPane *p = data;
    int choice = gtk_alert_dialog_choose_finish(GTK_ALERT_DIALOG(source), result, NULL);
    if (choice == 1 && p->live && p->cb.close) p->cb.close(p->cb.ctx);
    g_object_unref(p->box);
}

static void on_close_clicked(GtkButton *button, gpointer data) {
    DojoPane *pane = data;
    if (!pane->live || !pane->cb.close) return;
    if (!studio_draft(pane)) {
        pane->cb.close(pane->cb.ctx);
        return;
    }
    GtkAlertDialog *dialog = gtk_alert_dialog_new("Close this pane and discard its draft?");
    const char *buttons[] = { "Keep pane", "Discard and close", NULL };
    gtk_alert_dialog_set_buttons(dialog, buttons);
    gtk_alert_dialog_set_default_button(dialog, 0);
    gtk_alert_dialog_set_cancel_button(dialog, 0);
    gtk_alert_dialog_set_modal(dialog, TRUE);
    g_object_ref(pane->box);
    gtk_alert_dialog_choose(dialog, GTK_WINDOW(pane->app->window), NULL, studio_discard, pane);
    g_object_unref(dialog);
}

// Codex and pi read an image from the same machine's clipboard on Ctrl-V.
// VTE asks for text, which produces no input for an image alone.
static gboolean uses_image_key(const char *kind, int local) {
    return local && (g_str_equal(kind, "codex") || g_str_equal(kind, "pi"));
}

static gboolean image_without_text(GdkClipboard *clipboard) {
    GdkContentFormats *formats = gdk_clipboard_get_formats(clipboard);
    return gdk_content_formats_contain_gtype(formats, GDK_TYPE_TEXTURE)
        && !gdk_content_formats_contain_gtype(formats, G_TYPE_STRING);
}

// Ctrl-Shift-C and Ctrl-Shift-V copy and paste. Ctrl-Enter sends now.
static gboolean on_pane_key(GtkEventControllerKey *controller, guint keyval, guint keycode, GdkModifierType state, gpointer data) {
    DojoPane *pane = data;
    GdkModifierType held = state & (GDK_CONTROL_MASK | GDK_SHIFT_MASK | GDK_ALT_MASK | GDK_SUPER_MASK);
    if (held == GDK_CONTROL_MASK && (keyval == GDK_KEY_Return || keyval == GDK_KEY_KP_Enter)) {
        if (pane->live && pane->cb.send_now) pane->cb.send_now(pane->cb.ctx);
        return TRUE;
    }
    GdkModifierType wanted = GDK_CONTROL_MASK | GDK_SHIFT_MASK;
    if ((state & (wanted | GDK_ALT_MASK | GDK_SUPER_MASK)) != wanted) return FALSE;
    if (keyval == GDK_KEY_C || keyval == GDK_KEY_c) {
        vte_terminal_copy_clipboard_format(VTE_TERMINAL(pane->term), VTE_FORMAT_TEXT);
        return TRUE;
    }
    if (keyval == GDK_KEY_V || keyval == GDK_KEY_v) {
        if (pane->image_key && image_without_text(gtk_widget_get_clipboard(pane->term))) {
            // VTE 0.84.0 ignores the kitty keyboard enable sequence and
            // emits 0x16 for Ctrl-V even after an application requests it.
            on_commit(VTE_TERMINAL(pane->term), "\026", 1, pane);
        } else {
            vte_terminal_paste_clipboard(VTE_TERMINAL(pane->term));
        }
        return TRUE;
    }
    return FALSE;
}

static gboolean on_drop(GtkDropTarget *target, const GValue *value, double x, double y, gpointer data) {
    DojoPane *pane = data;
    if (!G_VALUE_HOLDS(value, GDK_TYPE_FILE_LIST)) return FALSE;
    gboolean studio = pane->studio && gtk_widget_get_visible(pane->studio);
    if (!pane->live || (studio && pane->locked)) return FALSE;
    GString *paths = g_string_new(NULL);
    for (GSList *item = gdk_file_list_get_files(g_value_get_boxed(value)); item; item = item->next) {
        char *path = g_file_get_path(G_FILE(item->data));
        if (!path) continue;
        if (studio) {
            char *quoted = g_shell_quote(path);
            g_string_append_printf(paths, "%s ", quoted);
            g_free(quoted);
        } else {
            if (paths->len) g_string_append_c(paths, '\n');
            g_string_append(paths, path);
        }
        g_free(path);
    }
    gboolean taken = paths->len > 0;
    if (taken) {
        gtk_widget_grab_focus(pane_input(pane));
        if (studio) {
            GtkTextBuffer *buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(pane->editor));
            gtk_text_buffer_insert_at_cursor(buffer, paths->str, -1);
        } else if (pane->cb.dropped) pane->cb.dropped(pane->cb.ctx, paths->str);
    }
    g_string_free(paths, TRUE);
    return taken;
}

// Ctrl-click on a link opens it with the desktop's own program for it.
static void on_link_pressed(GtkGestureClick *gesture, int presses, double x, double y, gpointer data) {
    DojoPane *pane = data;
    GdkModifierType state = gtk_event_controller_get_current_event_state(GTK_EVENT_CONTROLLER(gesture));
    if (!pane->live || !(state & GDK_CONTROL_MASK)) return;
    char *link = vte_terminal_check_hyperlink_at(VTE_TERMINAL(pane->term), x, y);
    if (!link) link = vte_terminal_check_match_at(VTE_TERMINAL(pane->term), x, y, NULL);
    if (!link) return;
    GtkUriLauncher *launcher = gtk_uri_launcher_new(link);
    gtk_uri_launcher_launch(launcher, GTK_WINDOW(pane->app->window), NULL, NULL, NULL);
    g_object_unref(launcher);
    g_free(link);
    gtk_gesture_set_state(GTK_GESTURE(gesture), GTK_EVENT_SEQUENCE_CLAIMED);
}

static void apply_font(DojoPane *pane, double points) {
    char spec[64];
    g_snprintf(spec, sizeof spec, "Monospace %.1f", points);
    // whatever the locale writes for the point, Pango reads a point
    for (char *c = spec; *c; c++) if (*c == ',') *c = '.';
    PangoFontDescription *font = pango_font_description_from_string(spec);
    vte_terminal_set_font(VTE_TERMINAL(pane->term), font);
    pango_font_description_free(font);
}

// MARK: renaming a pane

static void rename_end(DojoPane *pane) {
    gtk_widget_set_visible(pane->name_entry, FALSE);
    gtk_widget_set_visible(pane->name_error, FALSE);
    gtk_widget_set_visible(pane->name, TRUE);
}

static void rename_begin(DojoPane *pane) {
    gtk_editable_set_text(GTK_EDITABLE(pane->name_entry), gtk_label_get_text(GTK_LABEL(pane->name)));
    gtk_widget_set_visible(pane->name, FALSE);
    gtk_widget_set_visible(pane->name_error, FALSE);
    gtk_widget_set_visible(pane->name_entry, TRUE);
    gtk_widget_grab_focus(pane->name_entry);
}

static void on_name_pressed(GtkGestureClick *gesture, int presses, double x, double y, gpointer data) {
    DojoPane *pane = data;
    if (pane->live && presses == 2) rename_begin(pane);
}

static void on_name_activate(GtkEntry *entry, gpointer data) {
    DojoPane *pane = data;
    if (!pane->live) return;
    char *problem = pane->cb.rename ? pane->cb.rename(pane->cb.ctx, gtk_editable_get_text(GTK_EDITABLE(entry))) : NULL;
    if (problem) {
        gtk_label_set_text(GTK_LABEL(pane->name_error), problem);
        gtk_widget_set_visible(pane->name_error, TRUE);
        free(problem);
        return;
    }
    rename_end(pane);
    gtk_widget_grab_focus(pane_input(pane));
}

static gboolean on_name_key(GtkEventControllerKey *controller, guint keyval, guint keycode, GdkModifierType state, gpointer data) {
    DojoPane *pane = data;
    if (keyval != GDK_KEY_Escape) return FALSE;
    rename_end(pane);
    if (pane->live) gtk_widget_grab_focus(pane_input(pane));
    return TRUE;
}

// MARK: the menu on a pane's name

static gboolean unparent_when_idle(gpointer popover) {
    gtk_widget_unparent(popover);
    g_object_unref(popover);
    return G_SOURCE_REMOVE;
}

static void on_menu_closed(GtkPopover *popover, gpointer data) {
    g_idle_add(unparent_when_idle, g_object_ref(popover));
}

static void on_menu_rename(GtkButton *button, gpointer data) {
    DojoPane *pane = data;
    gtk_popover_popdown(GTK_POPOVER(gtk_widget_get_ancestor(GTK_WIDGET(button), GTK_TYPE_POPOVER)));
    if (pane->live) rename_begin(pane);
}

static void on_menu_coordinator(GtkButton *button, gpointer data) {
    DojoPane *pane = data;
    int make = GPOINTER_TO_INT(g_object_get_data(G_OBJECT(button), "dojo-make"));
    gtk_popover_popdown(GTK_POPOVER(gtk_widget_get_ancestor(GTK_WIDGET(button), GTK_TYPE_POPOVER)));
    if (pane->live && pane->cb.coordinator) pane->cb.coordinator(pane->cb.ctx, make);
}

static void on_menu_read_toggled(GtkCheckButton *box, gpointer data) {
    DojoPane *pane = data;
    const char *other = g_object_get_data(G_OBJECT(box), "dojo-other");
    if (pane->live && other && pane->cb.set_read) pane->cb.set_read(pane->cb.ctx, other, gtk_check_button_get_active(box));
}

static GtkWidget *menu_row(const char *label) {
    GtkWidget *row = gtk_button_new_with_label(label);
    gtk_button_set_has_frame(GTK_BUTTON(row), FALSE);
    gtk_widget_set_halign(gtk_button_get_child(GTK_BUTTON(row)), GTK_ALIGN_START);
    return row;
}

// The name's menu, as the Mac's: Rename, and for an agent the roles of D21.2. A worker's May Read lists
// every other pane with a tick.
static void on_name_menu(GtkGestureClick *gesture, int presses, double x, double y, gpointer data) {
    DojoPane *pane = data;
    if (!pane->live) return;
    DojoPaneMenu menu = { 0 };
    if (pane->cb.menu) pane->cb.menu(pane->cb.ctx, &menu);

    GtkWidget *popover = gtk_popover_new();
    GtkWidget *column = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    GtkWidget *rename = menu_row("Rename");
    g_signal_connect(rename, "clicked", G_CALLBACK(on_menu_rename), pane);
    gtk_box_append(GTK_BOX(column), rename);
    if (menu.agent) {
        gtk_box_append(GTK_BOX(column), gtk_separator_new(GTK_ORIENTATION_HORIZONTAL));
        GtkWidget *role = menu_row(menu.coordinator ? "Stop Being the Coordinator" : "Make This the Coordinator");
        g_object_set_data(G_OBJECT(role), "dojo-make", GINT_TO_POINTER(menu.coordinator ? 0 : 1));
        g_signal_connect(role, "clicked", G_CALLBACK(on_menu_coordinator), pane);
        gtk_box_append(GTK_BOX(column), role);
        if (menu.worker) {
            GtkWidget *heading = gtk_label_new("May Read");
            gtk_widget_add_css_class(heading, "dojo-caption");
            gtk_label_set_xalign(GTK_LABEL(heading), 0);
            gtk_widget_set_margin_start(heading, 10);
            gtk_widget_set_margin_top(heading, 6);
            gtk_box_append(GTK_BOX(column), gtk_separator_new(GTK_ORIENTATION_HORIZONTAL));
            gtk_box_append(GTK_BOX(column), heading);
            char **others = g_strsplit(menu.others ? menu.others : "", "\n", -1);
            char **reads = g_strsplit(menu.reads ? menu.reads : "", "\n", -1);
            for (char **other = others; *other; other++) {
                if (!**other) continue;
                GtkWidget *box = gtk_check_button_new_with_label(*other);
                gtk_widget_add_css_class(box, "dojo-check");
                gtk_check_button_set_active(GTK_CHECK_BUTTON(box), g_strv_contains((const char *const *)reads, *other));
                g_object_set_data_full(G_OBJECT(box), "dojo-other", g_strdup(*other), g_free);
                g_signal_connect(box, "toggled", G_CALLBACK(on_menu_read_toggled), pane);
                gtk_widget_set_margin_start(box, 6);
                gtk_box_append(GTK_BOX(column), box);
            }
            g_strfreev(others);
            g_strfreev(reads);
        }
    }
    free(menu.others);
    free(menu.reads);
    gtk_popover_set_child(GTK_POPOVER(popover), column);
    gtk_widget_set_parent(popover, pane->name);
    g_signal_connect(popover, "closed", G_CALLBACK(on_menu_closed), NULL);
    gtk_popover_popup(GTK_POPOVER(popover));
}

// MARK: swapping two panes

static gpointer pane_ref_copy(gpointer pane) { return pane; }
static void pane_ref_free(gpointer pane) {}

// A pane as what a drag carries: a type of this app's own, so no terminal takes it for text.
static GType pane_ref_type(void) {
    static GType type = 0;
    if (!type) type = g_boxed_type_register_static("DojoPaneRef", pane_ref_copy, pane_ref_free);
    return type;
}

static GdkContentProvider *on_header_drag(GtkDragSource *source, double x, double y, gpointer data) {
    DojoPane *pane = data;
    if (!pane->live || gtk_widget_get_visible(pane->name_entry)) return NULL;
    // A press on the close button is a press on the button, never the start of a drag.
    GtkWidget *under = gtk_widget_pick(pane->header, x, y, GTK_PICK_DEFAULT);
    if (under && (GTK_IS_BUTTON(under) || gtk_widget_get_ancestor(under, GTK_TYPE_BUTTON))) return NULL;
    return gdk_content_provider_new_typed(pane_ref_type(), pane);
}

typedef struct {
    DojoApp *app;
    DojoPane *onto;
    DojoPane *dragged;
} PendingSwap;

// The swap itself, once the drop is over: it takes the panes out of their rows, which must not happen
// while GTK is still in the middle of the drag that asked for it.
static gboolean swap_when_idle(gpointer data) {
    PendingSwap *swap = data;
    DojoApp *app = swap->app;
    // Either pane may have closed in between: each counts only while it is in the window.
    if (g_ptr_array_find(app->panes, swap->onto, NULL) && g_ptr_array_find(app->panes, swap->dragged, NULL)
        && swap->onto->live && swap->dragged->live && swap->onto->cb.swap_with) {
        swap->onto->cb.swap_with(swap->onto->cb.ctx, swap->dragged->cb.ctx);
    }
    g_free(swap);
    return G_SOURCE_REMOVE;
}

static gboolean on_pane_dropped(GtkDropTarget *target, const GValue *value, double x, double y, gpointer data) {
    DojoPane *pane = data;
    if (!G_VALUE_HOLDS(value, pane_ref_type())) return FALSE;
    DojoPane *other = g_value_get_boxed(value);
    if (!other || other == pane || !pane->live) return FALSE;
    // The other pane may have closed while it was dragged: it counts only while it is in the window.
    if (!g_ptr_array_find(pane->app->panes, other, NULL) || !other->live) return FALSE;
    PendingSwap *swap = g_new0(PendingSwap, 1);
    swap->app = pane->app;
    swap->onto = pane;
    swap->dragged = other;
    g_idle_add(swap_when_idle, swap);
    return TRUE;
}

void dojo_pane_swap(DojoPane *a, DojoPane *b) {
    if (!a->live || !b->live || a == b) return;
    DojoApp *app = a->app;
    guint i, j;
    if (!g_ptr_array_find(app->panes, a, &i) || !g_ptr_array_find(app->panes, b, &j)) return;
    app->panes->pdata[i] = b;
    app->panes->pdata[j] = a;
    reflow(app);
    if (app->key_pane && !app->key_pane->strip) gtk_widget_grab_focus(pane_input(app->key_pane));
}

// MARK: a Runner strip

static void show_log(DojoPane *pane) {
    gtk_widget_set_visible(pane->term, pane->log_open);
    gtk_widget_set_visible(pane->log_rule, pane->log_open);
    gtk_button_set_icon_name(GTK_BUTTON(pane->chevron), pane->log_open ? "pan-down-symbolic" : "pan-up-symbolic");
    gtk_widget_set_tooltip_text(pane->chevron, pane->log_open ? "Hide Runner's log" : "Show Runner's log");
}

static void on_strip_toggled(GtkWidget *widget, gpointer data) {
    DojoPane *pane = data;
    if (!pane->live) return;
    pane->log_open = !pane->log_open;
    show_log(pane);
}

static void on_strip_pressed(GtkGestureClick *gesture, int presses, double x, double y, gpointer data) {
    on_strip_toggled(NULL, data);
}

void dojo_pane_set_log_open(DojoPane *pane, int open) {
    if (!pane->live || !pane->strip) return;
    pane->log_open = open != 0;
    show_log(pane);
}

static void on_reopen_pane(GtkButton *button, gpointer data) {
    DojoPane *pane = data;
    if (pane->live && pane->cb.reopen) pane->cb.reopen(pane->cb.ctx);
}

void dojo_pane_set_strip(DojoPane *pane, const char *phase, const char *state, const char *status) {
    if (!pane->live || !pane->strip) return;
    gtk_label_set_text(GTK_LABEL(pane->phase), phase);
    set_state_class(pane->phase, "state-", state);
    // A spinner while it loads: serving must read at a glance.
    gboolean starting = g_strcmp0(state, "starting") == 0;
    gtk_widget_set_visible(pane->spinner, starting);
    gtk_spinner_set_spinning(GTK_SPINNER(pane->spinner), starting);
    gtk_label_set_text(GTK_LABEL(pane->status), status);
    if (g_strcmp0(state, "exited") == 0) gtk_widget_add_css_class(pane->status, "dojo-error");
    else gtk_widget_remove_css_class(pane->status, "dojo-error");
    g_strlcpy(pane->state, state, sizeof pane->state);
}

// MARK: making a pane

static GtkWidget *terminal_new(DojoPane *pane) {
    GtkWidget *term = vte_terminal_new();
    VteTerminal *terminal = VTE_TERMINAL(term);
    pane->term = term;
    gtk_widget_set_hexpand(term, TRUE);
    gtk_widget_set_vexpand(term, TRUE);
    vte_terminal_set_scrollback_lines(terminal, 10000);
    vte_terminal_set_mouse_autohide(terminal, TRUE);
    vte_terminal_set_audible_bell(terminal, TRUE);
    // Links: the ones a program marks (OSC 8) and plain web addresses. Ctrl-click opens one.
    vte_terminal_set_allow_hyperlink(terminal, TRUE);
    VteRegex *web = vte_regex_new_for_match("https?://[^\\s\"'<>`]+[^\\s\"'<>`.,;:!?)\\]]", -1, 0x00000400u, NULL);
    if (web) {
        int tag = vte_terminal_match_add_regex(terminal, web, 0);
        vte_terminal_match_set_cursor_name(terminal, tag, "pointer");
        vte_regex_unref(web);
    }
    GtkGesture *link = gtk_gesture_click_new();
    gtk_event_controller_set_propagation_phase(GTK_EVENT_CONTROLLER(link), GTK_PHASE_CAPTURE);
    g_signal_connect(link, "pressed", G_CALLBACK(on_link_pressed), pane);
    gtk_widget_add_controller(term, GTK_EVENT_CONTROLLER(link));
    GdkRGBA teal = rgb(0x14A08F);
    set_palette(terminal, TRUE, pane->app->dark);
    vte_terminal_set_color_cursor(terminal, &teal);
    apply_font(pane, pane->app->font_points);
    g_signal_connect(terminal, "commit", G_CALLBACK(on_commit), pane);

    GtkEventController *focus = gtk_event_controller_focus_new();
    g_signal_connect(focus, "enter", G_CALLBACK(on_focus_enter), pane);
    gtk_widget_add_controller(term, focus);

    GtkEventController *keys = gtk_event_controller_key_new();
    gtk_event_controller_set_propagation_phase(keys, GTK_PHASE_CAPTURE);
    g_signal_connect(keys, "key-pressed", G_CALLBACK(on_pane_key), pane);
    gtk_widget_add_controller(term, keys);

    GtkDropTarget *drop = gtk_drop_target_new(GDK_TYPE_FILE_LIST, GDK_ACTION_COPY);
    gtk_event_controller_set_propagation_phase(GTK_EVENT_CONTROLLER(drop), GTK_PHASE_CAPTURE);
    g_signal_connect(drop, "drop", G_CALLBACK(on_drop), pane);
    gtk_widget_add_controller(term, GTK_EVENT_CONTROLLER(drop));
    return term;
}

static void on_expand(GtkButton *button, gpointer data) {
    DojoPane *pane = data;
    if (pane->live) show_tab(pane->app, solo(pane->app) == pane ? NULL : pane);
}

static GtkWidget *close_button(DojoPane *pane, const char *tip) {
    GtkWidget *close = gtk_button_new_from_icon_name("window-close-symbolic");
    gtk_button_set_has_frame(GTK_BUTTON(close), FALSE);
    gtk_widget_set_tooltip_text(close, tip);
    // The keys stay in the terminals: no button here takes them, so Enter or Space never presses one.
    gtk_widget_set_focusable(close, FALSE);
    gtk_widget_set_focus_on_click(close, FALSE);
    g_signal_connect(close, "clicked", G_CALLBACK(on_close_clicked), pane);
    return close;
}

// The strip of a Runner pane: the rule, its log while that is open, and one line.
static void build_strip(DojoPane *pane) {
    pane->box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_widget_add_css_class(pane->box, "dojo-strip");
    g_object_set_data_full(G_OBJECT(pane->box), "dojo-pane", pane, g_free);

    terminal_new(pane);
    // The log is fourteen rows high, about the Mac's 240 points, and no more: the panes keep the rest.
    gtk_widget_set_vexpand(pane->term, FALSE);
    vte_terminal_set_size(VTE_TERMINAL(pane->term), 80, 14);
    pane->log_rule = rule_new("dojo-line");

    GtkWidget *line = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    gtk_widget_add_css_class(line, "dojo-strip-line");
    GtkWidget *name = gtk_label_new("Runner");
    gtk_widget_add_css_class(name, "dojo-strip-name");
    pane->phase = gtk_label_new("LOADING");
    gtk_widget_add_css_class(pane->phase, "dojo-phase");
    gtk_widget_add_css_class(pane->phase, "state-starting");
    gtk_widget_set_valign(pane->phase, GTK_ALIGN_CENTER);
    pane->status = gtk_label_new("");
    gtk_widget_add_css_class(pane->status, "dojo-muted");
    gtk_label_set_ellipsize(GTK_LABEL(pane->status), PANGO_ELLIPSIZE_MIDDLE);
    gtk_label_set_xalign(GTK_LABEL(pane->status), 0);
    gtk_widget_set_hexpand(pane->status, TRUE);
    pane->chevron = gtk_button_new_from_icon_name("pan-up-symbolic");
    gtk_button_set_has_frame(GTK_BUTTON(pane->chevron), FALSE);
    gtk_widget_set_focusable(pane->chevron, FALSE);
    gtk_widget_set_focus_on_click(pane->chevron, FALSE);
    g_signal_connect(pane->chevron, "clicked", G_CALLBACK(on_strip_toggled), pane);
    gtk_box_append(GTK_BOX(line), mark_new(14));
    pane->spinner = gtk_spinner_new();
    gtk_spinner_set_spinning(GTK_SPINNER(pane->spinner), TRUE);
    gtk_box_append(GTK_BOX(line), name);
    gtk_box_append(GTK_BOX(line), pane->spinner);
    gtk_box_append(GTK_BOX(line), pane->phase);
    gtk_box_append(GTK_BOX(line), pane->status);
    gtk_box_append(GTK_BOX(line), pane->chevron);
    gtk_box_append(GTK_BOX(line), close_button(pane, "Stop Runner"));
    GtkGesture *click = gtk_gesture_click_new();
    g_signal_connect(click, "released", G_CALLBACK(on_strip_pressed), pane);
    gtk_widget_add_controller(pane->status, GTK_EVENT_CONTROLLER(click));

    gtk_box_append(GTK_BOX(pane->box), rule_new("dojo-rule"));
    gtk_box_append(GTK_BOX(pane->box), pane->term);
    gtk_box_append(GTK_BOX(pane->box), pane->log_rule);
    gtk_box_append(GTK_BOX(pane->box), line);
    pane->log_open = TRUE;
    show_log(pane);
}

// The activity view never writes into the terminal. The window requests text only while it is open.
static void activity_changed(GtkWidget *widget, gpointer data) {
    DojoPane *pane = data;
    if (!pane->live || !pane->cb.activity) return;
    if (!gtk_widget_get_visible(pane->activity)) {
        if (widget != pane->activity) return;
        gtk_check_button_set_active(GTK_CHECK_BUTTON(pane->diffs), FALSE);
        dojo_pane_activity(pane, "", "", 0);
        pane->cb.activity(pane->cb.ctx, -1);
        return;
    }
    pane->cb.activity(pane->cb.ctx, gtk_check_button_get_active(GTK_CHECK_BUTTON(pane->diffs)));
}

void dojo_pane_activity(DojoPane *pane, const char *summary, const char *changes, int available) {
    if (!pane->live || !pane->activity) return;
    gtk_label_set_text(GTK_LABEL(pane->summary), summary);
    gtk_widget_set_sensitive(pane->diffs, available);
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(pane->changes));
    gtk_text_buffer_set_text(buffer, changes, -1);
    GtkTextIter start;
    gtk_text_buffer_get_start_iter(buffer, &start);
    gtk_text_buffer_place_cursor(buffer, &start);
    gtk_text_view_scroll_to_iter(GTK_TEXT_VIEW(pane->changes), &start, 0, TRUE, 0, 0);
}

// Each popover and its buttons belong to one request. Never retarget an
// already displayed button to the command that comes after this one.
static void decide_clicked(GtkButton *button, gpointer data) {
    DojoPane *pane = data;
    if (!pane->live || !pane->cb.decide) return;
    const char *key = g_object_get_data(G_OBJECT(button), "request");
    int choice = GPOINTER_TO_INT(g_object_get_data(G_OBJECT(button), "choice"));
    // Pop down before returning focus to the terminal. Otherwise GTK gives
    // focus back to the menu button when it closes over the focused pane.
    GtkWidget *popover = gtk_widget_get_ancestor(GTK_WIDGET(button), GTK_TYPE_POPOVER);
    if (popover) gtk_popover_popdown(GTK_POPOVER(popover));
    pane->cb.decide(pane->cb.ctx, key, choice);
}

static void decision_button(DojoPane *pane, GtkWidget *row, const char *key, const char *label, int choice) {
    GtkWidget *button = gtk_button_new_with_label(label);
    g_object_set_data_full(G_OBJECT(button), "request", g_strdup(key), g_free);
    g_object_set_data(G_OBJECT(button), "choice", GINT_TO_POINTER(choice));
    g_signal_connect(button, "clicked", G_CALLBACK(decide_clicked), pane);
    gtk_box_append(GTK_BOX(row), button);
}

void dojo_pane_request(DojoPane *pane, const char *key, const char *title, const char *workspace, const char *preview) {
    if (!pane->live || !pane->activity) return;
    if (pane->request) {
        gtk_menu_button_popdown(GTK_MENU_BUTTON(pane->request));
        gtk_box_remove(GTK_BOX(pane->header), pane->request);
        pane->request = NULL;
    }
    if (!key) return;
    pane->request = gtk_menu_button_new();
    gtk_menu_button_set_label(GTK_MENU_BUTTON(pane->request), "Review command");
    gtk_box_insert_child_after(GTK_BOX(pane->header), pane->request, pane->mark);
    GtkWidget *popover = gtk_popover_new();
    gtk_menu_button_set_popover(GTK_MENU_BUTTON(pane->request), popover);
    GtkWidget *column = gtk_box_new(GTK_ORIENTATION_VERTICAL, 10);
    gtk_popover_set_child(GTK_POPOVER(popover), column);
    GtkWidget *heading = gtk_label_new(title);
    gtk_widget_add_css_class(heading, "heading");
    gtk_label_set_xalign(GTK_LABEL(heading), 0);
    gtk_box_append(GTK_BOX(column), heading);
    GtkWidget *folder = gtk_label_new(workspace);
    gtk_label_set_xalign(GTK_LABEL(folder), 0);
    gtk_label_set_max_width_chars(GTK_LABEL(folder), 64);
    gtk_label_set_wrap(GTK_LABEL(folder), TRUE);
    gtk_label_set_wrap_mode(GTK_LABEL(folder), PANGO_WRAP_WORD_CHAR);
    gtk_box_append(GTK_BOX(column), folder);
    GtkWidget *scroll = gtk_scrolled_window_new();
    gtk_widget_set_size_request(scroll, 480, 160);
    gtk_scrolled_window_set_overlay_scrolling(GTK_SCROLLED_WINDOW(scroll), FALSE);
    GtkWidget *text = gtk_text_view_new();
    gtk_text_view_set_editable(GTK_TEXT_VIEW(text), FALSE);
    gtk_text_view_set_cursor_visible(GTK_TEXT_VIEW(text), FALSE);
    gtk_text_view_set_monospace(GTK_TEXT_VIEW(text), TRUE);
    gtk_text_view_set_wrap_mode(GTK_TEXT_VIEW(text), GTK_WRAP_WORD_CHAR);
    gtk_text_buffer_set_text(gtk_text_view_get_buffer(GTK_TEXT_VIEW(text)), preview, -1);
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(scroll), text);
    gtk_box_append(GTK_BOX(column), scroll);
    GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    gtk_widget_set_halign(row, GTK_ALIGN_END);
    decision_button(pane, row, key, "Use terminal", -1);
    decision_button(pane, row, key, "Deny", 0);
    decision_button(pane, row, key, "Allow once", 1);
    gtk_box_append(GTK_BOX(column), row);
}

static GtkWidget *activity_button(DojoPane *pane) {
    GtkWidget *button = gtk_menu_button_new();
    gtk_menu_button_set_label(GTK_MENU_BUTTON(button), "Activity");
    gtk_menu_button_set_has_frame(GTK_MENU_BUTTON(button), FALSE);
    gtk_widget_set_tooltip_text(button, "Review this Deshi session and its saved file changes");
    pane->activity = gtk_popover_new();
    gtk_menu_button_set_popover(GTK_MENU_BUTTON(button), pane->activity);
    GtkWidget *column = gtk_box_new(GTK_ORIENTATION_VERTICAL, 10);
    gtk_popover_set_child(GTK_POPOVER(pane->activity), column);
    pane->summary = gtk_label_new("");
    gtk_label_set_wrap(GTK_LABEL(pane->summary), TRUE);
    gtk_label_set_wrap_mode(GTK_LABEL(pane->summary), PANGO_WRAP_WORD_CHAR);
    gtk_label_set_max_width_chars(GTK_LABEL(pane->summary), 62);
    gtk_label_set_lines(GTK_LABEL(pane->summary), 9);
    gtk_label_set_ellipsize(GTK_LABEL(pane->summary), PANGO_ELLIPSIZE_END);
    gtk_label_set_xalign(GTK_LABEL(pane->summary), 0);
    gtk_box_append(GTK_BOX(column), pane->summary);
    GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12);
    GtkWidget *title = pane->review_title = gtk_label_new("Saved file changes");
    gtk_widget_add_css_class(title, "heading");
    gtk_widget_set_hexpand(title, TRUE);
    gtk_label_set_xalign(GTK_LABEL(title), 0);
    gtk_box_append(GTK_BOX(row), title);
    pane->diffs = gtk_check_button_new_with_label("Show diffs");
    gtk_box_append(GTK_BOX(row), pane->diffs);
    GtkWidget *refresh = quiet_button("Refresh");
    gtk_box_append(GTK_BOX(row), refresh);
    gtk_box_append(GTK_BOX(column), row);
    GtkWidget *scroll = gtk_scrolled_window_new();
    gtk_widget_set_size_request(scroll, 480, 220);
    pane->changes = gtk_text_view_new();
    gtk_text_view_set_editable(GTK_TEXT_VIEW(pane->changes), FALSE);
    gtk_text_view_set_cursor_visible(GTK_TEXT_VIEW(pane->changes), FALSE);
    gtk_text_view_set_monospace(GTK_TEXT_VIEW(pane->changes), TRUE);
    gtk_text_view_set_wrap_mode(GTK_TEXT_VIEW(pane->changes), GTK_WRAP_WORD_CHAR);
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(scroll), pane->changes);
    gtk_box_append(GTK_BOX(column), scroll);
    g_signal_connect(pane->activity, "show", G_CALLBACK(activity_changed), pane);
    g_signal_connect(pane->activity, "hide", G_CALLBACK(activity_changed), pane);
    g_signal_connect(pane->diffs, "toggled", G_CALLBACK(activity_changed), pane);
    g_signal_connect(refresh, "clicked", G_CALLBACK(activity_changed), pane);
    return button;
}

// A pane of the grid: the header over the terminal, and its tab.
#include "studio.h"

static void build_cell(DojoPane *pane, gboolean review) {
    DojoApp *app = pane->app;
    pane->box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_widget_add_css_class(pane->box, "dojo-pane");
    // the header and the terminal keep inside the card's rounded corners
    gtk_widget_set_overflow(pane->box, GTK_OVERFLOW_HIDDEN);
    gtk_widget_set_hexpand(pane->box, TRUE);
    gtk_widget_set_vexpand(pane->box, TRUE);
    // the struct lives as long as its widgets, so a signal on the way out finds it
    g_object_set_data_full(G_OBJECT(pane->box), "dojo-pane", pane, g_free);

    pane->header = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    gtk_widget_add_css_class(pane->header, "dojo-header");
    pane->dot = shape_new(app);

    pane->name = gtk_label_new("");
    gtk_widget_add_css_class(pane->name, "dojo-name");
    gtk_widget_set_tooltip_text(pane->name, "Double-click to rename; right-click for more");
    GtkGesture *click = gtk_gesture_click_new();
    g_signal_connect(click, "pressed", G_CALLBACK(on_name_pressed), pane);
    gtk_widget_add_controller(pane->name, GTK_EVENT_CONTROLLER(click));
    GtkGesture *menu_click = gtk_gesture_click_new();
    gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(menu_click), GDK_BUTTON_SECONDARY);
    g_signal_connect(menu_click, "pressed", G_CALLBACK(on_name_menu), pane);
    gtk_widget_add_controller(pane->name, GTK_EVENT_CONTROLLER(menu_click));

    pane->name_entry = gtk_entry_new();
    gtk_widget_add_css_class(pane->name_entry, "dojo-entry");
    gtk_widget_add_css_class(pane->name_entry, "dojo-name-entry");
    gtk_editable_set_width_chars(GTK_EDITABLE(pane->name_entry), 20);
    gtk_widget_set_visible(pane->name_entry, FALSE);
    g_signal_connect(pane->name_entry, "activate", G_CALLBACK(on_name_activate), pane);
    GtkEventController *name_keys = gtk_event_controller_key_new();
    gtk_event_controller_set_propagation_phase(name_keys, GTK_PHASE_CAPTURE);
    g_signal_connect(name_keys, "key-pressed", G_CALLBACK(on_name_key), pane);
    gtk_widget_add_controller(pane->name_entry, name_keys);
    pane->name_error = gtk_label_new("");
    gtk_widget_add_css_class(pane->name_error, "dojo-note");
    gtk_label_set_ellipsize(GTK_LABEL(pane->name_error), PANGO_ELLIPSIZE_END);
    gtk_widget_set_visible(pane->name_error, FALSE);

    pane->label = gtk_label_new("");
    gtk_widget_add_css_class(pane->label, "dojo-label");
    gtk_label_set_ellipsize(GTK_LABEL(pane->label), PANGO_ELLIPSIZE_END);
    gtk_widget_set_valign(pane->label, GTK_ALIGN_CENTER);
    gtk_widget_set_visible(pane->label, FALSE);
    pane->mark = unseen_new(app);
    pane->words = gtk_label_new("");
    gtk_widget_add_css_class(pane->words, "dojo-words");
    gtk_label_set_ellipsize(GTK_LABEL(pane->words), PANGO_ELLIPSIZE_END);
    gtk_label_set_xalign(GTK_LABEL(pane->words), 0);
    gtk_widget_set_hexpand(pane->words, TRUE);
    pane->note = gtk_label_new("");
    gtk_widget_add_css_class(pane->note, "dojo-note");
    gtk_label_set_ellipsize(GTK_LABEL(pane->note), PANGO_ELLIPSIZE_END);
    pane->state_word = gtk_label_new("");
    gtk_widget_add_css_class(pane->state_word, "dojo-state");

    if (pane->initials) {
        GtkWidget *badge = gtk_label_new(pane->initials);
        gtk_widget_add_css_class(badge, "dojo-initials");
        gtk_widget_add_css_class(badge, !strcmp(pane->initials, "π") ? "pi" : pane->initials);
        gtk_box_append(GTK_BOX(pane->header), badge);
    }
    gtk_box_append(GTK_BOX(pane->header), pane->dot);
    gtk_box_append(GTK_BOX(pane->header), pane->name);
    gtk_box_append(GTK_BOX(pane->header), pane->name_entry);
    gtk_box_append(GTK_BOX(pane->header), pane->name_error);
    gtk_box_append(GTK_BOX(pane->header), pane->label);
    gtk_box_append(GTK_BOX(pane->header), pane->words);
    gtk_box_append(GTK_BOX(pane->header), pane->note);
    gtk_box_append(GTK_BOX(pane->header), pane->mark);
    if (review) gtk_box_append(GTK_BOX(pane->header), activity_button(pane));
    gtk_box_append(GTK_BOX(pane->header), pane->state_word);
    pane->reopen = quiet_button("Reopen");
    gtk_widget_set_focusable(pane->reopen, FALSE);
    gtk_widget_set_tooltip_text(pane->reopen, "Connect again and resume this session");
    gtk_widget_set_visible(pane->reopen, FALSE);
    g_signal_connect(pane->reopen, "clicked", G_CALLBACK(on_reopen_pane), pane);
    gtk_box_append(GTK_BOX(pane->header), pane->reopen);
    pane->expand = gtk_button_new();
    gtk_button_set_has_frame(GTK_BUTTON(pane->expand), FALSE);
    gtk_widget_set_focusable(pane->expand, FALSE);
    g_signal_connect(pane->expand, "clicked", G_CALLBACK(on_expand), pane);
    gtk_box_append(GTK_BOX(pane->header), pane->expand);
    gtk_box_append(GTK_BOX(pane->header), close_button(pane, "Close this pane"));

    // Drag a header onto another pane and the two swap places.
    GtkDragSource *drag = gtk_drag_source_new();
    gtk_drag_source_set_actions(drag, GDK_ACTION_MOVE);
    g_signal_connect(drag, "prepare", G_CALLBACK(on_header_drag), pane);
    gtk_widget_add_controller(pane->header, GTK_EVENT_CONTROLLER(drag));
    GtkDropTarget *drop = gtk_drop_target_new(pane_ref_type(), GDK_ACTION_MOVE);
    gtk_event_controller_set_propagation_phase(GTK_EVENT_CONTROLLER(drop), GTK_PHASE_CAPTURE);
    g_signal_connect(drop, "drop", G_CALLBACK(on_pane_dropped), pane);
    gtk_widget_add_controller(pane->box, GTK_EVENT_CONTROLLER(drop));

    terminal_new(pane);
    gtk_box_append(GTK_BOX(pane->box), pane->header);
    if (pane->initials) studio_build(pane);
    else gtk_box_append(GTK_BOX(pane->box), pane->term);

    pane->tab = gtk_toggle_button_new();
    gtk_widget_set_focusable(pane->tab, FALSE);
    gtk_widget_set_focus_on_click(pane->tab, FALSE);
    GtkWidget *tab_row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 5);
    pane->tab_dot = shape_new(app);
    pane->tab_name = gtk_label_new("");
    gtk_widget_add_css_class(pane->tab_name, "dojo-tab-name");
    pane->tab_label = gtk_label_new("");
    gtk_widget_add_css_class(pane->tab_label, "dojo-label");
    gtk_widget_set_valign(pane->tab_label, GTK_ALIGN_CENTER);
    gtk_widget_set_visible(pane->tab_label, FALSE);
    pane->tab_mark = unseen_new(app);
    gtk_box_append(GTK_BOX(tab_row), pane->tab_dot);
    gtk_box_append(GTK_BOX(tab_row), pane->tab_name);
    gtk_box_append(GTK_BOX(tab_row), pane->tab_label);
    gtk_box_append(GTK_BOX(tab_row), pane->tab_mark);
    gtk_button_set_child(GTK_BUTTON(pane->tab), tab_row);
    g_signal_connect(pane->tab, "clicked", G_CALLBACK(on_pane_tab_clicked), pane);
    pane->tab_group = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 2);
    gtk_box_append(GTK_BOX(pane->tab_group), pane->tab);
    gtk_box_append(GTK_BOX(app->tabs), pane->tab_group);
}

DojoPane *dojo_pane_new(DojoApp *app, const char *kind, int local, DojoPaneCallbacks callbacks) {
    DojoPane *pane = g_new0(DojoPane, 1);
    pane->app = app;
    pane->cb = callbacks;
    pane->live = TRUE;
    pane->strip = g_strcmp0(kind, "runner") == 0;
    pane->image_key = uses_image_key(kind, local);
    g_strlcpy(pane->state, "starting", sizeof pane->state);
    if (pane->strip) {
        build_strip(pane);
        g_object_ref_sink(pane->box);
        gtk_box_append(GTK_BOX(app->strips), pane->box);
        g_ptr_array_add(app->panes, pane);
    } else {
        if (callbacks.studio && strcmp(kind, "shell")) {
            pane->initials = !strcmp(kind, "codex") ? "CD" : !strcmp(kind, "claude") ? "CL" :
                !strcmp(kind, "pi") ? "π" : !strcmp(kind, "deshi") ? "DE" : "AG";
            pane->manual_mode = !local || !strcmp(kind, "agy");
        }
        build_cell(pane, local && g_strcmp0(kind, "deshi") == 0);
        g_object_ref_sink(pane->box);
        g_ptr_array_add(app->panes, pane);
        reflow(app);
    }
    return pane;
}

void dojo_pane_feed(DojoPane *pane, const char *bytes, size_t length) {
    if (pane->live) vte_terminal_feed(VTE_TERMINAL(pane->term), bytes, (gssize)length);
}

static void on_issue_clicked(GtkButton *button, gpointer data) {
    DojoPane *pane = data;
    if (pane->cb.issue) pane->cb.issue(pane->cb.ctx);
}

void dojo_pane_link(DojoPane *pane, const char *id) {
    if (pane->review_title) gtk_label_set_text(GTK_LABEL(pane->review_title), "Task and changes");
    GtkWidget *button = gtk_button_new_with_label(id);
    gtk_widget_add_css_class(button, "dojo-issue");
    gtk_widget_set_tooltip_text(button, "Open this item in Bocka");
    gtk_widget_set_focusable(button, FALSE);
    g_signal_connect(button, "clicked", G_CALLBACK(on_issue_clicked), pane);
    gtk_box_append(GTK_BOX(pane->tab_group), button);
}

void dojo_pane_set_header(DojoPane *pane, const char *name, const char *words_markup, const char *note_markup,
                          const char *state, const char *state_word, int unseen, int can_reopen) {
    if (!pane->live || pane->strip) return;
    if (pane->studio) studio_state(pane, name, state);
    gtk_label_set_text(GTK_LABEL(pane->name), name);
    gtk_label_set_markup(GTK_LABEL(pane->words), words_markup);
    gtk_label_set_markup(GTK_LABEL(pane->note), note_markup);
    gtk_widget_set_visible(pane->note, note_markup && *note_markup);
    gtk_label_set_text(GTK_LABEL(pane->state_word), state_word);
    gtk_widget_set_visible(pane->reopen, can_reopen != 0);
    gtk_label_set_text(GTK_LABEL(pane->tab_name), name);
    shape_set(pane->dot, state);
    shape_set(pane->tab_dot, state);
    set_state_class(pane->state_word, "state-", state);
    gtk_widget_set_visible(pane->mark, unseen != 0);
    gtk_widget_set_visible(pane->tab_mark, unseen != 0);
    // Coral around the whole pane while it waits for the owner.
    if (g_strcmp0(state, "prompt") == 0) gtk_widget_add_css_class(pane->box, "prompt");
    else gtk_widget_remove_css_class(pane->box, "prompt");
    if (g_strcmp0(pane->state, state) != 0) {
        g_strlcpy(pane->state, state, sizeof pane->state);
        count_panes(pane->app);
    }
}

void dojo_pane_set_label(DojoPane *pane, const char *label, const char *tab_label, const char *idle, const char *tip) {
    if (!pane->live || pane->strip) return;
    gboolean shown = label && *label, flagged = idle && *idle;
    char *text = flagged ? g_strconcat(label, "  ", idle, NULL) : g_strdup(label ? label : "");
    char *tab_text = flagged ? g_strconcat(tab_label, "  ", idle, NULL) : g_strdup(tab_label ? tab_label : "");
    gtk_label_set_text(GTK_LABEL(pane->label), text);
    gtk_label_set_text(GTK_LABEL(pane->tab_label), tab_text);
    g_free(text);
    g_free(tab_text);
    GtkWidget *both[2] = { pane->label, pane->tab_label };
    for (int i = 0; i < 2; i++) {
        gtk_widget_set_visible(both[i], shown);
        gtk_widget_set_tooltip_text(both[i], tip);
        if (flagged) gtk_widget_add_css_class(both[i], "flagged");
        else gtk_widget_remove_css_class(both[i], "flagged");
    }
}

void dojo_pane_show_alone(DojoPane *pane) {
    if (pane->live && !pane->strip) show_tab(pane->app, pane);
}

int dojo_pane_is_alone(DojoPane *pane) {
    return pane->live && solo(pane->app) == pane;
}

int dojo_app_shows_one(DojoApp *app) {
    return solo(app) != NULL;
}

void dojo_app_show_all(DojoApp *app) {
    show_tab(app, NULL);
}

int dojo_pane_has_keys(DojoPane *pane) {
    return pane->live && gtk_widget_has_focus(pane_input(pane)) && gtk_window_is_active(GTK_WINDOW(pane->app->window));
}

int dojo_pane_is_focused(DojoPane *pane) {
    return pane && pane->live && !pane->strip && (gtk_widget_has_focus(pane_input(pane)) || pane->app->key_pane == pane);
}

void dojo_pane_get_size(DojoPane *pane, int *columns, int *rows) {
    *columns = (int)vte_terminal_get_column_count(VTE_TERMINAL(pane->term));
    *rows = (int)vte_terminal_get_row_count(VTE_TERMINAL(pane->term));
}

void dojo_pane_focus(DojoPane *pane) {
    if (pane->live && !pane->strip) gtk_widget_grab_focus(pane_input(pane));
}

void dojo_pane_set_font_size(DojoPane *pane, double points) {
    if (pane->live) apply_font(pane, points);
}

void dojo_app_set_font_size(DojoApp *app, double points) {
    app->font_points = points;
}

void dojo_pane_remove(DojoPane *pane) {
    if (!pane->live) return;
    pane->live = FALSE;
    memset(&pane->cb, 0, sizeof pane->cb);
    DojoApp *app = pane->app;
    g_ptr_array_remove(app->panes, pane);
    GtkWidget *parent = gtk_widget_get_parent(pane->box);
    if (parent) gtk_box_remove(GTK_BOX(parent), pane->box);
    if (pane->tab_group) gtk_box_remove(GTK_BOX(app->tabs), pane->tab_group);
    // Its tab goes with it; the grid shows what is left.
    if (solo(app) == pane) app->shown = (DojoShown){DOJO_SHOWN_ALL, NULL};
    if (app->key_pane == pane) app->key_pane = NULL;
    if (!pane->strip) reflow(app);
    // the last reference: the widgets go, and the struct with them
    g_object_unref(pane->box);
}

// MARK: the picker

// The plus button opens a terminal for the chosen agent, host and folder.
struct Picker {
    DojoApp *app;
    GtkWidget *window;
    GtkWidget *segments[5];
    GtkWidget *host;
    GtkWidget *host_recent;
    GtkWidget *folder;
    GtkWidget *folder_recent;
    GtkWidget *choose;
    GtkWidget *name;
    GtkWidget *unrestricted;
    GtkWidget *unattended;
    gboolean skip_before_worker;
    GtkWidget *note;
    // For Pi and Deshi: which Runner the pane will use. Text, not a control: Runner is set up in its tab.
    GtkWidget *runner_line;
    GtkWidget *error;
};

static const char *KIND_TITLES[5] = { "Claude", "Codex", "pi", "Antigravity", "Deshi" };
static const char *KIND_NAMES[5] = { "claude", "codex", "pi", "agy", "deshi" };

static const char *picker_kind(Picker *picker) {
    for (int i = 0; i < 5; i++) {
        if (gtk_toggle_button_get_active(GTK_TOGGLE_BUTTON(picker->segments[i]))) return KIND_NAMES[i];
    }
    return KIND_NAMES[0];
}

static void picker_worker_toggled(GtkCheckButton *button, gpointer data) {
    Picker *picker = data;
    GtkCheckButton *skip = GTK_CHECK_BUTTON(picker->unrestricted);
    gboolean worker = gtk_check_button_get_active(button);
    if (worker) picker->skip_before_worker = gtk_check_button_get_active(skip);
    gtk_check_button_set_active(skip, worker ? FALSE : picker->skip_before_worker);
    gtk_widget_set_sensitive(picker->unrestricted, !worker);
}

static gboolean picker_remote(Picker *picker) {
    char *host = g_strstrip(g_strdup(gtk_editable_get_text(GTK_EDITABLE(picker->host))));
    gboolean remote = *host != 0;
    g_free(host);
    return remote;
}

static void picker_close(Picker *picker) {
    gtk_window_destroy(GTK_WINDOW(picker->window));
}

typedef struct {
    Picker *picker;
    GtkWidget *entry;
    GtkWidget *popover;
    char *value;
} Recent;

static void recent_free(gpointer data, GClosure *closure) {
    Recent *recent = data;
    g_free(recent->value);
    g_free(recent);
}

static void on_recent_clicked(GtkButton *button, gpointer data) {
    Recent *recent = data;
    gtk_popover_popdown(GTK_POPOVER(recent->popover));
    gtk_editable_set_text(GTK_EDITABLE(recent->entry), recent->value);
}

static void picker_sync(Picker *picker, gboolean opening, gboolean tick);

// A menu button's list: one flat row for each line inside a bounded scrolled window so long model lists
// stay within the display on Wayland and remain clickable. Returns how many rows there are.
static int fill_list(Picker *picker, GtkWidget *menu, GtkWidget *entry, const char *lines, gboolean short_names,
                     GCallback clicked, char **cache_key) {
    const char *safe = lines ? lines : "";
    int count = 0;
    char **each = g_strsplit(safe, "\n", -1);
    for (char **line = each; *line; line++) {
        if (**line) count++;
    }
    if (cache_key && *cache_key && g_strcmp0(*cache_key, safe) == 0) {
        g_strfreev(each);
        return count;
    }
    GtkPopover *existing = gtk_menu_button_get_popover(GTK_MENU_BUTTON(menu));
    if (existing && gtk_widget_get_visible(GTK_WIDGET(existing))) {
        g_strfreev(each);
        return count;
    }
    if (cache_key) {
        g_free(*cache_key);
        *cache_key = g_strdup(safe);
    }

    GtkWidget *popover = gtk_popover_new();
    GtkWidget *column = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    for (char **line = each; *line; line++) {
        if (!**line) continue;
        char **fields = g_strsplit(*line, "\t", 2);
        char *shown = fields[1] ? g_strdup(fields[1]) : short_names ? g_path_get_basename(fields[0]) : g_strdup(fields[0]);
        GtkWidget *row = gtk_button_new_with_label(shown);
        gtk_button_set_has_frame(GTK_BUTTON(row), FALSE);
        gtk_widget_set_halign(gtk_button_get_child(GTK_BUTTON(row)), GTK_ALIGN_START);
        if (fields[0] && *fields[0]) gtk_widget_set_tooltip_text(row, fields[0]);
        Recent *recent = g_new0(Recent, 1);
        recent->picker = picker;
        recent->entry = entry;
        recent->popover = popover;
        recent->value = g_strdup(fields[0] ? fields[0] : "");
        g_signal_connect_data(row, "clicked", clicked, recent, recent_free, 0);
        gtk_box_append(GTK_BOX(column), row);
        g_free(shown);
        g_strfreev(fields);
    }
    g_strfreev(each);

    GtkWidget *scroll = gtk_scrolled_window_new();
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(scroll), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
    gtk_scrolled_window_set_propagate_natural_width(GTK_SCROLLED_WINDOW(scroll), TRUE);
    gtk_scrolled_window_set_propagate_natural_height(GTK_SCROLLED_WINDOW(scroll), TRUE);
    gtk_scrolled_window_set_max_content_height(GTK_SCROLLED_WINDOW(scroll), 320);
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(scroll), column);
    gtk_popover_set_child(GTK_POPOVER(popover), scroll);
    gtk_menu_button_set_popover(GTK_MENU_BUTTON(menu), popover);
    return count;
}

// Asks what to show for the agent chosen and the host typed, and shows it. `tick`: the box takes the tick
// the agent was last opened with, as when the picker opens or another agent is chosen.
static void picker_sync(Picker *picker, gboolean opening, gboolean tick) {
    DojoApp *app = picker->app;
    DojoPickerInfo info = { 0 };
    info.can_ask = 1;
    if (app->cb.picker) {
        app->cb.picker(app->cb.ctx, picker_kind(picker), gtk_editable_get_text(GTK_EDITABLE(picker->host)), opening, &info);
    }
    gboolean remote = picker_remote(picker);

    gtk_entry_set_placeholder_text(GTK_ENTRY(picker->name), info.name_hint);
    free(info.name_hint);
    // The folder panel and the recent folders are this machine's; on a host, the path is typed as it is there.
    gtk_entry_set_placeholder_text(GTK_ENTRY(picker->folder), remote ? "Its home folder on that host" : "Your home folder");
    gtk_widget_set_sensitive(picker->choose, !remote);

    gtk_label_set_text(GTK_LABEL(picker->note), info.note ? info.note : "");
    gtk_widget_set_visible(picker->note, info.note && *info.note);
    // An agent with no prompts to skip: the box shows how it runs and cannot be changed.
    gboolean deshi = g_str_equal(picker_kind(picker), "deshi");
    gtk_widget_set_visible(picker->unattended, deshi);
    if (!deshi) gtk_check_button_set_active(GTK_CHECK_BUTTON(picker->unattended), FALSE);
    gtk_widget_set_sensitive(picker->unrestricted, info.can_ask && !gtk_check_button_get_active(GTK_CHECK_BUTTON(picker->unattended)));
    if (!info.can_ask) gtk_check_button_set_active(GTK_CHECK_BUTTON(picker->unrestricted), TRUE);
    else if (tick && !gtk_check_button_get_active(GTK_CHECK_BUTTON(picker->unattended)))
        gtk_check_button_set_active(GTK_CHECK_BUTTON(picker->unrestricted), info.ticked);

    int hosts = fill_list(picker, picker->host_recent, picker->host, info.recent_hosts, FALSE, G_CALLBACK(on_recent_clicked), NULL);
    gtk_widget_set_visible(picker->host_recent, hosts > 0);
    int folders = fill_list(picker, picker->folder_recent, picker->folder, info.recent_folders, TRUE, G_CALLBACK(on_recent_clicked), NULL);
    gtk_widget_set_visible(picker->folder_recent, folders > 0 && !remote);

    gtk_label_set_text(GTK_LABEL(picker->runner_line), info.runner_line ? info.runner_line : "");
    gtk_widget_set_visible(picker->runner_line, info.runner_line && *info.runner_line);

    free(info.note);
    free(info.recent_hosts);
    free(info.recent_folders);
    free(info.runner_line);
}

// Opens a pane of `kind`, or says in the card why not.
static void picker_add(Picker *picker, const char *kind) {
    DojoApp *app = picker->app;
    char *problem = app->cb.add ? app->cb.add(app->cb.ctx, kind,
                                              gtk_editable_get_text(GTK_EDITABLE(picker->host)),
                                              gtk_editable_get_text(GTK_EDITABLE(picker->folder)),
                                              gtk_editable_get_text(GTK_EDITABLE(picker->name)),
                                              gtk_check_button_get_active(GTK_CHECK_BUTTON(picker->unrestricted)),
                                              gtk_check_button_get_active(GTK_CHECK_BUTTON(picker->unattended))) : NULL;
    if (problem) {
        gtk_label_set_text(GTK_LABEL(picker->error), problem);
        gtk_widget_set_visible(picker->error, TRUE);
        free(problem);
        return;
    }
    picker_close(picker);
}

static void picker_open(GtkWidget *widget, gpointer data) {
    Picker *picker = data;
    picker_add(picker, picker_kind(picker));
}

static void picker_cancel(GtkWidget *widget, gpointer data) {
    picker_close(data);
}

static void on_segment_toggled(GtkToggleButton *button, gpointer data) {
    // each agent starts with the tick it was last opened with (D21.1)
    if (gtk_toggle_button_get_active(button)) picker_sync(data, FALSE, TRUE);
}

static void on_host_changed(GtkEditable *editable, gpointer data) {
    picker_sync(data, FALSE, FALSE);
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
    picker_close(data);
    return TRUE;
}

static void picker_gone(gpointer data) {
    Picker *picker = data;
    if (picker->app->picker == picker) picker->app->picker = NULL;
    g_free(picker);
}

static GtkWidget *field_label(const char *text) {
    GtkWidget *label = gtk_label_new(text);
    gtk_widget_add_css_class(label, "dojo-muted");
    gtk_label_set_xalign(GTK_LABEL(label), 1);
    return label;
}

static GtkWidget *field_entry(const char *placeholder) {
    GtkWidget *entry = gtk_entry_new();
    gtk_widget_add_css_class(entry, "dojo-entry");
    gtk_entry_set_placeholder_text(GTK_ENTRY(entry), placeholder);
    gtk_entry_set_activates_default(GTK_ENTRY(entry), TRUE);
    gtk_widget_set_hexpand(entry, TRUE);
    return entry;
}

// The clock at a field's right: the values used before.
static GtkWidget *recent_button(void) {
    GtkWidget *menu = gtk_menu_button_new();
    gtk_menu_button_set_icon_name(GTK_MENU_BUTTON(menu), "document-open-recent-symbolic");
    gtk_menu_button_set_has_frame(GTK_MENU_BUTTON(menu), FALSE);
    gtk_widget_set_tooltip_text(menu, "Used before");
    gtk_widget_set_visible(menu, FALSE);
    return menu;
}

static GtkWidget *quiet_button(const char *label) {
    GtkWidget *button = gtk_button_new_with_label(label);
    gtk_widget_add_css_class(button, "dojo-quiet");
    return button;
}

static GtkWidget *card_new(void) {
    GtkWidget *card = gtk_box_new(GTK_ORIENTATION_VERTICAL, 10);
    gtk_widget_add_css_class(card, "dojo-card");
    return card;
}

static GtkWidget *wrapped_label(const char *class) {
    GtkWidget *label = gtk_label_new("");
    gtk_widget_add_css_class(label, class);
    gtk_label_set_wrap(GTK_LABEL(label), TRUE);
    gtk_label_set_xalign(GTK_LABEL(label), 0);
    gtk_label_set_max_width_chars(GTK_LABEL(label), 60);
    return label;
}

void dojo_app_refresh_picker(DojoApp *app) {
    if (app->picker) picker_sync(app->picker, FALSE, FALSE);
}

void dojo_app_open_picker(DojoApp *app) {
    if (app->picker) {
        gtk_window_present(GTK_WINDOW(app->picker->window));
        return;
    }
    Picker *picker = g_new0(Picker, 1);
    picker->app = app;
    app->picker = picker;
    picker->window = gtk_window_new();
    gtk_widget_add_css_class(picker->window, "dojo");
    gtk_widget_add_css_class(picker->window, "dojo-sheet");
    gtk_window_set_title(GTK_WINDOW(picker->window), "New terminal");
    gtk_window_set_transient_for(GTK_WINDOW(picker->window), GTK_WINDOW(app->window));
    gtk_window_set_modal(GTK_WINDOW(picker->window), TRUE);
    gtk_window_set_default_size(GTK_WINDOW(picker->window), 540, -1);
    gtk_window_set_resizable(GTK_WINDOW(picker->window), FALSE);
    // A sheet: no title bar of its own, its heading is inside it.
    GtkWidget *no_bar = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
    gtk_widget_set_visible(no_bar, FALSE);
    gtk_window_set_titlebar(GTK_WINDOW(picker->window), no_bar);
    g_object_set_data_full(G_OBJECT(picker->window), "dojo-picker", picker, picker_gone);

    GtkWidget *sheet = gtk_box_new(GTK_ORIENTATION_VERTICAL, 12);
    gtk_widget_set_margin_top(sheet, 20);
    gtk_widget_set_margin_bottom(sheet, 20);
    gtk_widget_set_margin_start(sheet, 20);
    gtk_widget_set_margin_end(sheet, 20);

    GtkWidget *heading = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    GtkWidget *title = gtk_label_new("New terminal");
    gtk_widget_add_css_class(title, "dojo-headline");
    gtk_box_append(GTK_BOX(heading), mark_new(22));
    gtk_box_append(GTK_BOX(heading), title);
    gtk_box_append(GTK_BOX(sheet), heading);

    // The coding agent and where it runs, with Open and Cancel. Runner on this computer and on SSH hosts is
    // started from the Runner tab: this sheet only opens terminals.
    GtkWidget *agent = card_new();
    GtkWidget *segments = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
    gtk_widget_add_css_class(segments, "dojo-segments");
    for (int i = 0; i < 5; i++) {
        picker->segments[i] = gtk_toggle_button_new_with_label(KIND_TITLES[i]);
        if (i > 0) gtk_toggle_button_set_group(GTK_TOGGLE_BUTTON(picker->segments[i]), GTK_TOGGLE_BUTTON(picker->segments[0]));
        gtk_box_append(GTK_BOX(segments), picker->segments[i]);
    }
    gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(picker->segments[0]), TRUE);
    gtk_box_append(GTK_BOX(agent), segments);

    picker->host = field_entry("This machine");
    picker->host_recent = recent_button();
    picker->folder = field_entry("Your home folder");
    picker->folder_recent = recent_button();
    picker->name = field_entry("claude-1");
    picker->unrestricted = gtk_check_button_new_with_label("Skip permission prompts");
    picker->unattended = gtk_check_button_new_with_label("Unattended worker (auto tools, refuse prompts)");
    gtk_widget_add_css_class(picker->unrestricted, "dojo-check");
    gtk_widget_add_css_class(picker->unattended, "dojo-check");
    g_signal_connect(picker->unattended, "toggled", G_CALLBACK(picker_worker_toggled), picker);
    picker->choose = quiet_button("Choose");
    g_signal_connect(picker->choose, "clicked", G_CALLBACK(picker_choose_folder), picker);

    GtkWidget *host_row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
    gtk_box_append(GTK_BOX(host_row), picker->host);
    gtk_box_append(GTK_BOX(host_row), picker->host_recent);
    GtkWidget *folder_row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
    gtk_box_append(GTK_BOX(folder_row), picker->folder);
    gtk_box_append(GTK_BOX(folder_row), picker->folder_recent);
    gtk_box_append(GTK_BOX(folder_row), picker->choose);

    GtkWidget *grid = gtk_grid_new();
    gtk_grid_set_row_spacing(GTK_GRID(grid), 8);
    gtk_grid_set_column_spacing(GTK_GRID(grid), 10);
    gtk_grid_attach(GTK_GRID(grid), field_label("Host"), 0, 0, 1, 1);
    gtk_grid_attach(GTK_GRID(grid), host_row, 1, 0, 1, 1);
    gtk_grid_attach(GTK_GRID(grid), field_label("Folder"), 0, 1, 1, 1);
    gtk_grid_attach(GTK_GRID(grid), folder_row, 1, 1, 1, 1);
    gtk_grid_attach(GTK_GRID(grid), field_label("Name"), 0, 2, 1, 1);
    gtk_grid_attach(GTK_GRID(grid), picker->name, 1, 2, 1, 1);
    gtk_grid_attach(GTK_GRID(grid), picker->unrestricted, 1, 3, 1, 1);
    gtk_grid_attach(GTK_GRID(grid), picker->unattended, 1, 4, 1, 1);
    gtk_box_append(GTK_BOX(agent), grid);

    // what the tickbox does, in plain words
    picker->note = wrapped_label("dojo-caption");
    gtk_box_append(GTK_BOX(agent), picker->note);
    picker->runner_line = wrapped_label("dojo-caption");
    gtk_box_append(GTK_BOX(agent), picker->runner_line);
    picker->error = wrapped_label("dojo-note");
    gtk_widget_set_visible(picker->error, FALSE);
    gtk_box_append(GTK_BOX(agent), picker->error);

    GtkWidget *cancel = quiet_button("Cancel");
    GtkWidget *open = gtk_button_new_with_label("Open");
    gtk_widget_add_css_class(open, "dojo-primary");
    g_signal_connect(cancel, "clicked", G_CALLBACK(picker_cancel), picker);
    g_signal_connect(open, "clicked", G_CALLBACK(picker_open), picker);
    GtkWidget *buttons = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    gtk_widget_set_halign(buttons, GTK_ALIGN_END);
    gtk_box_append(GTK_BOX(buttons), cancel);
    gtk_box_append(GTK_BOX(buttons), open);
    gtk_box_append(GTK_BOX(agent), buttons);
    gtk_box_append(GTK_BOX(sheet), agent);

    GtkEventController *keys = gtk_event_controller_key_new();
    g_signal_connect(keys, "key-pressed", G_CALLBACK(picker_key), picker);
    gtk_widget_add_controller(picker->window, keys);

    // The sheet is as wide as the Mac's, whatever its rows hold: a row that would ask for more (the Runner
    // line names the host as it is typed) is given the sheet's width and wraps. Without this the window,
    // which follows what it holds, changed its width with every character of a host.
    GtkWidget *fixed = gtk_scrolled_window_new();
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(fixed), GTK_POLICY_EXTERNAL, GTK_POLICY_NEVER);
    gtk_scrolled_window_set_propagate_natural_width(GTK_SCROLLED_WINDOW(fixed), FALSE);
    gtk_scrolled_window_set_propagate_natural_height(GTK_SCROLLED_WINDOW(fixed), TRUE);
    gtk_scrolled_window_set_min_content_width(GTK_SCROLLED_WINDOW(fixed), 540);
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(fixed), sheet);
    gtk_window_set_child(GTK_WINDOW(picker->window), fixed);
    gtk_window_set_default_widget(GTK_WINDOW(picker->window), open);
    picker_sync(picker, TRUE, TRUE);
    for (int i = 0; i < 5; i++) g_signal_connect(picker->segments[i], "toggled", G_CALLBACK(on_segment_toggled), picker);
    g_signal_connect(picker->host, "changed", G_CALLBACK(on_host_changed), picker);
    gtk_window_present(GTK_WINDOW(picker->window));
    gtk_widget_grab_focus(picker->host);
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

static void quit_now(DojoApp *app) {
    app->quitting = TRUE;
    if (app->window_visible_reported != 0) {
        app->window_visible_reported = 0;
        if (app->cb.window_visible) app->cb.window_visible(app->cb.ctx, 0);
    }
    if (app->cb.closing) app->cb.closing(app->cb.ctx);
    if (app->size_timer) { g_source_remove(app->size_timer); app->size_timer = 0; }
}

static void on_quit_answer(GObject *source, GAsyncResult *result, gpointer data) {
    DojoApp *app = data;
    int chosen = gtk_alert_dialog_choose_finish(GTK_ALERT_DIALOG(source), result, NULL);
    if (chosen != 0) return;
    quit_now(app);
    gtk_window_destroy(GTK_WINDOW(app->window));
}

// Closing the window with sessions running ends every one of them, so it asks first.
static gboolean on_close_request(GtkWindow *window, gpointer data) {
    DojoApp *app = data;
    if (app->quitting) return FALSE;
    // First whether the window may go at all: an edit in the plan that is not saved keeps it, and the
    // sessions are not asked about, since nothing is ending.
    if (app->cb.may_close && app->cb.may_close(app->cb.ctx) == 0) return TRUE;
    int live = app->cb.live ? app->cb.live(app->cb.ctx) : 0;
    gboolean drafts = FALSE;
    for (guint i = 0; i < app->panes->len; i++) {
        if (studio_draft(g_ptr_array_index(app->panes, i))) drafts = TRUE;
    }
    if (live <= 0 && !drafts) {
        quit_now(app);
        return FALSE;
    }
    GtkAlertDialog *dialog = gtk_alert_dialog_new("Quit Xyntetik Dojo?");
    char *detail = live == 1 ? g_strdup("One session is still running; quitting ends it.")
                             : g_strdup_printf("%d sessions are still running; quitting ends them all.", live);
    if (drafts) {
        char *combined = g_strconcat(live > 0 ? detail : "", live > 0 ? " " : "", "Quitting discards unsent Studio drafts.", NULL);
        g_free(detail);
        detail = combined;
    }
    gtk_alert_dialog_set_detail(dialog, detail);
    g_free(detail);
    const char *buttons[] = { "Quit", "Cancel", NULL };
    gtk_alert_dialog_set_buttons(dialog, buttons);
    gtk_alert_dialog_set_default_button(dialog, drafts ? 1 : 0);
    gtk_alert_dialog_set_cancel_button(dialog, 1);
    gtk_alert_dialog_set_modal(dialog, TRUE);
    gtk_alert_dialog_choose(dialog, window, NULL, on_quit_answer, app);
    g_object_unref(dialog);
    return TRUE;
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
    // Text size for every pane, as in any terminal: Ctrl with plus, minus or 0 (Shift or not, since plus
    // is a shifted key on many layouts).
    if ((held & ~GDK_SHIFT_MASK) == GDK_CONTROL_MASK && app->cb.zoom) {
        int step = keyval == GDK_KEY_plus || keyval == GDK_KEY_equal || keyval == GDK_KEY_KP_Add ? 1
                 : keyval == GDK_KEY_minus || keyval == GDK_KEY_underscore || keyval == GDK_KEY_KP_Subtract ? -1
                 : keyval == GDK_KEY_0 || keyval == GDK_KEY_KP_0 ? 0 : 2;
        // Ctrl-Shift-0 and the like belong to no one here; plain Ctrl-0 only.
        if (step != 2 && !(step == 0 && (held & GDK_SHIFT_MASK))) {
            app->cb.zoom(app->cb.ctx, step);
            return TRUE;
        }
    }
    // Alt+B: the plan's tab. Alt+1 stays All, whatever stands before it in the strip.
    if (held == GDK_ALT_MASK && (keyval == GDK_KEY_b || keyval == GDK_KEY_B) && app->plan_tab) {
        dojo_app_show_plan(app);
        return TRUE;
    }
    gboolean number = held == GDK_ALT_MASK && keyval >= GDK_KEY_1 && keyval <= GDK_KEY_9;
    gboolean step = held == GDK_CONTROL_MASK && (keyval == GDK_KEY_Page_Down || keyval == GDK_KEY_Page_Up);
    if (!number && !step) return FALSE;
    GPtrArray *list = agents(app);
    gboolean taken = list->len > 0 || app->plan_tab != NULL || app->runner_tab != NULL;
    if (taken && number) {
        guint place = keyval - GDK_KEY_1;
        if (place == 0) show_tab(app, NULL);
        else if (place - 1 < list->len) show_tab(app, g_ptr_array_index(list, place - 1));
    } else if (taken) {
        step_tab(app, keyval == GDK_KEY_Page_Down ? 1 : -1);
    }
    g_ptr_array_free(list, TRUE);
    return taken;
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

// The window with no pane in it: the mark, the wordmark, and what to press.
static GtkWidget *empty_new(void) {
    GtkWidget *column = gtk_box_new(GTK_ORIENTATION_VERTICAL, 12);
    gtk_widget_set_halign(column, GTK_ALIGN_CENTER);
    gtk_widget_set_valign(column, GTK_ALIGN_CENTER);
    GtkWidget *mark = mark_new(96);
    gtk_widget_set_halign(mark, GTK_ALIGN_CENTER);
    GtkWidget *wordmark = gtk_label_new(NULL);
    gtk_label_set_markup(GTK_LABEL(wordmark), "<span foreground=\"#148879\">x</span>yntetik");
    gtk_widget_add_css_class(wordmark, "dojo-wordmark");
    GtkWidget *sub = gtk_label_new("Dojo");
    gtk_widget_add_css_class(sub, "dojo-sub");
    GtkWidget *hint = gtk_label_new("Choose New pane to open a terminal here or on another machine.");
    gtk_widget_add_css_class(hint, "dojo-muted");
    gtk_widget_set_margin_top(hint, 10);
    gtk_box_append(GTK_BOX(column), mark);
    gtk_box_append(GTK_BOX(column), wordmark);
    gtk_box_append(GTK_BOX(column), sub);
    gtk_box_append(GTK_BOX(column), hint);
    return column;
}

// MARK: the screen (D77)

// While the screen is off, a frame the window commits is never shown, and mutter keeps its presentation
// feedback until the screen is on again; then it sends every one at once, 20 bytes a frame, and past 1 MiB
// queued for one client it cuts the client off, every pane with it. So the window learns the screen's state
// from the session bus and stops painting while it is off or shielded (the decision is ScreenPower's).

static void screen_report(DojoApp *app) {
    if (app->cb.screen) app->cb.screen(app->cb.ctx, app->power_save, app->shielded);
}

static void on_power_changed(GDBusConnection *bus, const char *sender, const char *path, const char *interface,
                             const char *signal, GVariant *parameters, gpointer data) {
    DojoApp *app = data;
    const char *changed_interface = NULL;
    GVariant *changed = NULL;
    if (!g_variant_is_of_type(parameters, G_VARIANT_TYPE("(sa{sv}as)"))) return;
    g_variant_get(parameters, "(&s@a{sv}@as)", &changed_interface, &changed, NULL);
    int mode;
    if (g_strcmp0(changed_interface, "org.gnome.Mutter.DisplayConfig") == 0 &&
        g_variant_lookup(changed, "PowerSaveMode", "i", &mode)) {
        app->power_save = mode;
        screen_report(app);
    }
    g_variant_unref(changed);
}

static void on_shield_changed(GDBusConnection *bus, const char *sender, const char *path, const char *interface,
                              const char *signal, GVariant *parameters, gpointer data) {
    DojoApp *app = data;
    gboolean active;
    if (!g_variant_is_of_type(parameters, G_VARIANT_TYPE("(b)"))) return;
    g_variant_get(parameters, "(b)", &active);
    app->shielded = active ? 1 : 0;
    screen_report(app);
}

// The state at start; an answer that does not come (no mutter, no screen saver) leaves the screen on.
static void on_power_read(GObject *source, GAsyncResult *result, gpointer data) {
    DojoApp *app = data;
    GVariant *reply = g_dbus_connection_call_finish(G_DBUS_CONNECTION(source), result, NULL);
    if (!reply) return;
    GVariant *value = NULL;
    g_variant_get(reply, "(v)", &value);
    if (value && g_variant_is_of_type(value, G_VARIANT_TYPE_INT32)) {
        app->power_save = g_variant_get_int32(value);
        screen_report(app);
    }
    if (value) g_variant_unref(value);
    g_variant_unref(reply);
}

static void on_shield_read(GObject *source, GAsyncResult *result, gpointer data) {
    DojoApp *app = data;
    GVariant *reply = g_dbus_connection_call_finish(G_DBUS_CONNECTION(source), result, NULL);
    if (!reply) return;
    gboolean active = FALSE;
    if (g_variant_is_of_type(reply, G_VARIANT_TYPE("(b)"))) g_variant_get(reply, "(b)", &active);
    app->shielded = active ? 1 : 0;
    screen_report(app);
    g_variant_unref(reply);
}

static void screen_watch_start(DojoApp *app) {
    app->bus = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, NULL);
    if (!app->bus) return;
    app->power_watch = g_dbus_connection_signal_subscribe(app->bus, "org.gnome.Mutter.DisplayConfig",
        "org.freedesktop.DBus.Properties", "PropertiesChanged", "/org/gnome/Mutter/DisplayConfig",
        "org.gnome.Mutter.DisplayConfig", G_DBUS_SIGNAL_FLAGS_NONE, on_power_changed, app, NULL);
    app->shield_watch = g_dbus_connection_signal_subscribe(app->bus, "org.gnome.ScreenSaver",
        "org.gnome.ScreenSaver", "ActiveChanged", "/org/gnome/ScreenSaver", NULL, G_DBUS_SIGNAL_FLAGS_NONE,
        on_shield_changed, app, NULL);
    g_dbus_connection_call(app->bus, "org.gnome.Mutter.DisplayConfig", "/org/gnome/Mutter/DisplayConfig",
        "org.freedesktop.DBus.Properties", "Get", g_variant_new("(ss)", "org.gnome.Mutter.DisplayConfig", "PowerSaveMode"),
        G_VARIANT_TYPE("(v)"), G_DBUS_CALL_FLAGS_NO_AUTO_START, 5000, NULL, on_power_read, app);
    g_dbus_connection_call(app->bus, "org.gnome.ScreenSaver", "/org/gnome/ScreenSaver", "org.gnome.ScreenSaver",
        "GetActive", NULL, G_VARIANT_TYPE("(b)"), G_DBUS_CALL_FLAGS_NO_AUTO_START, 5000, NULL, on_shield_read, app);
}

// The window is going: no more answers reach a content that is gone.
static void screen_watch_stop(DojoApp *app) {
    if (app->bus) {
        if (app->power_watch) g_dbus_connection_signal_unsubscribe(app->bus, app->power_watch);
        if (app->shield_watch) g_dbus_connection_signal_unsubscribe(app->bus, app->shield_watch);
        app->power_watch = app->shield_watch = 0;
    }
    app->content = NULL;
}

static void on_window_destroy(GtkWidget *window, gpointer data) {
    screen_watch_stop(data);
}

// A surface renders only when something on it is drawn (a frame clock's cycle can pass with nothing to draw),
// and each render is a frame the compositor is given. An emission hook sees every one, before any handler.
static gboolean count_render(GSignalInvocationHint *hint, guint n_values, const GValue *values, gpointer data) {
    ((DojoApp *)data)->frames++;
    return TRUE;
}

static void update_window_visibility(DojoApp *app) {
    if (!app->window || app->quitting) return;
    gboolean visible = gtk_widget_get_mapped(app->window) && (!app->content || gtk_widget_get_visible(app->content));
    GtkNative *native = gtk_widget_get_native(app->window);
    GdkSurface *surface = native ? gtk_native_get_surface(native) : NULL;
    if (surface) {
        if (!gdk_surface_get_mapped(surface)) visible = FALSE;
        if (GDK_IS_TOPLEVEL(surface) && (gdk_toplevel_get_state(GDK_TOPLEVEL(surface)) & GDK_TOPLEVEL_STATE_MINIMIZED)) {
            visible = FALSE;
        }
    }
    int flag = visible ? 1 : 0;
    if (app->window_visible_reported == flag) return;
    app->window_visible_reported = flag;
    if (app->cb.window_visible) app->cb.window_visible(app->cb.ctx, flag);
}

static void on_window_surface_notify(GObject *surface, GParamSpec *pspec, gpointer data) {
    update_window_visibility(data);
}

static void on_window_realized(GtkWidget *window, gpointer data) {
    DojoApp *app = data;
    GtkNative *native = gtk_widget_get_native(window);
    GdkSurface *surface = native ? gtk_native_get_surface(native) : NULL;
    if (!surface) return;
    g_signal_connect(surface, "notify::mapped", G_CALLBACK(on_window_surface_notify), app);
    if (GDK_IS_TOPLEVEL(surface)) {
        g_signal_connect(surface, "notify::state", G_CALLBACK(on_window_surface_notify), app);
    }
    update_window_visibility(app);
}

void dojo_app_set_painting(DojoApp *app, int paints) {
    if (app->content) gtk_widget_set_visible(app->content, paints != 0);
    update_window_visibility(app);
}

unsigned long dojo_app_frames(DojoApp *app) {
    return app->frames;
}

static GtkWidget *build_status_bar(DojoApp *app);

// The desktop setting is read only. Explicit choices apply to this process alone.
static gboolean desktop_is_dark(DojoApp *app) {
    GtkSettings *settings = gtk_settings_get_default();
    if (g_object_class_find_property(G_OBJECT_GET_CLASS(settings), "gtk-interface-color-scheme")) {
        int scheme;
        g_object_get(settings, "gtk-interface-color-scheme", &scheme, NULL);
        // Older supported GTK versions have no GtkInterfaceColorScheme.
        GParamSpec *spec = g_object_class_find_property(G_OBJECT_GET_CLASS(settings), "gtk-interface-color-scheme");
        GEnumClass *values = G_PARAM_SPEC_ENUM(spec)->enum_class;
        GEnumValue *value = g_enum_get_value(values, scheme);
        if (value && g_str_equal(value->value_nick, "dark")) return TRUE;
        if (value && g_str_equal(value->value_nick, "light")) return FALSE;
    }
    if (app->desktop) {
        char *choice = g_settings_get_string(app->desktop, "color-scheme");
        gboolean dark = g_str_equal(choice, "prefer-dark");
        gboolean light = g_str_equal(choice, "prefer-light");
        g_free(choice);
        if (dark || light) return dark;
    }
    char *theme = NULL;
    g_object_get(settings, "gtk-theme-name", &theme, NULL);
    gboolean dark = theme && (strstr(theme, "dark") || strstr(theme, "Dark"));
    g_free(theme);
    return dark;
}

int dojo_app_is_dark(DojoApp *app) { return app->dark; }

static void apply_appearance(DojoApp *app) {
    app->dark = app->preference == 0 ? desktop_is_dark(app) : app->preference == 2;
    GString *css = g_string_new(NULL);
    for (size_t i = 0; i < G_N_ELEMENTS(colors); i++) {
        g_string_append_printf(css, "@define-color dojo_%s %s;\n", colors[i].role,
                               app->dark ? colors[i].dark : colors[i].light);
    }
    g_string_append(css, PLAN_PALETTE);
    g_string_append(css, STYLE);
    gtk_css_provider_load_from_string(app->style, css->str);
    g_string_free(css, TRUE);
    g_object_set(gtk_settings_get_default(), "gtk-application-prefer-dark-theme", app->dark, NULL);
    light_panes(app);
    if (app->window && app->cb.palette_changed) app->cb.palette_changed(app->cb.ctx);
}

static void desktop_changed(GObject *sender, gpointer property, gpointer data) {
    DojoApp *app = data;
    if (app->preference == 0 && app->dark != desktop_is_dark(app)) apply_appearance(app);
}

static void observe_desktop(DojoApp *app) {
    GtkSettings *settings = gtk_settings_get_default();
    g_signal_connect(settings, "notify::gtk-interface-color-scheme", G_CALLBACK(desktop_changed), app);
    g_signal_connect(settings, "notify::gtk-theme-name", G_CALLBACK(desktop_changed), app);
    GSettingsSchemaSource *source = g_settings_schema_source_get_default();
    GSettingsSchema *schema = source ? g_settings_schema_source_lookup(source, "org.gnome.desktop.interface", TRUE) : NULL;
    if (schema) {
        if (g_settings_schema_has_key(schema, "color-scheme")) {
            app->desktop = g_settings_new_full(schema, NULL, NULL);
            g_signal_connect(app->desktop, "changed::color-scheme", G_CALLBACK(desktop_changed), app);
        }
        g_settings_schema_unref(schema);
    }
    apply_appearance(app);
}

static void choose_appearance(GtkCheckButton *item, gpointer data) {
    if (!gtk_check_button_get_active(item)) return;
    DojoApp *app = data;
    for (int i = 0; i < 3; i++) {
        if (app->choices[i] != GTK_WIDGET(item)) continue;
        app->preference = i;
        apply_appearance(app);
        gtk_menu_button_popdown(GTK_MENU_BUTTON(app->appearance));
        if ((app->shown.kind == DOJO_SHOWN_ALL || solo(app)) && app->key_pane)
            gtk_widget_grab_focus(pane_input(app->key_pane));
        if (app->cb.appearance_changed) app->cb.appearance_changed(app->cb.ctx, i);
    }
}

static GtkWidget *appearance_menu(DojoApp *app) {
    GtkWidget *menu = gtk_menu_button_new();
    app->appearance = menu;
    gtk_widget_set_tooltip_text(menu, "Appearance");
    GtkWidget *label = gtk_box_new(GTK_ORIENTATION_VERTICAL, 5);
    GtkWidget *icon = gtk_image_new_from_icon_name("preferences-desktop-appearance-symbolic");
    gtk_image_set_pixel_size(GTK_IMAGE(icon), 21);
    gtk_box_append(GTK_BOX(label), icon);
    gtk_box_append(GTK_BOX(label), gtk_label_new("Theme"));
    gtk_menu_button_set_child(GTK_MENU_BUTTON(menu), label);
    GtkWidget *popover = gtk_popover_new();
    gtk_widget_add_css_class(popover, "dojo-appearance");
    gtk_popover_set_position(GTK_POPOVER(popover), GTK_POS_RIGHT);
    GtkWidget *options = gtk_box_new(GTK_ORIENTATION_VERTICAL, 3);
    const char *titles[] = {"Match system", "Light", "Dark"};
    for (int i = 0; i < 3; i++) {
        GtkWidget *choice = app->choices[i] = gtk_check_button_new_with_label(titles[i]);
        if (i) gtk_check_button_set_group(GTK_CHECK_BUTTON(choice), GTK_CHECK_BUTTON(app->choices[0]));
        if (i == app->preference) gtk_check_button_set_active(GTK_CHECK_BUTTON(choice), TRUE);
        gtk_box_append(GTK_BOX(options), choice);
        g_signal_connect(choice, "toggled", G_CALLBACK(choose_appearance), app);
    }
    gtk_popover_set_child(GTK_POPOVER(popover), options);
    gtk_menu_button_set_popover(GTK_MENU_BUTTON(menu), popover);
    return menu;
}

static void on_activate(GtkApplication *gtk, gpointer data) {
    DojoApp *app = data;
    if (app->window) {
        gtk_window_present(GTK_WINDOW(app->window));
        return;
    }
    app->style = gtk_css_provider_new();
    gtk_style_context_add_provider_for_display(gdk_display_get_default(), GTK_STYLE_PROVIDER(app->style),
                                               GTK_STYLE_PROVIDER_PRIORITY_APPLICATION + 1);
    observe_desktop(app);

    app->window = gtk_application_window_new(gtk);
    gtk_widget_add_css_class(app->window, "dojo");
    gtk_window_set_title(GTK_WINDOW(app->window), "Xyntetik Dojo");
    gtk_window_set_default_size(GTK_WINDOW(app->window), app->width > 0 ? app->width : 1500, app->height > 0 ? app->height : 950);
    if (app->maximized) gtk_window_maximize(GTK_WINDOW(app->window));

    GtkWidget *bar = gtk_header_bar_new();
    gtk_header_bar_set_title_widget(GTK_HEADER_BAR(bar), gtk_label_new("Xyntetik Dojo"));
    gtk_window_set_titlebar(GTK_WINDOW(app->window), bar);

    GtkWidget *body = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
    app->rail = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6);
    gtk_widget_add_css_class(app->rail, "dojo-rail");
    GtkWidget *mark = mark_new(39);
    gtk_widget_set_halign(mark, GTK_ALIGN_CENTER);
    gtk_widget_set_margin_bottom(mark, 17);
    gtk_box_append(GTK_BOX(app->rail), mark);
    GtkWidget *grid_icon = gtk_image_new_from_icon_name("view-grid-symbolic");
    gtk_image_set_pixel_size(GTK_IMAGE(grid_icon), 23);
    app->panes_tab = rail_button("Panes", grid_icon, "All panes (Alt+1)", G_CALLBACK(on_all_tab_clicked), app);
    gtk_toggle_button_set_active(GTK_TOGGLE_BUTTON(app->panes_tab), TRUE);
    gtk_box_append(GTK_BOX(app->rail), app->panes_tab);
    GtkWidget *space = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_widget_set_vexpand(space, TRUE);
    gtk_box_append(GTK_BOX(app->rail), space);
    gtk_box_append(GTK_BOX(app->rail), appearance_menu(app));
    gtk_box_append(GTK_BOX(body), app->rail);
    GtkWidget *column = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_widget_set_hexpand(column, TRUE);
    gtk_box_append(GTK_BOX(body), column);

    GtkWidget *toolbar = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 14);
    gtk_widget_add_css_class(toolbar, "dojo-tools");
    app->view_title = gtk_label_new("Panes");
    gtk_widget_add_css_class(app->view_title, "dojo-title");
    gtk_box_append(GTK_BOX(toolbar), app->view_title);
    GtkWidget *add = gtk_button_new_with_label("+  New pane");
    gtk_widget_set_focusable(add, FALSE);
    gtk_widget_add_css_class(add, "dojo-primary");
    gtk_widget_add_css_class(add, "dojo-add");
    gtk_widget_set_tooltip_text(add, "Add a terminal (Ctrl+Shift+T)");
    g_signal_connect(add, "clicked", G_CALLBACK(on_add_clicked), app);

    app->problem = gtk_label_new("");
    gtk_widget_add_css_class(app->problem, "dojo-bar");
    gtk_label_set_wrap(GTK_LABEL(app->problem), TRUE);
    gtk_label_set_selectable(GTK_LABEL(app->problem), TRUE);
    gtk_widget_set_visible(app->problem, FALSE);

    app->saved_bar = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    gtk_widget_add_css_class(app->saved_bar, "dojo-saved");
    app->saved_label = gtk_label_new("");
    gtk_label_set_xalign(GTK_LABEL(app->saved_label), 0);
    gtk_label_set_ellipsize(GTK_LABEL(app->saved_label), PANGO_ELLIPSIZE_END);
    gtk_widget_set_hexpand(app->saved_label, TRUE);
    GtkWidget *reopen = gtk_button_new_with_label("Reopen");
    gtk_widget_add_css_class(reopen, "dojo-primary");
    GtkWidget *dismiss = gtk_button_new_with_label("Dismiss");
    gtk_widget_add_css_class(dismiss, "dojo-quiet");
    g_signal_connect(reopen, "clicked", G_CALLBACK(on_reopen_clicked), app);
    g_signal_connect(dismiss, "clicked", G_CALLBACK(on_dismiss_clicked), app);
    gtk_box_append(GTK_BOX(app->saved_bar), app->saved_label);
    gtk_box_append(GTK_BOX(app->saved_bar), reopen);
    gtk_box_append(GTK_BOX(app->saved_bar), dismiss);
    gtk_widget_set_visible(app->saved_bar, FALSE);

    // The tabs: All, with the mark, the count and how many wait at a prompt; then one for each pane.
    app->tabs = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4);
    gtk_widget_add_css_class(app->tabs, "dojo-tabs");
    app->all_tab = gtk_toggle_button_new();
    gtk_widget_set_focusable(app->all_tab, FALSE);
    gtk_widget_set_focus_on_click(app->all_tab, FALSE);
    GtkWidget *all_row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 5);
    GtkWidget *all_name = gtk_label_new("All");
    gtk_widget_add_css_class(all_name, "dojo-count");
    app->all_count = gtk_label_new("0");
    gtk_widget_add_css_class(app->all_count, "dojo-muted");
    app->all_waiting = gtk_label_new("0");
    gtk_widget_add_css_class(app->all_waiting, "dojo-waiting");
    gtk_widget_set_tooltip_text(app->all_waiting, "Panes that wait for you at a prompt");
    gtk_widget_set_visible(app->all_waiting, FALSE);
    gtk_box_append(GTK_BOX(all_row), gtk_image_new_from_icon_name("view-grid-symbolic"));
    gtk_box_append(GTK_BOX(all_row), all_name);
    gtk_box_append(GTK_BOX(all_row), app->all_count);
    gtk_box_append(GTK_BOX(all_row), app->all_waiting);
    gtk_button_set_child(GTK_BUTTON(app->all_tab), all_row);
    g_signal_connect(app->all_tab, "clicked", G_CALLBACK(on_all_tab_clicked), app);
    gtk_box_append(GTK_BOX(app->tabs), app->all_tab);
    // More tabs than the window is wide: the strip scrolls sideways, with no bar of its own.
    app->tabs_view = gtk_scrolled_window_new();
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(app->tabs_view), GTK_POLICY_EXTERNAL, GTK_POLICY_NEVER);
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(app->tabs_view), app->tabs);
    g_signal_connect(gtk_scrolled_window_get_hadjustment(GTK_SCROLLED_WINDOW(app->tabs_view)),
                     "changed", G_CALLBACK(tabs_resized), app);
    gtk_widget_set_visible(app->tabs_view, FALSE);

    // The grid: rows of panes, each a card with a gap to the next.
    app->rows = gtk_box_new(GTK_ORIENTATION_VERTICAL, 11);
    gtk_widget_add_css_class(app->rows, "dojo-grid");
    gtk_box_set_homogeneous(GTK_BOX(app->rows), TRUE);

    app->stack = gtk_stack_new();
    gtk_widget_set_vexpand(app->stack, TRUE);
    gtk_stack_add_named(GTK_STACK(app->stack), empty_new(), "empty");
    // Restoring a grid wider than a focused terminal must not enlarge the whole
    // window or cut off the last column. Only the grid scrolls in that case.
    GtkWidget *grid = gtk_scrolled_window_new();
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(grid), GTK_POLICY_AUTOMATIC, GTK_POLICY_NEVER);
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(grid), app->rows);
    gtk_stack_add_named(GTK_STACK(app->stack), grid, "grid");

    // One strip for each Runner pane, along the bottom, with the local Runner status line below them.
    app->strips = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    app->status_bar = build_status_bar(app);

    gtk_box_append(GTK_BOX(column), app->problem);
    gtk_box_append(GTK_BOX(column), app->saved_bar);
    gtk_widget_set_hexpand(app->tabs_view, TRUE);
    gtk_widget_set_halign(app->tabs, GTK_ALIGN_START);
    gtk_box_append(GTK_BOX(toolbar), app->tabs_view);
    gtk_box_append(GTK_BOX(toolbar), add);
    gtk_box_append(GTK_BOX(column), toolbar);
    app->usage = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 18);
    gtk_widget_add_css_class(app->usage, "dojo-usage");
    app->usage_view = gtk_scrolled_window_new();
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(app->usage_view), GTK_POLICY_AUTOMATIC, GTK_POLICY_NEVER);
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(app->usage_view), app->usage);
    gtk_widget_set_visible(app->usage_view, FALSE);
    gtk_box_append(GTK_BOX(column), app->usage_view);
    gtk_box_append(GTK_BOX(column), app->stack);
    gtk_box_append(GTK_BOX(column), app->strips);
    gtk_box_append(GTK_BOX(column), app->status_bar);
    gtk_window_set_child(GTK_WINDOW(app->window), body);
    app->content = body;

    GtkEventController *keys = gtk_event_controller_key_new();
    gtk_event_controller_set_propagation_phase(keys, GTK_PHASE_CAPTURE);
    g_signal_connect(keys, "key-pressed", G_CALLBACK(on_window_key), app);
    gtk_widget_add_controller(app->window, keys);

    g_signal_connect(app->window, "close-request", G_CALLBACK(on_close_request), app);
    g_signal_connect(app->window, "notify::is-active", G_CALLBACK(on_active_changed), app);
    g_signal_connect_swapped(app->window, "map", G_CALLBACK(update_window_visibility), app);
    g_signal_connect_swapped(app->window, "unmap", G_CALLBACK(update_window_visibility), app);
    g_signal_connect(app->window, "realize", G_CALLBACK(on_window_realized), app);
    app->size_timer = g_timeout_add(100, watch_sizes, app);
    // the class's signals exist once the class does
    g_type_class_ref(GDK_TYPE_SURFACE);
    g_signal_add_emission_hook(g_signal_lookup("render", GDK_TYPE_SURFACE), 0, count_render, app, NULL);
    g_signal_connect(app->window, "destroy", G_CALLBACK(on_window_destroy), app);
    gtk_window_present(GTK_WINDOW(app->window));
    if (app->cb.activate) app->cb.activate(app->cb.ctx, app);
    update_window_visibility(app);
    screen_watch_start(app);
}

int dojo_app_run(const char *application_id, int unique, int width, int height, int maximized, DojoAppCallbacks callbacks) {
    DojoApp *app = g_new0(DojoApp, 1);
    app->cb = callbacks;
    app->preference = CLAMP(callbacks.appearance, 0, 2);
    app->width = width;
    app->height = height;
    app->maximized = maximized != 0;
    app->panes = g_ptr_array_new();
    app->font_points = 10.5;
    app->status_mem_runner = -1;
    app->window_visible_reported = -1;
    // Unique, the app is one a machine, and a notification's click finds it. A launch proof is not, so
    // that it runs beside a Dojo that is open.
    app->gtk = gtk_application_new(application_id, unique ? G_APPLICATION_DEFAULT_FLAGS : G_APPLICATION_NON_UNIQUE);
    g_signal_connect(app->gtk, "activate", G_CALLBACK(on_activate), app);
    GSimpleAction *open = g_simple_action_new("open-pane", G_VARIANT_TYPE_STRING);
    g_signal_connect(open, "activate", G_CALLBACK(on_open_pane), app);
    g_action_map_add_action(G_ACTION_MAP(app->gtk), G_ACTION(open));
    g_object_unref(open);
    int status = g_application_run(G_APPLICATION(app->gtk), 0, NULL);
    g_signal_handlers_disconnect_by_data(gtk_settings_get_default(), app);
    g_clear_object(&app->desktop);
    if (app->style && gdk_display_get_default())
        gtk_style_context_remove_provider_for_display(gdk_display_get_default(), GTK_STYLE_PROVIDER(app->style));
    g_clear_object(&app->style);
    g_object_unref(app->gtk);
    return status;
}

void dojo_app_quit(DojoApp *app) {
    if (app->size_timer) { g_source_remove(app->size_timer); app->size_timer = 0; }
    if (app->window) gtk_window_destroy(GTK_WINDOW(app->window));
}

void dojo_usage_clear(DojoApp *app) {
    GtkWidget *child;
    while ((child = gtk_widget_get_first_child(app->usage))) gtk_box_remove(GTK_BOX(app->usage), child);
    gtk_widget_set_visible(app->usage_view, FALSE);
}

void dojo_usage_pane(DojoApp *app, const char *name, const char *summary) {
    if (!gtk_widget_get_first_child(app->usage)) {
        GtkWidget *label = gtk_label_new("Usage left");
        gtk_widget_add_css_class(label, "dojo-count");
        gtk_box_append(GTK_BOX(app->usage), label);
    }
    GtkWidget *pane = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 9);
    gtk_widget_set_tooltip_text(pane, summary);
    gtk_accessible_update_property(GTK_ACCESSIBLE(pane), GTK_ACCESSIBLE_PROPERTY_LABEL, summary, -1);
    GtkWidget *title = gtk_label_new(name);
    gtk_widget_add_css_class(title, "dojo-tab-name");
    gtk_box_append(GTK_BOX(pane), title);
    gtk_box_append(GTK_BOX(app->usage), pane);
    gtk_widget_set_visible(app->usage_view, TRUE);
}

void dojo_usage_field(DojoApp *app, const char *window, const char *amount, double fraction, int warn) {
    GtkWidget *pane = gtk_widget_get_last_child(app->usage);
    GtkWidget *field = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4);
    if (*window) gtk_box_append(GTK_BOX(field), gtk_label_new(window));
    if (fraction >= 0) {
        GtkWidget *bar = gtk_progress_bar_new();
        gtk_widget_set_valign(bar, GTK_ALIGN_CENTER);
        gtk_progress_bar_set_fraction(GTK_PROGRESS_BAR(bar), fraction);
        if (warn) gtk_widget_add_css_class(bar, "low");
        gtk_box_append(GTK_BOX(field), bar);
    }
    GtkWidget *value = gtk_label_new(amount);
    gtk_widget_add_css_class(value, warn ? "low" : "amount");
    gtk_box_append(GTK_BOX(field), value);
    gtk_box_append(GTK_BOX(pane), field);
}

// MARK: the local Runner status line

static int status_step_for_width(int width) {
    if (width >= 1080) return 0;
    if (width >= 940) return 1;
    if (width >= 800) return 2;
    if (width >= 680) return 3;
    return 4;
}

static void status_set_step_visibility(DojoApp *app, int step) {
    gtk_widget_set_visible(app->status_slots, step < 1);
    gtk_widget_set_visible(app->status_reuse, step < 2);
    gtk_widget_set_visible(app->status_memory_box, step < 3);
    gtk_widget_set_visible(app->status_decode_area, step < 4 && app->status_has_sparkline);
    gtk_widget_set_visible(app->status_decode_box, step < 5);
    gtk_widget_set_visible(app->status_action, app->status_has_action);
}

static void status_apply_width(DojoApp *app) {
    if (!app->status_bar || !app->status_line || !gtk_widget_get_visible(app->status_bar)) return;
    int width = app->status_width;
    if (width <= 0 && app->window) width = gtk_widget_get_width(app->window);
    if (width <= 0 && app->window) {
        int dw = 0, dh = 0;
        gtk_window_get_default_size(GTK_WINDOW(app->window), &dw, &dh);
        width = dw;
    }
    gtk_widget_set_size_request(app->status_line, -1, -1);
    int step = width > 0 ? status_step_for_width(width) : 0;
    for (; step <= 5; step++) {
        status_set_step_visibility(app, step);
        if (width <= 0 || step == 5) break;
        int natural = 0;
        gtk_widget_measure(app->status_line, GTK_ORIENTATION_HORIZONTAL, -1, NULL, &natural, NULL, NULL);
        if (natural <= width) break;
    }
    app->status_step = step;
    if (width > 0) gtk_widget_set_size_request(app->status_line, width, -1);
}

static void on_status_resize(GtkDrawingArea *area, int width, int height, gpointer data) {
    DojoApp *app = data;
    if (width <= 0 || app->status_width == width) return;
    app->status_width = width;
    status_apply_width(app);
}

static void draw_status_memory(GtkDrawingArea *area, cairo_t *cr, int w, int h, gpointer data) {
    DojoApp *app = data;
    if (app->status_mem_runner < 0 || w <= 0 || h <= 0) return;
    double runner = CLAMP(app->status_mem_runner, 0.0, 1.0);
    double other = CLAMP(app->status_mem_other, 0.0, 1.0 - runner);
    palette_ink(cr, app, "line", 1);
    cairo_rectangle(cr, 0, 0, w, h);
    cairo_fill(cr);
    if (runner > 0) {
        palette_ink(cr, app, "accent", 1);
        cairo_rectangle(cr, 0, 0, w * runner, h);
        cairo_fill(cr);
    }
    if (other > 0) {
        palette_ink(cr, app, "rule", 1);
        cairo_rectangle(cr, w * runner, 0, w * other, h);
        cairo_fill(cr);
    }
}

static double status_spark_x(int index, int count, int width) {
    if (count <= 1) return width / 2.0;
    return 1.0 + ((double)index / (double)(count - 1)) * (width - 2.0);
}

static void draw_status_sparkline(GtkDrawingArea *area, cairo_t *cr, int w, int h, gpointer data) {
    DojoApp *app = data;
    int count = app->status_spark_count;
    if (count <= 0 || w <= 2 || h <= 2) return;
    double pad_y = 2.0;
    double plot_h = MAX(1.0, h - pad_y * 2.0);
    palette_ink(cr, app, "rule", 1);
    cairo_set_line_width(cr, 1.0);
    for (int i = 1; i < count; i++) {
        if (!app->status_spark_loads[i]) continue;
        double split_x = (status_spark_x(i - 1, count, w) + status_spark_x(i, count, w)) / 2.0;
        cairo_move_to(cr, split_x, 0);
        cairo_line_to(cr, split_x, h);
        cairo_stroke(cr);
    }

    palette_ink(cr, app, "accent", 1);
    cairo_set_line_width(cr, 1.4);
    cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND);
    cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND);

    int run_len = 0;
    double single_x = 0, single_y = 0;
    for (int i = 0; i < count; i++) {
        double v = app->status_spark_vals[i];
        gboolean split = i > 0 && app->status_spark_loads[i] != 0;
        if (split || v < 0.0) {
            if (run_len > 1) {
                cairo_stroke(cr);
            } else if (run_len == 1) {
                cairo_new_path(cr);
                cairo_arc(cr, single_x, single_y, 1.6, 0, 2 * G_PI);
                cairo_fill(cr);
            }
            run_len = 0;
            if (v < 0.0) continue;
        }
        double x = status_spark_x(i, count, w);
        double y = pad_y + (1.0 - CLAMP(v, 0.0, 1.0)) * plot_h;
        if (run_len == 0) {
            single_x = x;
            single_y = y;
            cairo_move_to(cr, x, y);
        } else {
            cairo_line_to(cr, x, y);
        }
        run_len++;
    }
    if (run_len > 1) {
        cairo_stroke(cr);
    } else if (run_len == 1) {
        cairo_new_path(cr);
        cairo_arc(cr, single_x, single_y, 1.6, 0, 2 * G_PI);
        cairo_fill(cr);
    }
}

static void on_runner_status_clicked(GtkGestureClick *gesture, int presses, double x, double y, gpointer data) {
    DojoApp *app = data;
    if (app->cb.runner_status_open) app->cb.runner_status_open(app->cb.ctx);
}

static void on_runner_status_action(GtkButton *button, gpointer data) {
    DojoApp *app = data;
    if (app->cb.runner_status_action) app->cb.runner_status_action(app->cb.ctx);
}

static void set_accessible(GtkWidget *widget, const char *text) {
    const char *safe = text ? text : "";
    gtk_widget_set_tooltip_text(widget, *safe ? safe : NULL);
    gtk_accessible_update_property(GTK_ACCESSIBLE(widget), GTK_ACCESSIBLE_PROPERTY_LABEL, safe, -1);
}

static void set_stale_style(GtkWidget *widget, gboolean stale, gboolean muted) {
    if (stale) gtk_widget_add_css_class(widget, "dojo-status-stale");
    else gtk_widget_remove_css_class(widget, "dojo-status-stale");
    if (!stale && muted) gtk_widget_add_css_class(widget, "dojo-muted");
    else gtk_widget_remove_css_class(widget, "dojo-muted");
}

static GtkWidget *build_status_bar(DojoApp *app) {
    GtkWidget *box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_box_append(GTK_BOX(box), rule_new("dojo-rule"));

    app->status_sensor = gtk_drawing_area_new();
    gtk_drawing_area_set_content_height(GTK_DRAWING_AREA(app->status_sensor), 0);
    gtk_widget_set_hexpand(app->status_sensor, TRUE);
    g_signal_connect(app->status_sensor, "resize", G_CALLBACK(on_status_resize), app);
    gtk_box_append(GTK_BOX(box), app->status_sensor);

    app->status_line = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
    gtk_widget_add_css_class(app->status_line, "dojo-runner-status");

    GtkWidget *click_box = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12);
    gtk_widget_set_hexpand(click_box, TRUE);
    GtkGesture *click = gtk_gesture_click_new();
    g_signal_connect(click, "released", G_CALLBACK(on_runner_status_clicked), app);
    gtk_widget_add_controller(click_box, GTK_EVENT_CONTROLLER(click));

    app->status_scope = gtk_label_new("");
    gtk_widget_add_css_class(app->status_scope, "dojo-status-scope");
    gtk_label_set_ellipsize(GTK_LABEL(app->status_scope), PANGO_ELLIPSIZE_MIDDLE);
    gtk_label_set_xalign(GTK_LABEL(app->status_scope), 0);

    app->status_condition = gtk_label_new("");
    gtk_widget_add_css_class(app->status_condition, "dojo-status-cond");
    gtk_label_set_ellipsize(GTK_LABEL(app->status_condition), PANGO_ELLIPSIZE_END);
    gtk_widget_set_valign(app->status_condition, GTK_ALIGN_CENTER);

    app->status_memory_box = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 5);
    app->status_memory_label = gtk_label_new("Live");
    gtk_widget_add_css_class(app->status_memory_label, "dojo-muted");
    app->status_memory_area = gtk_drawing_area_new();
    gtk_drawing_area_set_content_width(GTK_DRAWING_AREA(app->status_memory_area), 44);
    gtk_drawing_area_set_content_height(GTK_DRAWING_AREA(app->status_memory_area), 8);
    gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(app->status_memory_area), draw_status_memory, app, NULL);
    gtk_widget_set_valign(app->status_memory_area, GTK_ALIGN_CENTER);
    app->status_memory_figure = gtk_label_new("");
    gtk_box_append(GTK_BOX(app->status_memory_box), app->status_memory_label);
    gtk_box_append(GTK_BOX(app->status_memory_box), app->status_memory_area);
    gtk_box_append(GTK_BOX(app->status_memory_box), app->status_memory_figure);

    app->status_decode_box = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
    app->status_decode_area = gtk_drawing_area_new();
    gtk_drawing_area_set_content_width(GTK_DRAWING_AREA(app->status_decode_area), 56);
    gtk_drawing_area_set_content_height(GTK_DRAWING_AREA(app->status_decode_area), 14);
    gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(app->status_decode_area), draw_status_sparkline, app, NULL);
    gtk_widget_set_valign(app->status_decode_area, GTK_ALIGN_CENTER);
    app->status_decode_rate = gtk_label_new("");
    gtk_box_append(GTK_BOX(app->status_decode_box), app->status_decode_area);
    gtk_box_append(GTK_BOX(app->status_decode_box), app->status_decode_rate);

    app->status_reuse = gtk_label_new("");
    app->status_slots = gtk_label_new("");

    GtkWidget *spacer = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
    gtk_widget_set_hexpand(spacer, TRUE);

    gtk_box_append(GTK_BOX(click_box), app->status_scope);
    gtk_box_append(GTK_BOX(click_box), app->status_condition);
    gtk_box_append(GTK_BOX(click_box), app->status_memory_box);
    gtk_box_append(GTK_BOX(click_box), app->status_decode_box);
    gtk_box_append(GTK_BOX(click_box), app->status_reuse);
    gtk_box_append(GTK_BOX(click_box), app->status_slots);
    gtk_box_append(GTK_BOX(click_box), spacer);

    app->status_action = quiet_button("");
    gtk_widget_add_css_class(app->status_action, "runner-status-action");
    gtk_widget_set_focusable(app->status_action, FALSE);
    gtk_widget_set_focus_on_click(app->status_action, FALSE);
    g_signal_connect(app->status_action, "clicked", G_CALLBACK(on_runner_status_action), app);
    gtk_widget_set_visible(app->status_action, FALSE);

    gtk_box_append(GTK_BOX(app->status_line), click_box);
    gtk_box_append(GTK_BOX(app->status_line), app->status_action);

    GtkWidget *viewport = gtk_scrolled_window_new();
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(viewport), GTK_POLICY_EXTERNAL, GTK_POLICY_NEVER);
    gtk_scrolled_window_set_propagate_natural_width(GTK_SCROLLED_WINDOW(viewport), FALSE);
    gtk_scrolled_window_set_propagate_natural_height(GTK_SCROLLED_WINDOW(viewport), TRUE);
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(viewport), app->status_line);
    gtk_box_append(GTK_BOX(box), viewport);

    gtk_widget_set_visible(box, FALSE);
    return box;
}

void dojo_runner_status_clear(DojoApp *app) {
    if (!app->status_bar) return;
    app->status_spark_count = 0;
    app->status_has_sparkline = FALSE;
    app->status_has_action = FALSE;
    app->status_mem_runner = -1;
    gtk_widget_set_visible(app->status_bar, FALSE);
}

void dojo_runner_status_trend(DojoApp *app, const double *values, const int *new_loads, int count) {
    int n = CLAMP(count, 0, 60);
    app->status_spark_count = n;
    gboolean any = FALSE;
    for (int i = 0; i < n; i++) {
        double v = values ? values[i] : -1.0;
        app->status_spark_vals[i] = v;
        app->status_spark_loads[i] = new_loads ? new_loads[i] : 0;
        if (v >= 0.0) any = TRUE;
    }
    app->status_has_sparkline = any;
}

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
                            const char *summary) {
    if (!app->status_bar) return;
    runner_tone(app->status_condition, tone);

    gtk_label_set_text(GTK_LABEL(app->status_scope), scope ? scope : "");
    set_accessible(app->status_scope, scope);

    gtk_label_set_text(GTK_LABEL(app->status_condition), condition ? condition : "");
    set_accessible(app->status_condition, condition_detail);

    gboolean has_mem_label = memory_label && *memory_label;
    gtk_label_set_text(GTK_LABEL(app->status_memory_label), has_mem_label ? memory_label : "");
    gtk_widget_set_visible(app->status_memory_label, has_mem_label);
    app->status_mem_runner = memory_stale ? -1.0 : memory_runner;
    app->status_mem_other = memory_other;
    gtk_widget_set_visible(app->status_memory_area, app->status_mem_runner >= 0.0);
    gtk_widget_queue_draw(app->status_memory_area);
    gtk_label_set_text(GTK_LABEL(app->status_memory_figure), memory_figure ? memory_figure : "");
    set_stale_style(app->status_memory_box, memory_stale != 0, g_strcmp0(memory_figure, "Not available") == 0);
    set_accessible(app->status_memory_box, memory_detail);
    set_accessible(app->status_memory_area, memory_detail);

    gtk_label_set_text(GTK_LABEL(app->status_decode_rate), decode_rate ? decode_rate : "");
    gtk_widget_queue_draw(app->status_decode_area);
    set_stale_style(app->status_decode_box, decode_stale != 0, g_strcmp0(decode_rate, "Not available") == 0);
    set_accessible(app->status_decode_box, decode_detail);
    set_accessible(app->status_decode_area, decode_detail);

    gtk_label_set_text(GTK_LABEL(app->status_reuse), reuse_text ? reuse_text : "");
    set_stale_style(app->status_reuse, reuse_stale != 0, g_strcmp0(reuse_text, "Not available") == 0);
    set_accessible(app->status_reuse, reuse_detail);

    gtk_label_set_text(GTK_LABEL(app->status_slots), slots_text ? slots_text : "");
    set_stale_style(app->status_slots, slots_stale != 0, g_strcmp0(slots_text, "Not available") == 0);
    set_accessible(app->status_slots, slots_detail);

    app->status_has_action = action_title && *action_title;
    if (app->status_has_action) {
        gtk_button_set_label(GTK_BUTTON(app->status_action), action_title);
        gtk_widget_set_sensitive(app->status_action, action_busy == 0);
        set_accessible(app->status_action, action_detail);
    }
    set_accessible(app->status_line, summary);

    gtk_widget_set_visible(app->status_bar, TRUE);
    status_apply_width(app);
}

int dojo_app_runner_status_step(DojoApp *app) {
    return app ? app->status_step : 0;
}

void dojo_app_set_problem(DojoApp *app, const char *text) {
    gtk_label_set_text(GTK_LABEL(app->problem), text);
    gtk_widget_set_visible(app->problem, text && *text);
}

void dojo_app_set_saved(DojoApp *app, const char *text) {
    gtk_label_set_text(GTK_LABEL(app->saved_label), text);
    gtk_widget_set_visible(app->saved_bar, text && *text);
}

void dojo_app_get_size(DojoApp *app, int *width, int *height, int *maximized) {
    *maximized = app->window && gtk_window_is_maximized(GTK_WINDOW(app->window));
    // The default size is the size to come back to: GTK keeps it as the window is resized, and a
    // maximized window keeps the one it had before.
    *width = 0;
    *height = 0;
    if (app->window) gtk_window_get_default_size(GTK_WINDOW(app->window), width, height);
}

void dojo_app_hold_awake(DojoApp *app, int hold, const char *reason) {
    if (!hold == !app->awake) return;
    if (hold) {
        app->awake = gtk_application_inhibit(app->gtk, app->window ? GTK_WINDOW(app->window) : NULL,
                                             GTK_APPLICATION_INHIBIT_SUSPEND, reason);
    } else {
        gtk_application_uninhibit(app->gtk, app->awake);
        app->awake = 0;
    }
}

void dojo_app_set_clipboard(DojoApp *app, const char *text) {
    if (app->window && text) gdk_clipboard_set_text(gtk_widget_get_clipboard(app->window), text);
}

int dojo_app_is_active(DojoApp *app) {
    return app->window && gtk_window_is_active(GTK_WINDOW(app->window)) && gtk_widget_get_mapped(app->window);
}

void dojo_app_notify(DojoApp *app, const char *pane, const char *body) {
    GNotification *notification = g_notification_new(pane);
    g_notification_set_body(notification, body);
    g_notification_set_default_action_and_target_value(notification, "app.open-pane", g_variant_new_string(pane));
    // The pane's name is the id: without one, each notification stayed in the desktop's list after the pane
    // was viewed, and the dock went on counting it.
    g_application_send_notification(G_APPLICATION(app->gtk), pane, notification);
    g_object_unref(notification);
}

void dojo_app_withdraw(DojoApp *app, const char *pane) {
    g_application_withdraw_notification(G_APPLICATION(app->gtk), pane);
}

static int screenshot(GtkWidget *window, const char *png_path) {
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

int dojo_app_screenshot(DojoApp *app, const char *png_path) {
    return screenshot(app->window, png_path);
}

int dojo_app_screenshot_picker(DojoApp *app, const char *png_path) {
    return app->picker ? screenshot(app->picker->window, png_path) : 0;
}

int dojo_app_picker_size_with_host(DojoApp *app, const char *host, int *width, int *height) {
    if (!app->picker) return 0;
    gtk_editable_set_text(GTK_EDITABLE(app->picker->host), host ? host : "");
    int natural = 0;
    gtk_widget_measure(app->picker->window, GTK_ORIENTATION_HORIZONTAL, -1, NULL, &natural, NULL, NULL);
    *width = natural;
    gtk_widget_measure(app->picker->window, GTK_ORIENTATION_VERTICAL, natural, NULL, height, NULL, NULL);
    return 1;
}

void dojo_app_close_picker(DojoApp *app) {
    if (app->picker) picker_close(app->picker);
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
