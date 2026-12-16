// Exercise the real watcher on a directory whose entries report a mix of known
// and unknown types. Only the unknown entries need a separate lookup.
#include "bocka_gtk.h"
#include <dirent.h>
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
    for (int i = 0; i < 100; ++i) {
        char *path = g_strdup_printf("%s/%d.md", root, i);
        unlink(path);
        g_free(path);
    }
    rmdir(nested);
    rmdir(root);
    g_free(nested);
    g_free(root);
    g_assert_cmpint(file_checks, ==, 0);
    g_assert_cmpint(unknown_checks, ==, 1);
}
