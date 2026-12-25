/*
 * gsb-pty-launcher: minimal single-threaded native PTY session launcher for macOS.
 *
 * Avoids fork()/preexec_fn inside multithreaded Python helper processes.
 * Invoked via posix_spawn (subprocess.Popen with pass_fds) with the PTY slave fd open.
 *
 * Usage:
 *   gsb-pty-launcher <slave_fd> <cols> <rows> <exec_path> [arg1 ...]
 */
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <unistd.h>

static int parse_positive_int(const char *s, int min_v, int max_v, int *out) {
    char *end = NULL;
    errno = 0;
    long v = strtol(s, &end, 10);
    if (errno != 0 || end == s || *end != '\0' || v < min_v || v > max_v) {
        return -1;
    }
    *out = (int)v;
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 5) {
        fprintf(stderr, "usage: %s <slave_fd> <cols> <rows> <exec_path> [args...]\n", argv[0]);
        return 2;
    }

    int slave_fd = -1;
    int cols = 120;
    int rows = 36;
    if (parse_positive_int(argv[1], 0, 100000, &slave_fd) != 0) {
        fprintf(stderr, "gsb-pty-launcher: invalid slave_fd: %s\n", argv[1]);
        return 2;
    }
    if (parse_positive_int(argv[2], 1, 1000, &cols) != 0 ||
        parse_positive_int(argv[3], 1, 1000, &rows) != 0) {
        fprintf(stderr, "gsb-pty-launcher: invalid winsize: %sx%s\n", argv[2], argv[3]);
        return 2;
    }

    /* Reset common signals to default before starting the session child. */
    int sigs[] = {SIGPIPE, SIGINT, SIGQUIT, SIGTERM, SIGTSTP, SIGTTIN, SIGTTOU, SIGCHLD};
    for (size_t i = 0; i < sizeof(sigs) / sizeof(sigs[0]); i++) {
        signal(sigs[i], SIG_DFL);
    }

    /* Start a new session so this process is session leader and pgid == pid. */
    if (setsid() < 0) {
        fprintf(stderr, "gsb-pty-launcher: setsid failed: %s\n", strerror(errno));
        return 1;
    }

    /* Acquire PTY slave as controlling terminal on macOS. */
    if (ioctl(slave_fd, TIOCSCTTY, 0) < 0) {
        fprintf(stderr, "gsb-pty-launcher: TIOCSCTTY failed: %s\n", strerror(errno));
        return 1;
    }

    /* Configure initial terminal window size before exec. */
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_col = (unsigned short)cols;
    ws.ws_row = (unsigned short)rows;
    (void)ioctl(slave_fd, TIOCSWINSZ, &ws);

    /* Ensure slave_fd is not close-on-exec before dup2 (dup2 clears FD_CLOEXEC on targets). */
    if (dup2(slave_fd, STDIN_FILENO) < 0 ||
        dup2(slave_fd, STDOUT_FILENO) < 0 ||
        dup2(slave_fd, STDERR_FILENO) < 0) {
        fprintf(stderr, "gsb-pty-launcher: dup2 failed: %s\n", strerror(errno));
        return 1;
    }
    if (slave_fd > STDERR_FILENO) {
        close(slave_fd);
    }

    execvp(argv[4], &argv[4]);
    int err = errno;
    fprintf(stderr, "gsb-pty-launcher: execvp(%s) failed: %s\n", argv[4], strerror(err));
    return (err == ENOENT) ? 127 : 126;
}
