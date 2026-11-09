#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>

int main(int argc, char **argv) {
    if (argc != 3) {
        fputs("usage: swap-app staged.app installed.app\n", stderr);
        return 2;
    }
    if (renameatx_np(AT_FDCWD, argv[1], AT_FDCWD, argv[2], RENAME_SWAP) != 0) {
        fprintf(stderr, "atomic app swap failed: %s\n", strerror(errno));
        return 1;
    }
    return 0;
}
