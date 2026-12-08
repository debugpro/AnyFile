/* Benchmark-only macOS adapter. Compile against the installed SDK rather than
 * duplicating the ABI in Swift/Python. These counters are per process; disk I/O
 * is not SSD NAND wear, and clean mapped pages differ from physical footprint. */
#include <libproc.h>
#include <sys/resource.h>
#include <stdint.h>
#include <errno.h>

int em_process_io(int pid, uint64_t output[3]) {
    struct rusage_info_v4 usage = {0};
    if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&usage) != 0)
        return errno ? errno : EIO;
    output[0] = usage.ri_diskio_bytesread;
    output[1] = usage.ri_diskio_byteswritten;
    output[2] = usage.ri_proc_start_abstime;
    return 0;
}

int em_process_memory(int pid, uint64_t output[4]) {
    struct rusage_info_v4 usage = {0};
    if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&usage) != 0)
        return errno ? errno : EIO;
    output[0] = usage.ri_resident_size;
    output[1] = usage.ri_phys_footprint;
    output[2] = usage.ri_lifetime_max_phys_footprint;
    output[3] = usage.ri_proc_start_abstime;
    return 0;
}
