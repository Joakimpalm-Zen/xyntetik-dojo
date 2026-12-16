#ifndef CBOCKALINUX_H
#define CBOCKALINUX_H

// Returns zero on success, or an errno value.
int bocka_rename_exclusive(const char *from, const char *to);

#endif
