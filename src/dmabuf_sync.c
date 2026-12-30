#define _POSIX_C_SOURCE 200809L
#include "dmabuf_sync.h"

#include <errno.h>
#include <linux/dma-buf.h>
#include <poll.h>
#include <sys/ioctl.h>
#include <unistd.h>

int pwm_dmabuf_export_read_sync_file(int dmabuf_fd) {
    if (dmabuf_fd < 0) return -1;

    struct dma_buf_export_sync_file exp = {
        .flags = DMA_BUF_SYNC_READ,
        .fd = -1,
    };

    int ret;
    do {
        ret = ioctl(dmabuf_fd, DMA_BUF_IOCTL_EXPORT_SYNC_FILE, &exp);
    } while (ret < 0 && errno == EINTR);

    if (ret < 0 || exp.fd < 0) {
        return -1;
    }

    // Fast non-blocking check: if already signaled, skip GPU timeline import completely
    struct pollfd pfd = {
        .fd = exp.fd,
        .events = POLLIN,
        .revents = 0,
    };
    do {
        ret = poll(&pfd, 1, 0);
    } while (ret < 0 && errno == EINTR);

    if (ret > 0) {
        close(exp.fd);
        return 0;
    }

    return exp.fd;
}

int pwm_dmabuf_wait_read(int dmabuf_fd, int timeout_ms) {
    int fd = pwm_dmabuf_export_read_sync_file(dmabuf_fd);
    if (fd <= 0) return fd;

    struct pollfd pfd = {
        .fd = fd,
        .events = POLLIN,
        .revents = 0,
    };
    int ret;
    do {
        ret = poll(&pfd, 1, timeout_ms);
    } while (ret < 0 && errno == EINTR);

    close(fd);
    return (ret > 0) ? 1 : -1;
}

bool pwm_dmabuf_import_read_sync(int dmabuf_fd, int sync_file_fd) {
    if (dmabuf_fd < 0 || sync_file_fd < 0) return false;

    struct dma_buf_import_sync_file imp = {
        .flags = DMA_BUF_SYNC_READ,
        .fd = sync_file_fd,
    };

    int ret;
    do {
        ret = ioctl(dmabuf_fd, DMA_BUF_IOCTL_IMPORT_SYNC_FILE, &imp);
    } while (ret < 0 && errno == EINTR);

    return ret == 0;
}
