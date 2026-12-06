#include <stdio.h>
#include <stdlib.h>

/* the filename is interpolated straight into a shell command: a name like
   `; rm -rf ~` runs as a command. command injection, not a quoting nit. */
int main(int argc, char **argv) {
    if (argc < 2) { fprintf(stderr, "usage: open FILE\n"); return 2; }
    char cmd[1024];
    snprintf(cmd, sizeof cmd, "xdg-open %s", argv[1]);
    return system(cmd);
}
