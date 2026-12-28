#include <stdio.h>
#include <stdlib.h>

int main(void) {
    const char *path = getenv("FTPMOUNT_PASSWORD_FILE");
    if (!path) return EXIT_FAILURE;

    FILE *secret = fopen(path, "rb");
    if (!secret) return EXIT_FAILURE;

    int byte;
    while ((byte = fgetc(secret)) != EOF) {
        if (fputc(byte, stdout) == EOF) {
            fclose(secret);
            return EXIT_FAILURE;
        }
    }

    int readFailed = ferror(secret);
    fclose(secret);
    return readFailed || fflush(stdout) == EOF ? EXIT_FAILURE : EXIT_SUCCESS;
}
