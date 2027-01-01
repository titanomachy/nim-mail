// One blocking loopback connection per process, independent of Nim's TLS stack.
#include <arpa/inet.h>
#include <errno.h>
#include <openssl/err.h>
#include <openssl/ssl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define REQUIRE(condition) do { if (!(condition)) { \
    fprintf(stderr, "Server check failed at line %d: %s\n", __LINE__, #condition); \
    ERR_print_errors_fp(stderr); exit(1); \
} } while (0)

static int peer;
static SSL *tls;
static int alerts;

static void observe(const SSL *ssl, int where, int value) {
    (void)ssl;
    if (where == SSL_CB_READ_ALERT && (value & 0xff) == SSL_AD_CLOSE_NOTIFY)
        alerts++;
}

static int accept_loopback(void) {
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address = {.sin_family = AF_INET,
                                  .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t size = sizeof address;
    REQUIRE(listener >= 0);
    REQUIRE(bind(listener, (struct sockaddr *)&address, size) == 0);
    REQUIRE(listen(listener, 1) == 0);
    REQUIRE(getsockname(listener, (struct sockaddr *)&address, &size) == 0);
    printf("%u\n", (unsigned)ntohs(address.sin_port));
    fflush(stdout);
    int fd = accept(listener, NULL, NULL);
    close(listener);
    REQUIRE(fd >= 0);
    return fd;
}

static void reply(const char *text) {
    int left = strlen(text);
    while (left) {
        int sent = tls ? SSL_write(tls, text, left) : write(peer, text, left);
        REQUIRE(sent > 0);
        text += sent;
        left -= sent;
    }
}

static void expect(const char *command) {
    for (; *command; command++) {
        char byte;
        int count = tls ? SSL_read(tls, &byte, 1) : read(peer, &byte, 1);
        REQUIRE(count == 1 && byte == *command);
    }
}

static void upgrade(const char *protocol) {
    if (!strcmp(protocol, "imap")) {
        expect("A1 CAPABILITY\r\n");
        reply("* CAPABILITY IMAP4rev1 STARTTLS\r\nA1 OK done\r\n");
        expect("A2 STARTTLS\r\n");
        reply("A2 OK proceed\r\n");
    } else if (!strcmp(protocol, "pop3")) {
        expect("CAPA\r\n");
        reply("+OK\r\nSTLS\r\n.\r\n");
        expect("STLS\r\n");
        reply("+OK proceed\r\n");
    } else {
        expect("EHLO local\r\n");
        reply("250-local\r\n250 STARTTLS\r\n");
        expect("STARTTLS\r\n");
        reply("220 proceed\r\n");
    }
}

static void finish_protocol(const char *protocol, int upgraded) {
    if (!strcmp(protocol, "imap")) {
        if (upgraded) {
            expect("A3 CAPABILITY\r\n");
            reply("* CAPABILITY IMAP4rev1\r\nA3 OK done\r\n");
        }
        expect(upgraded ? "A4 LOGOUT\r\n" : "A1 LOGOUT\r\n");
        reply(upgraded ? "* BYE closing\r\nA4 OK done\r\n" :
                         "* BYE closing\r\nA1 OK done\r\n");
    } else if (!strcmp(protocol, "pop3")) {
        expect("QUIT\r\n");
        reply("+OK bye\r\n");
    } else {
        REQUIRE(!strcmp(protocol, "smtp"));
        if (upgraded) {
            expect("EHLO local\r\n");
            reply("250 local\r\n");
        }
        expect("QUIT\r\n");
        reply("221 bye\r\n");
    }
}

static int check_shutdown(int send_first) {
    if (send_first)
        REQUIRE(SSL_shutdown(tls) == 0);
    char byte;
    ERR_clear_error();
    int count = SSL_read(tls, &byte, 1);
    int error = SSL_get_error(tls, count);
    REQUIRE(count <= 0);
    if (!alerts && (error == SSL_ERROR_SSL || error == SSL_ERROR_SYSCALL)) {
        puts("missing alerts=0");
        return 2;
    }
    REQUIRE(error == SSL_ERROR_ZERO_RETURN);
    REQUIRE(SSL_get_shutdown(tls) & SSL_RECEIVED_SHUTDOWN);
    REQUIRE(alerts == 1);
    // SSL_read stops at the first alert. Reject any trailing records as well.
    REQUIRE(SSL_pending(tls) == 0);
    // A client that did not read our alert may reset TCP after sending its own.
    ssize_t trailing = read(peer, &byte, 1);
    REQUIRE(trailing == 0 || (trailing < 0 && errno == ECONNRESET));
    REQUIRE(SSL_shutdown(tls) == 1);
    printf("%s alerts=%d\n", SSL_get_version(tls), alerts);
    return 0;
}

int main(int argc, char **argv) {
    alarm(5);
    signal(SIGPIPE, SIG_IGN);
    REQUIRE(argc == 5);
    REQUIRE(!strcmp(argv[1], "1.2") || !strcmp(argv[1], "1.3"));
    int version = !strcmp(argv[1], "1.2") ? TLS1_2_VERSION : TLS1_3_VERSION;
    int send_first = !strcmp(argv[2], "send-first");
    REQUIRE(send_first || !strcmp(argv[2], "read-first"));
    const char *protocol = argv[3];
    int upgraded = !strcmp(argv[4], "upgrade");
    REQUIRE(upgraded || !strcmp(argv[4], "implicit"));
    const char *greeting = !strcmp(protocol, "imap") ? "* OK ready\r\n" :
                           !strcmp(protocol, "pop3") ? "+OK ready\r\n" : "220 ready\r\n";
    SSL_CTX *ctx = SSL_CTX_new(TLS_server_method());
    REQUIRE(ctx);
    REQUIRE(SSL_CTX_set_min_proto_version(ctx, version));
    REQUIRE(SSL_CTX_set_max_proto_version(ctx, version));
    REQUIRE(SSL_CTX_use_certificate_file(ctx, "server.pem", SSL_FILETYPE_PEM));
    REQUIRE(SSL_CTX_use_PrivateKey_file(ctx, "server.key", SSL_FILETYPE_PEM));
    peer = accept_loopback();
    if (upgraded) {
        reply(greeting);
        upgrade(protocol);
    }
    tls = SSL_new(ctx);
    REQUIRE(tls && SSL_set_fd(tls, peer));
    SSL_set_info_callback(tls, observe);
    REQUIRE(SSL_accept(tls) == 1);
    REQUIRE(SSL_version(tls) == version);
    if (!upgraded)
        reply(greeting);
    finish_protocol(protocol, upgraded);
    int status = check_shutdown(send_first);
    SSL_free(tls);
    SSL_CTX_free(ctx);
    close(peer);
    return status;
}
