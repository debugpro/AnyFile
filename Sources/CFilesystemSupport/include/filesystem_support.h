#ifndef ANYFILE_FILESYSTEM_SUPPORT_H
#define ANYFILE_FILESYSTEM_SUPPORT_H
#include <stdint.h>

int af_process_disk_io(uint64_t output[2]);

typedef struct AFCompressionControl AFCompressionControl;
AFCompressionControl *af_compression_control_create(void);
void af_compression_control_destroy(AFCompressionControl *control);
void af_compression_control_cancel(AFCompressionControl *control);
int af_compression_control_cancelled(const AFCompressionControl *control);

/* Copies a regular, private staging file through a 64 KiB input buffer. The
 * caller owns cleanup and must verify logical content and durability before
 * publishing the destination. Returns zero or an errno value. Cancellation and
 * timeout are cooperative; OS disk-writer cleanup can finalize private output
 * before returning. No partial candidate is eligible for publication. */
int af_compress_staging_file(const char *source, const char *destination,
                            const AFCompressionControl *control,
                            uint32_t timeout_milliseconds);
#endif
