// Run only through make linux-paste-test, on its own X server and clipboard.
#include "../Sources/CDojoUI/dojo_ui.c"

static void collect(void *ctx, const char *bytes, size_t length) {
    g_string_append_len(ctx, bytes, length);
}

static void paste(DojoPane *pane, GdkContentProvider *provider, const char *expected) {
    GString *seen = pane->cb.ctx;
    g_string_truncate(seen, 0);
    GdkClipboard *clipboard = gtk_widget_get_clipboard(pane->term);
    g_assert_true(gdk_clipboard_set_content(clipboard, provider));
    g_assert_true(on_pane_key(NULL, GDK_KEY_V, 0, GDK_CONTROL_MASK | GDK_SHIFT_MASK, pane));
    // VTE requests text asynchronously.
    gint64 until = g_get_monotonic_time() + 150000;
    while (g_get_monotonic_time() < until) {
        g_main_context_iteration(NULL, FALSE);
        g_usleep(1000);
    }
    g_test_message("input bytes %zu", seen->len);
    g_assert_cmpstr(seen->str, ==, expected);
}

static void reopened(void *ctx) {
    ++*(int *)ctx;
}

static void check_reopen(DojoApp *app) {
    int clicks = 0;
    app->tabs = g_object_ref_sink(gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0));
    DojoPane *pane = g_new0(DojoPane, 1);
    pane->app = app;
    pane->live = TRUE;
    pane->cb.ctx = &clicks;
    pane->cb.reopen = reopened;
    build_cell(pane, FALSE);
    g_object_ref_sink(pane->box);
    g_assert_nonnull(pane->reopen);
    g_assert_true(gtk_widget_get_parent(pane->reopen) == pane->header);
    g_assert_false(gtk_widget_get_visible(pane->reopen));
    g_strlcpy(pane->state, "exited", sizeof pane->state);
    dojo_pane_set_header(pane, "remote", "", "", "exited", "exited", 0, 0);
    int hiddenHeight, shownHeight;
    gtk_widget_measure(pane->header, GTK_ORIENTATION_VERTICAL, -1, NULL, &hiddenHeight, NULL, NULL);
    dojo_pane_set_header(pane, "remote", "", "", "exited", "exited", 0, 1);
    g_assert_true(gtk_widget_get_visible(pane->reopen));
    // A taller header takes space from the last terminal row on disconnect.
    gtk_widget_measure(pane->header, GTK_ORIENTATION_VERTICAL, -1, NULL, &shownHeight, NULL, NULL);
    g_test_message("Reopen header height %d hidden, %d shown", hiddenHeight, shownHeight);
    g_assert_cmpint(shownHeight, ==, hiddenHeight);
    g_signal_emit_by_name(pane->reopen, "clicked");
    g_assert_cmpint(clicks, ==, 1);
    dojo_pane_set_header(pane, "remote", "", "", "exited", "exited", 0, 0);
    g_assert_false(gtk_widget_get_visible(pane->reopen));
    g_object_unref(app->tabs);
    app->tabs = NULL;
    g_object_unref(pane->box);
}

int main(int argc, char **argv) {
    g_assert_cmpstr(g_getenv("DOJO_TEST_DISPLAY"), ==, "private");
    gtk_init();
    DojoApp app = { .font_points = 12, .panes = g_ptr_array_new() };
    app.style = gtk_css_provider_new();
    gtk_style_context_add_provider_for_display(gdk_display_get_default(), GTK_STYLE_PROVIDER(app.style),
                                               GTK_STYLE_PROVIDER_PRIORITY_APPLICATION + 1);
    for (app.preference = 1; app.preference <= 2; ++app.preference) {
        apply_appearance(&app);
        check_reopen(&app);
    }
    gtk_style_context_remove_provider_for_display(gdk_display_get_default(), GTK_STYLE_PROVIDER(app.style));
    g_object_unref(app.style);
    GString *seen = g_string_new(NULL);
    DojoPane pane = { .app = &app, .live = TRUE, .cb = { .ctx = seen, .input = collect } };
    GtkWidget *window = gtk_window_new();
    gtk_window_set_child(GTK_WINDOW(window), terminal_new(&pane));
    gtk_window_present(GTK_WINDOW(window));
    GBytes *pixel = g_bytes_new_static("abcd", 4);
    GdkTexture *texture = gdk_memory_texture_new(1, 1, GDK_MEMORY_R8G8B8A8, pixel, 4);
    GdkContentProvider *image = gdk_content_provider_new_typed(GDK_TYPE_TEXTURE, texture);
    GBytes *png = gdk_texture_save_to_png_bytes(texture);
    GdkContentProvider *encoded = gdk_content_provider_new_for_bytes("image/png", png);
    GdkContentProvider *text = gdk_content_provider_new_typed(G_TYPE_STRING, "typed");
    GdkContentProvider *both = gdk_content_provider_new_union(
        (GdkContentProvider *[]){ g_object_ref(image), g_object_ref(text) }, 2);
    const char *kinds[] = {"codex", "pi", "claude", "agy", "deshi", "shell"};
    for (size_t i = 0; i < G_N_ELEMENTS(kinds); i++) {
        g_test_message("local %s", kinds[i]);
        pane.image_key = uses_image_key(kinds[i], TRUE);
        paste(&pane, image, i < 2 ? "\026" : "");
        if (i < 2) {
            paste(&pane, encoded, "\026");
            paste(&pane, text, "typed");
            paste(&pane, both, "typed");
            pane.image_key = uses_image_key(kinds[i], FALSE);
            paste(&pane, image, "");
        }
    }
    gtk_window_destroy(GTK_WINDOW(window));
    g_object_unref(encoded);
    g_bytes_unref(png);
    g_object_unref(image);
    g_object_unref(text);
    g_object_unref(both);
    g_object_unref(texture);
    g_bytes_unref(pixel);
    g_ptr_array_unref(app.panes);
    g_string_free(seen, TRUE);
    return 0;
}
