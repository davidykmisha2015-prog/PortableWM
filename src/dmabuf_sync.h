#ifndef PORTABLEWM_DMABUF_SYNC_H
#define PORTABLEWM_DMABUF_SYNC_H

#include <stdbool.h>

// Wait for pending GPU writes on a DMA-BUF (DMA_BUF_IOCTL_EXPORT_SYNC_FILE + poll).
// Returns: 1 if waited for an unsignaled fence, 0 if already signaled, -1 if unsupported/error.
int pwm_dmabuf_wait_read(int dmabuf_fd, int timeout_ms);

// Attach compositor read-completion sync_file fence back onto a client DMA-BUF
// (DMA_BUF_IOCTL_IMPORT_SYNC_FILE with DMA_BUF_SYNC_READ) so implicit-sync Vulkan
// clients wait before reusing the buffer. Does not close sync_file_fd.
bool pwm_dmabuf_import_read_sync(int dmabuf_fd, int sync_file_fd);

#endif
