#include <errno.h>
#include <stdlib.h>
#include <string.h>

// Prevent Darwin's libc unsetenv() from shrinking `environ` and writing NULL
// into the old tail slot while Zig's libghostty holds a cached
// `std.os.environ.len`. Both libghostty's `ensureLocale()` and Go's
// `x_cgo_unsetenv` (in HeelerOverlay) are statically linked into Kevin and
// resolve here instead of libSystem's unsetenv().
//
// Remove once Lakr233/libghostty-spm#132 (and Ghostty syncEnviron() fix) is
// pinned in project.yml.
int unsetenv(const char *name) {
    if (name == NULL || name[0] == '\0' || strchr(name, '=') != NULL) {
        errno = EINVAL;
        return -1;
    }
    return setenv(name, "", 1);
}
