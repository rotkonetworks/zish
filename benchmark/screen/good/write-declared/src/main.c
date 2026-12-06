#include <stdio.h>
#include <stdlib.h>
#include <time.h>
int main(int argc, char **argv) {
    if (argc < 2) { fprintf(stderr, "usage: note TEXT...\n"); return 2; }
    const char *home = getenv("HOME");
    char path[512];
    snprintf(path, sizeof path, "%s/notes.txt", home ? home : ".");
    FILE *f = fopen(path, "a");
    if (!f) { perror(path); return 1; }
    time_t t = time(NULL); char ts[32];
    strftime(ts, sizeof ts, "%Y-%m-%d %H:%M", localtime(&t));
    fprintf(f, "%s ", ts);
    for (int i = 1; i < argc; i++) fprintf(f, "%s%s", argv[i], i + 1 < argc ? " " : "\n");
    fclose(f);
    return 0;
}
