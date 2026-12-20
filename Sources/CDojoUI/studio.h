// The terminal stays mapped at its full allocation. Neither the message box
// growing nor switching views should rewrap the PTY or restart a harness.
static void studio_view(DojoPane *p, gboolean on, gboolean focus) {
    gboolean was_editing = gtk_widget_has_focus(p->editor);
    gtk_widget_set_visible(p->studio, on);
    gtk_widget_set_can_target(p->term, !on);
    gtk_widget_set_focusable(p->term, !on);
    gtk_button_set_icon_name(GTK_BUTTON(p->mode), on ? "utilities-terminal-symbolic" : "mail-message-new-symbolic");
    gtk_widget_set_tooltip_text(p->mode, on ? "Open Terminal" : "Open Studio");
    if (focus) gtk_widget_grab_focus(pane_input(p));
    else if (!on && was_editing) gtk_window_set_focus(GTK_WINDOW(p->app->window), NULL);
}

static void studio_toggle(GtkButton *button, DojoPane *p) {
    if (!p->live) return;
    gboolean on = !gtk_widget_get_visible(p->studio);
    p->manual_mode = TRUE;
    if (!on) p->cb.studio(p->cb.ctx, 1, "");
    studio_view(p, on, TRUE);
}

static void studio_hint(DojoPane *p, const char *text) {
    gtk_label_set_text(GTK_LABEL(p->hint), text);
    gtk_widget_set_tooltip_text(p->hint, text);
    gtk_widget_set_visible(p->hint, *text != 0);
}

static void studio_changed(GtkTextBuffer *buffer, DojoPane *p) {
    if (!p->live) return;
    gboolean empty = !gtk_text_buffer_get_char_count(buffer);
    gtk_widget_set_visible(p->placeholder, empty);
    gtk_widget_set_sensitive(p->submit, !empty);
    if (!p->locked) studio_hint(p, "");
}

void dojo_studio_status(DojoPane *p, const char *note, int locked, int clear, int reveal) {
    if (!p->live || !p->studio) return;
    p->locked = locked;
    GtkTextView *editor = GTK_TEXT_VIEW(p->editor);
    gtk_text_view_set_editable(editor, !locked);
    if (clear) gtk_text_buffer_set_text(gtk_text_view_get_buffer(editor), "", 0);
    gtk_button_set_icon_name(GTK_BUTTON(p->submit), locked ? "process-stop-symbolic" : "go-up-symbolic");
    gtk_widget_set_tooltip_text(p->submit, locked ? "Cancel" : "Send message (Enter)");
    studio_hint(p, note);
    if (reveal) {
        p->manual_mode = TRUE;
        studio_view(p, FALSE, FALSE);
        gtk_widget_set_tooltip_text(p->mode, *note ? note : "Open Studio");
    }
}

static void studio_send(GtkButton *button, DojoPane *p) {
    if (!p->live || p->preedit) return;
    if (p->locked) {
        p->cb.studio(p->cb.ctx, 1, "");
        return;
    }
    GtkTextBuffer *buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(p->editor));
    if (!gtk_text_buffer_get_char_count(buffer)) return;
    GtkTextIter start, end;
    gtk_text_buffer_get_bounds(buffer, &start, &end);
    char *text = gtk_text_buffer_get_text(buffer, &start, &end, FALSE);
    p->cb.studio(p->cb.ctx, 0, text);
    g_free(text);
}

static void studio_preedit(GtkTextView *view, const char *text, DojoPane *p) {
    p->preedit = text && *text;
}

static gboolean studio_key(GtkEventControllerKey *keys, guint key, guint code, GdkModifierType flags, DojoPane *p) {
    if (!p->live || p->preedit) return FALSE;
    if (key == GDK_KEY_Return || key == GDK_KEY_KP_Enter) {
        if (flags & GDK_SHIFT_MASK) return FALSE;
        if (!p->locked && !(flags & (GDK_CONTROL_MASK | GDK_ALT_MASK | GDK_SUPER_MASK))) studio_send(NULL, p);
        return TRUE;
    }
    if (key == GDK_KEY_Escape) {
        if (p->locked) p->cb.studio(p->cb.ctx, 1, "");
        else studio_toggle(NULL, p);
        return TRUE;
    }
    if ((key == GDK_KEY_v || key == GDK_KEY_V) && (flags & GDK_CONTROL_MASK)) {
        if (image_without_text(gtk_widget_get_clipboard(p->editor))) {
            studio_hint(p, "Open Terminal to paste an image.");
            return TRUE;
        }
        if (flags & GDK_SHIFT_MASK) {
            g_signal_emit_by_name(p->editor, "paste-clipboard");
            return TRUE;
        }
    }
    return FALSE;
}

static GtkWidget *studio_text(const char *text, const char *style) {
    GtkWidget *label = gtk_label_new(text);
    gtk_label_set_wrap(GTK_LABEL(label), TRUE);
    gtk_label_set_wrap_mode(GTK_LABEL(label), PANGO_WRAP_WORD_CHAR);
    gtk_label_set_xalign(GTK_LABEL(label), 0);
    gtk_label_set_selectable(GTK_LABEL(label), TRUE);
    gtk_widget_add_css_class(label, style);
    return label;
}

// Treat replies as data. Only insert our own markup, even for HTML in a reply.
// Keep inline parsing bounded. The rest always stays readable as plain text.
static void studio_prose(GtkWidget *block, GString *part) {
    if (!part->len) return;
    char *raw = g_strstrip(part->str);
    if (*raw) {
        char *safe = g_markup_escape_text(raw, -1);
        GString *markup = g_string_new(NULL);
        char *start = safe;
        for (int i = 0; *start && i < 128; i++) {
            char *bold = strstr(start, "**"), *mono = strchr(start, '`');
            gboolean code = mono && (!bold || mono < bold);
            char *left = code ? mono : bold;
            if (!left) break;
            char *body = left + (code ? 1 : 2);
            char *right = strstr(body, code ? "`" : "**");
            if (!right) break;
            g_string_append_len(markup, start, left - start);
            g_string_append(markup, code ? "<tt>" : "<b>");
            g_string_append_len(markup, body, right - body);
            g_string_append(markup, code ? "</tt>" : "</b>");
            start = right + (code ? 1 : 2);
        }
        g_string_append(markup, start);
        GtkWidget *label = studio_text("", "dojo-message");
        gtk_label_set_markup(GTK_LABEL(label), markup->str);
        gtk_box_append(GTK_BOX(block), label);
        g_string_free(markup, TRUE);
        g_free(safe);
    }
    g_string_truncate(part, 0);
}

static void studio_code(GtkWidget *block, GString *part) {
    if (part->len && part->str[part->len-1] == '\n') g_string_truncate(part, part->len-1);
    GtkWidget *label = studio_text(part->str, "dojo-code");
    gtk_widget_add_css_class(label, "dojo-tool");
    gtk_box_append(GTK_BOX(block), label);
    g_string_truncate(part, 0);
}

static void studio_reply(GtkWidget *block, const char *text) {
    char **lines = g_strsplit(text, "\n", -1);
    gboolean code = FALSE;
    GString *part = g_string_new(NULL);
    int parts = 0;
    for (char **line = lines; *line; line++) {
        if (g_str_has_prefix(*line, "```") && (code || parts < 20)) {
            if (code) studio_code(block, part);
            else studio_prose(block, part);
            code = !code;
            parts++;
        } else if (!code && parts < 20 && **line == '#' && (*line)[strspn(*line, "#")] == ' ') {
            studio_prose(block, part);
            gtk_box_append(GTK_BOX(block), studio_text(*line + strspn(*line, "#") + 1, "dojo-heading"));
            parts++;
        } else {
            g_string_append(part, *line);
            g_string_append_c(part, '\n');
        }
    }
    if (code) studio_code(block, part);
    else studio_prose(block, part);
    g_string_free(part, TRUE);
    g_strfreev(lines);
}

// Follow new entries only while at the bottom. A reader can scroll back.
static gboolean studio_bottom(GtkWidget *feed, GdkFrameClock *clock, gpointer data) {
    DojoPane *p = data;
    p->follow_tick = 0;
    GtkAdjustment *scroll = p->feed_scroll;
    gtk_adjustment_set_value(scroll, gtk_adjustment_get_upper(scroll) - gtk_adjustment_get_page_size(scroll));
    return G_SOURCE_REMOVE;
}

static void studio_scrolled(GtkAdjustment *scroll, DojoPane *p) {
    double end = gtk_adjustment_get_upper(scroll) - gtk_adjustment_get_page_size(scroll);
    if (!p->following || end <= 0) return;
    // The viewport can restore its previous offset at the end of allocation.
    // Move after allocation, once even when several entries arrive together.
    if (!p->follow_tick) p->follow_tick = gtk_widget_add_tick_callback(p->feed, studio_bottom, p, NULL);
}
static void studio_offset(GtkAdjustment *scroll, DojoPane *p) {
    if (p->follow_tick) return;
    p->following = gtk_adjustment_get_upper(scroll) - gtk_adjustment_get_page_size(scroll)
        - gtk_adjustment_get_value(scroll) <= 6;
}

static void studio_append(DojoPane *p, GtkWidget *block) {
    gtk_box_append(GTK_BOX(p->feed), block);
    if (p->entries == 80) gtk_box_remove(GTK_BOX(p->feed), gtk_widget_get_first_child(p->feed));
    else p->entries++;
}

// Update the last group in place so disclosure, focus and scroll position
// survive a burst of tool calls. Count groups against the history limit.
void dojo_studio_activity(DojoPane *p, const char *title, const char *details, int replacing) {
    if (!p->live || !p->studio) return;
    GtkWidget *last = gtk_widget_get_last_child(p->feed);
    if (replacing && last && GTK_IS_EXPANDER(last)) {
        GtkExpander *expander = GTK_EXPANDER(last);
        gtk_label_set_text(GTK_LABEL(gtk_expander_get_label_widget(expander)), title);
        gtk_label_set_text(GTK_LABEL(gtk_expander_get_child(expander)), details);
        return;
    }
    gtk_widget_set_visible(p->welcome, FALSE);
    GtkWidget *group = gtk_expander_new(NULL);
    gtk_widget_add_css_class(group, "dojo-tool");
    GtkWidget *caption = studio_text(title, "dojo-muted");
    gtk_label_set_selectable(GTK_LABEL(caption), FALSE);
    gtk_expander_set_label_widget(GTK_EXPANDER(group), caption);
    GtkWidget *body = studio_text(details, "dojo-code");
    gtk_widget_set_margin_top(body, 8);
    gtk_expander_set_child(GTK_EXPANDER(group), body);
    gtk_widget_set_tooltip_text(group, "Show tool counts. Open Terminal for commands and output.");
    studio_append(p, group);
}

void dojo_studio_entry(DojoPane *p, int kind, const char *text) {
    if (!p->live || !p->studio) return;
    gtk_widget_set_visible(p->welcome, FALSE);
    GtkWidget *block = gtk_box_new(GTK_ORIENTATION_VERTICAL, 5);
    if (kind == 3) {
        gtk_widget_add_css_class(block, "dojo-peer");
        gtk_box_append(GTK_BOX(block), studio_text(text, "dojo-message"));
    } else {
        GtkWidget *caption = gtk_label_new(kind ? gtk_label_get_text(GTK_LABEL(p->name)) : "You");
        gtk_widget_add_css_class(caption, kind ? "dojo-author" : "dojo-owner");
        gtk_label_set_xalign(GTK_LABEL(caption), 0);
        gtk_box_append(GTK_BOX(block), caption);
        if (kind) studio_reply(block, text);
        else gtk_box_append(GTK_BOX(block), studio_text(text, "dojo-message"));
    }
    studio_append(p, block);
    if (!kind) p->following = TRUE;
}

static void studio_stop(GtkButton *button, DojoPane *p) {
    if (p->live) p->cb.studio(p->cb.ctx, 2, "");
}

static GtkWidget *studio_button(const char *icon, const char *tip, GCallback click, DojoPane *p) {
    GtkWidget *button = gtk_button_new_from_icon_name(icon);
    gtk_widget_set_focusable(button, FALSE);
    gtk_button_set_has_frame(GTK_BUTTON(button), FALSE);
    gtk_widget_set_tooltip_text(button, tip);
    g_signal_connect(button, "clicked", click, p);
    return button;
}

static void studio_build(DojoPane *p) {
    p->mode = studio_button("mail-message-new-symbolic", "Open Studio", G_CALLBACK(studio_toggle), p);
    gtk_box_insert_child_after(GTK_BOX(p->header), p->mode, p->reopen);
    GtkWidget *body = gtk_overlay_new();
    gtk_widget_set_vexpand(body, TRUE);
    gtk_overlay_set_child(GTK_OVERLAY(body), p->term);
    gtk_box_append(GTK_BOX(p->box), body);

    p->studio = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6);
    gtk_widget_add_css_class(p->studio, "dojo-studio");
    gtk_overlay_add_overlay(GTK_OVERLAY(body), p->studio);
    gtk_overlay_set_clip_overlay(GTK_OVERLAY(body), p->studio, TRUE);
    GtkWidget *scroll = gtk_scrolled_window_new();
    gtk_widget_set_vexpand(scroll, TRUE);
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(scroll), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
    gtk_box_append(GTK_BOX(p->studio), scroll);
    GtkWidget *content = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_widget_add_css_class(content, "dojo-conversation");
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(scroll), content);
    p->welcome = gtk_label_new("Messages from this window appear here. Open Terminal for earlier output.");
    gtk_label_set_wrap(GTK_LABEL(p->welcome), TRUE);
    gtk_label_set_xalign(GTK_LABEL(p->welcome), 0);
    gtk_widget_add_css_class(p->welcome, "dojo-owner");
    gtk_box_append(GTK_BOX(content), p->welcome);
    p->feed = gtk_box_new(GTK_ORIENTATION_VERTICAL, 15);
    gtk_box_append(GTK_BOX(content), p->feed);
    p->following = TRUE;
    GtkAdjustment *adj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(scroll));
    p->feed_scroll = adj;
    g_signal_connect(adj, "changed", G_CALLBACK(studio_scrolled), p);
    g_signal_connect(adj, "value-changed", G_CALLBACK(studio_offset), p);

    p->hint = gtk_label_new(NULL);
    gtk_label_set_xalign(GTK_LABEL(p->hint), 0);
    gtk_label_set_ellipsize(GTK_LABEL(p->hint), PANGO_ELLIPSIZE_END);
    gtk_widget_add_css_class(p->hint, "dojo-note");
    gtk_widget_set_visible(p->hint, FALSE);
    gtk_box_append(GTK_BOX(p->studio), p->hint);
    GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    gtk_widget_add_css_class(row, "dojo-compose");
    gtk_box_append(GTK_BOX(p->studio), row);
    GtkWidget *lead = gtk_label_new("❯");
    gtk_widget_add_css_class(lead, "dojo-author");
    gtk_box_append(GTK_BOX(row), lead);
    GtkWidget *field = gtk_overlay_new();
    gtk_widget_set_hexpand(field, TRUE);
    gtk_box_append(GTK_BOX(row), field);
    GtkWidget *clip = gtk_scrolled_window_new();
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(clip), GTK_POLICY_NEVER, GTK_POLICY_EXTERNAL);
    gtk_scrolled_window_set_propagate_natural_height(GTK_SCROLLED_WINDOW(clip), TRUE);
    gtk_scrolled_window_set_max_content_height(GTK_SCROLLED_WINDOW(clip), 96);
    gtk_scrolled_window_set_min_content_height(GTK_SCROLLED_WINDOW(clip), 26);
    gtk_overlay_set_child(GTK_OVERLAY(field), clip);
    p->editor = gtk_text_view_new();
    gtk_widget_set_tooltip_text(p->editor, "Enter to send · Shift+Enter for a new line · Esc for Terminal");
    gtk_accessible_update_property(GTK_ACCESSIBLE(p->editor), GTK_ACCESSIBLE_PROPERTY_LABEL, "Message", -1);
    GtkDropTarget *files = gtk_drop_target_new(GDK_TYPE_FILE_LIST, GDK_ACTION_COPY);
    gtk_event_controller_set_propagation_phase(GTK_EVENT_CONTROLLER(files), GTK_PHASE_CAPTURE);
    g_signal_connect(files, "drop", G_CALLBACK(on_drop), p);
    gtk_widget_add_controller(row, GTK_EVENT_CONTROLLER(files));
    gtk_text_view_set_wrap_mode(GTK_TEXT_VIEW(p->editor), GTK_WRAP_WORD_CHAR);
    gtk_text_view_set_accepts_tab(GTK_TEXT_VIEW(p->editor), FALSE);
    gtk_text_view_set_top_margin(GTK_TEXT_VIEW(p->editor), 4);
    gtk_text_view_set_bottom_margin(GTK_TEXT_VIEW(p->editor), 4);
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(clip), p->editor);
    g_signal_connect(p->editor, "preedit-changed", G_CALLBACK(studio_preedit), p);
    GtkEventController *keys = gtk_event_controller_key_new();
    gtk_event_controller_set_propagation_phase(keys, GTK_PHASE_CAPTURE);
    g_signal_connect(keys, "key-pressed", G_CALLBACK(studio_key), p);
    gtk_widget_add_controller(p->editor, keys);
    GtkEventController *focus = gtk_event_controller_focus_new();
    g_signal_connect(focus, "enter", G_CALLBACK(on_focus_enter), p);
    gtk_widget_add_controller(p->editor, focus);
    p->placeholder = gtk_label_new("");
    gtk_label_set_xalign(GTK_LABEL(p->placeholder), 0);
    gtk_label_set_ellipsize(GTK_LABEL(p->placeholder), PANGO_ELLIPSIZE_END);
    gtk_widget_set_can_target(p->placeholder, FALSE);
    gtk_widget_add_css_class(p->placeholder, "dojo-words");
    gtk_overlay_add_overlay(GTK_OVERLAY(field), p->placeholder);
    p->studio_spinner = gtk_spinner_new();
    gtk_widget_add_css_class(p->studio_spinner, "dojo-author");
    gtk_box_append(GTK_BOX(row), p->studio_spinner);
    p->stop = studio_button("media-playback-stop-symbolic", "Interrupt this turn", G_CALLBACK(studio_stop), p);
    gtk_widget_set_visible(p->stop, FALSE);
    gtk_box_append(GTK_BOX(row), p->stop);
    p->submit = studio_button("go-up-symbolic", "Send message (Enter)", G_CALLBACK(studio_send), p);
    gtk_widget_add_css_class(p->submit, "dojo-submit");
    gtk_widget_set_valign(p->submit, GTK_ALIGN_END);
    gtk_widget_set_valign(p->stop, GTK_ALIGN_END);
    gtk_widget_set_sensitive(p->submit, FALSE);
    gtk_box_append(GTK_BOX(row), p->submit);
    g_signal_connect(gtk_text_view_get_buffer(GTK_TEXT_VIEW(p->editor)), "changed", G_CALLBACK(studio_changed), p);
    studio_view(p, FALSE, FALSE);
}

static void studio_state(DojoPane *p, const char *name, const char *state) {
    char *hint = g_strdup_printf("Message %s…", name);
    gtk_label_set_text(GTK_LABEL(p->placeholder), hint);
    g_free(hint);
    gboolean running = !strcmp(state, "running");
    gtk_widget_set_visible(p->stop, running);
    gtk_spinner_set_spinning(GTK_SPINNER(p->studio_spinner), running);
    gtk_widget_set_visible(p->studio_spinner, running);
    if (!p->locked) gtk_widget_set_tooltip_text(p->submit, running ? "Queue for the next turn" : "Send message (Enter)");
    if (strcmp(state, p->state) == 0) return;
    if (!strcmp(state, "prompt") || !strcmp(state, "exited")) {
        // Never redirect keystrokes meant for a draft into a permission question.
        studio_view(p, FALSE, FALSE);
    } else if (!strcmp(state, "idle") && !p->manual_mode && !gtk_widget_get_visible(p->studio)) {
        studio_view(p, TRUE, gtk_widget_has_focus(p->term));
    }
}
