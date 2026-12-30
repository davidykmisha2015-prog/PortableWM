#ifndef PORTABLEWM_DMABUF_SYNC_H
#define PORTABLEWM_DMABUF_SYNC_H

#include <stdbool.h>

// Wait for pending GPU writes on a DMA-BUF (fallback when GPU timeline import is unavailable).
// Returns:
//   0  -> already signaled (no wait needed)
//   1  -> waited and signaled
//  -1  -> error or timeout
int pwm_dmabuf_wait_read(int dmabuf_fd, int timeout_ms);

// Non-blocking export of the DMA-BUF write-completion sync_file FD for GPU-side waiting.
// Returns:
//   0   -> already signaled (no GPU wait needed)
//  >0   -> valid sync_file FD (caller must close)
//  -1   -> ioctl unsupported or error
int pwm_dmabuf_export_read_sync_file(int dmabuf_fd);

// Attach a compositor read-completion sync_file FD onto a client DMA-BUF so
// implicit-sync Vulkan clients wait before reusing the buffer.
bool pwm_dmabuf_import_read_sync(int dmabuf_fd, int sync_file_fd);

#endif
