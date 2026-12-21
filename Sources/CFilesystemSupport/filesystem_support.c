#include "filesystem_support.h"
#include <errno.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

/* macOS ships libarchive and its SDK link stub but not its C headers. These
 * are opaque declarations of its public disk-writer API, not copied library
 * implementation. Signatures and option values are defined in Apple's
 * archive.h/archive_entry.h:
 * https://github.com/apple-oss-distributions/libarchive/tree/main/libarchive/libarchive
 * No private compression options or on-disk decmpfs structures are used. */
struct archive;
struct archive_entry;
extern struct archive *archive_write_disk_new(void);
extern int archive_write_disk_set_options(struct archive *, int);
extern int archive_write_header(struct archive *, struct archive_entry *);
extern ssize_t archive_write_data(struct archive *, const void *, size_t);
extern int archive_write_finish_entry(struct archive *);
extern int archive_write_free(struct archive *);
extern struct archive_entry *archive_entry_new(void);
extern void archive_entry_free(struct archive_entry *);
extern void archive_entry_set_pathname(struct archive_entry *, const char *);
extern void archive_entry_set_mode(struct archive_entry *, mode_t);
extern void archive_entry_set_size(struct archive_entry *, int64_t);
extern void archive_entry_set_fflags(struct archive_entry *, unsigned long, unsigned long);

enum {
    AF_ARCHIVE_NO_OVERWRITE = 0x0008,
    AF_ARCHIVE_SECURE_SYMLINKS = 0x0100,
    AF_ARCHIVE_SECURE_NODOTDOT = 0x0200,
    AF_ARCHIVE_NO_AUTODIR = 0x0400
};

struct AFCompressionControl { atomic_bool cancelled; };
AFCompressionControl *af_compression_control_create(void) {
    AFCompressionControl *control = malloc(sizeof(*control));
    if (control) atomic_init(&control->cancelled, 0);
    return control;
}
void af_compression_control_destroy(AFCompressionControl *control) { free(control); }
void af_compression_control_cancel(AFCompressionControl *control) {
    if (control) atomic_store_explicit(&control->cancelled, 1, memory_order_relaxed);
}
int af_compression_control_cancelled(const AFCompressionControl *control) {
    return !control || atomic_load_explicit(&control->cancelled, memory_order_relaxed);
}
static uint64_t milliseconds(void) {
    struct timespec value;
    clock_gettime(CLOCK_MONOTONIC, &value);
    return (uint64_t)value.tv_sec * 1000 + (uint64_t)value.tv_nsec / 1000000;
}
static int interruption(const AFCompressionControl *control, uint64_t deadline) {
    if (af_compression_control_cancelled(control)) return ECANCELED;
    return milliseconds() >= deadline ? ETIMEDOUT : 0;
}

static char *canonical_destination(const char *path) {
    /* Foundation intentionally presents /private/var as /var even after URL
     * symlink resolution. Canonicalize the parent with POSIX realpath, leaving
     * the final component untouched so an existing symlink is never followed. */
    char *parent = strdup(path);
    if (!parent) return NULL;
    char *slash = strrchr(parent, '/');
    if (!slash || !slash[1] || !strcmp(slash + 1, ".") || !strcmp(slash + 1, "..")) {
        free(parent); errno = EINVAL; return NULL;
    }
    char *name = strdup(slash + 1);
    if (!name) { free(parent); return NULL; }
    if (slash == parent) slash[1] = 0; else *slash = 0;
    char *resolved = realpath(parent, NULL);
    free(parent);
    if (!resolved) { free(name); return NULL; }
    size_t prefix = strlen(resolved), length = strlen(name);
    char *result = malloc(prefix + length + 2);
    if (result) {
        memcpy(result, resolved, prefix); result[prefix] = '/';
        memcpy(result + prefix + 1, name, length + 1);
    }
    free(resolved); free(name);
    return result;
}

int af_compress_staging_file(const char *source, const char *destination,
                            const AFCompressionControl *control,
                            uint32_t timeout_milliseconds) {
    uint64_t deadline = milliseconds() + timeout_milliseconds;
    int status = interruption(control, deadline);
    if (status) return status;
    int fd = open(source, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return errno;
    struct stat input, existing;
    struct archive *writer = NULL;
    struct archive_entry *entry = NULL;
    unsigned char *buffer = NULL;
    char *output_path = NULL;
    if (fstat(fd, &input) != 0) { status = errno; goto cleanup; }
    if (!S_ISREG(input.st_mode) || input.st_size <= 0) { status = EINVAL; goto cleanup; }
    output_path = canonical_destination(destination);
    if (!output_path) { status = errno ? errno : ENOMEM; goto cleanup; }
    if (lstat(output_path, &existing) == 0) { status = EEXIST; goto cleanup; }
    if (errno != ENOENT) { status = errno; goto cleanup; }
    writer = archive_write_disk_new(); entry = archive_entry_new();
    buffer = malloc(65536);
    if (!writer || !entry || !buffer) { status = ENOMEM; goto cleanup; }
    if (archive_write_disk_set_options(writer, AF_ARCHIVE_NO_OVERWRITE |
        AF_ARCHIVE_SECURE_SYMLINKS | AF_ARCHIVE_SECURE_NODOTDOT |
        AF_ARCHIVE_NO_AUTODIR) != 0) { status = EIO; goto cleanup; }
    archive_entry_set_pathname(entry, output_path);
    archive_entry_set_mode(entry, S_IFREG | 0600);
    archive_entry_set_size(entry, input.st_size);
    archive_entry_set_fflags(entry, UF_COMPRESSED, 0);
    if (archive_write_header(writer, entry) != 0) { status = EIO; goto cleanup; }
    off_t remaining = input.st_size;
    while (remaining > 0) {
        status = interruption(control, deadline);
        if (status) goto cleanup;
        size_t amount = remaining < 65536 ? (size_t)remaining : 65536;
        ssize_t count = read(fd, buffer, amount);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) { status = count < 0 ? errno : EIO; goto cleanup; }
        if (archive_write_data(writer, buffer, (size_t)count) != count) { status = EIO; goto cleanup; }
        remaining -= count;
    }
    status = interruption(control, deadline);
    if (status) goto cleanup;
    struct stat final;
    if (fstat(fd, &final) != 0) { status = errno; goto cleanup; }
    if (final.st_size != input.st_size) { status = ESTALE; goto cleanup; }
    if (archive_write_finish_entry(writer) != 0) { status = EIO; goto cleanup; }
    status = interruption(control, deadline);
cleanup:
    if (writer) {
        /* Use normal disk-writer cleanup even on cancellation: marking this
         * backend fatal skips descriptor closure in the macOS implementation.
         * Cleanup can finish/pad the private candidate; it is never published. */
        int result = archive_write_free(writer);
        if (!status && result != 0) status = EIO;
    }
    if (entry) archive_entry_free(entry);
    free(buffer);
    free(output_path);
    close(fd);
    return status;
}

/* Process counters include concurrent workers and delayed kernel accounting. */
#include <libproc.h>
#include <sys/resource.h>
int af_process_disk_io(uint64_t output[2]) {
    struct rusage_info_v4 usage = {0};
    if (proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&usage) != 0)
        return errno ? errno : EIO;
    output[0] = usage.ri_diskio_bytesread;
    output[1] = usage.ri_diskio_byteswritten;
    return 0;
}
