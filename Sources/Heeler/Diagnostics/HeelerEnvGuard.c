#include <errno.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

extern char **environ;

static char **g_ghostty_environ = NULL;
static size_t g_ghostty_environ_len = 0;

// Prevent Darwin's libc unsetenv() from shrinking `environ` and writing NULL
// into the old tail slot while Zig's libghostty holds a cached
// `std.os.environ.len`. Both libghostty's `ensureLocale()` and Go's
// `x_cgo_unsetenv` (in HeelerOverlay) are statically linked into Kevin and
// resolve here instead of libSystem's unsetenv().
int unsetenv(const char *name) {
    if (name == NULL || name[0] == '\0' || strchr(name, '=') != NULL) {
        errno = EINVAL;
        return -1;
    }
    return setenv(name, "", 1);
}

// Captures the `environ` array/length cached by libghostty at startup and
// repairs any NULL slots inside [0, saved_len) (e.g. if a system framework
// invokes libsystem_c's internal unsetenv directly). Returns the number of
// slots repaired.
size_t heeler_repair_environ_for_ghostty(void) {
    if (environ == NULL) {
        return 0;
    }
    if (g_ghostty_environ == NULL) {
        size_t len = 0;
        while (environ[len] != NULL) {
            len++;
        }
        g_ghostty_environ = environ;
        g_ghostty_environ_len = len;
        return 0;
    }
    size_t repaired = 0;
    for (size_t i = 0; i < g_ghostty_environ_len; i++) {
        if (g_ghostty_environ[i] == NULL) {
            g_ghostty_environ[i] = "_KEVIN_ENV_PAD=1";
            repaired++;
        }
    }
    return repaired;
}
