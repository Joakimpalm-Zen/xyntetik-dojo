// Exercise the real watcher on a directory whose entries report a mix of known
// and unknown types. Only the unknown entries need a separate lookup.
#include "bocka_gtk.h"
#include <dirent.h>
#include <errno.h>
#include <sys/stat.h>
#include <unistd.h>

static int file_checks, unknown_checks;
struct dirent *__real_readdir(DIR *);
struct dirent *__wrap_readdir(DIR *dir) {
    struct dirent *entry = __real_readdir(dir);
    if (entry && g_str_has_suffix(entry->d_name, ".md")) entry->d_type = DT_REG;
    if (entry && !strcmp(entry->d_name, "nested")) entry->d_type = DT_UNKNOWN;
    return entry;
}

int __real_lstat(const char *, struct stat *);
int __wrap_lstat(const char *path, struct stat *info) {
    if (g_str_has_suffix(path, ".md")) ++file_checks;
    if (g_str_has_suffix(path, "/nested")) ++unknown_checks;
    return __real_lstat(path, info);
}

static int unavailable, changes, released;
int __real_inotify_init1(int);
int __wrap_inotify_init1(int flags) {
    if (!unavailable) return __real_inotify_init1(flags);
    errno = EMFILE;
    return -1;
}

static void changed(void *ctx) { ++changes; }
static void release(void *ctx) { ++released; }

static void advance_timer(BockaWatcher *watcher) {
    GSource *source = g_main_context_find_source_by_user_data(NULL, watcher);
    g_assert_nonnull(source);
    g_source_set_ready_time(source, 0);
    g_main_context_iteration(NULL, FALSE);
}

int main(void) {
    char *root = g_dir_make_tmp("watch-test-XXXXXX", NULL);
    g_assert_nonnull(root);
    char *nested = g_build_filename(root, "nested", NULL);
    g_assert_cmpint(mkdir(nested, 0700), ==, 0);
    for (int i = 0; i < 100; ++i) {
        char *path = g_strdup_printf("%s/%d.md", root, i);
        g_assert_true(g_file_set_contents(path, "", 0, NULL));
        g_free(path);
    }
    BockaWatcher *watcher = bocka_watcher_new(root, NULL, NULL, NULL);
    g_assert_nonnull(watcher);
    bocka_watcher_free(watcher);
    g_assert_cmpint(file_checks, ==, 0);
    g_assert_cmpint(unknown_checks, ==, 1);

    // Exhausted instance quota must not leave the plan permanently stale.
    unavailable = 1;
    watcher = bocka_watcher_new(root, &changes, changed, release);
    g_assert_nonnull(watcher);
    advance_timer(watcher);
    g_assert_cmpint(changes, ==, 1);
    unavailable = 0;
    advance_timer(watcher);
    g_assert_cmpint(changes, ==, 2);
    g_assert_cmpint(unknown_checks, ==, 2);
    bocka_watcher_free(watcher);
    g_assert_cmpint(released, ==, 1);

    // Closing a plan while waiting must also cancel its pending refresh.
    unavailable = 1;
    watcher = bocka_watcher_new(root, &changes, changed, release);
    g_assert_nonnull(watcher);
    GSource *pending = g_source_ref(g_main_context_find_source_by_user_data(NULL, watcher));
    bocka_watcher_free(watcher);
    g_assert_true(g_source_is_destroyed(pending));
    g_source_unref(pending);
    g_assert_cmpint(released, ==, 2);

    for (int i = 0; i < 100; ++i) {
        char *path = g_strdup_printf("%s/%d.md", root, i);
        unlink(path);
        g_free(path);
    }
    rmdir(nested);
    rmdir(root);
    g_free(nested);
    g_free(root);
}
