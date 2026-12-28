#include <sys/socket.h>
#include <sys/un.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <assert.h>

extern int tunscale_check_client(int, const unsigned char *);
int main(int argc, char **argv) {
    assert(argc == 3 && strlen(argv[1]) == 40);
    unsigned char hash[20];
    for (int i=0; i<20; ++i) assert(sscanf(argv[1]+i*2, "%2hhx", &hash[i]) == 1);
    struct sockaddr_un a = { .sun_family = AF_UNIX };
    strcpy(a.sun_path, "test.sock");
    int server = socket(AF_UNIX, SOCK_STREAM, 0), client = socket(AF_UNIX, SOCK_STREAM, 0);
    assert(bind(server, (struct sockaddr *)&a, sizeof(a)) == 0 && listen(server,1) == 0);
    assert(connect(client, (struct sockaddr *)&a, sizeof(a)) == 0);
    int fd = accept(server, NULL, NULL);
    assert(fd >= 0);
    assert(tunscale_check_client(fd, hash) == atoi(argv[2]));
    hash[0] ^= 1;
    assert(!tunscale_check_client(fd, hash));
    assert(!tunscale_check_client(fd, NULL));
    unlink(a.sun_path);
}
