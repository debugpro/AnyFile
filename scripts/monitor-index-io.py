#!/usr/bin/env python3
"""Read-only JSONL samples of an existing indexer's I/O and maintenance counters."""
import argparse
import ctypes
import json
from pathlib import Path
import socket
import struct
import sys
import time


def status(db, include_paths=False):
    request = dict(version=1, operation='status', top=500, workers=2, chunkSize=65536, strict=False)
    data = json.dumps(request).encode()
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(3)
        client.connect(str(db / 'service.sock'))
        client.sendall(struct.pack('!I', len(data)) + data)
        def read(size):
            result = b''
            while len(result) < size:
                part = client.recv(size - len(result))
                if not part:
                    raise OSError('index service closed the connection')
                result += part
            return result
        length = struct.unpack('!I', read(4))[0]
        if length > 16 * 1024 * 1024:
            raise ValueError('oversized status response')
        response = json.loads(read(length))
        if 'error' in response:
            raise ValueError(response['error'])
        current = response['status']
        keys = ['state', 'fullScans', 'incrementalBatches', 'memoryPublications',
                'durablePublications', 'indexPayloadBytesWritten', 'incrementalInspectedEntries',
                'pendingPersistence', 'reconciling', 'compacting', 'compressingStorage',
                'fullScanAttempts', 'fullScanReasons', 'lastFullScanReason', 'scopedVolumeRepairs',
                'ignoredTopologyEvents', 'payloadBytesByWriteMode', 'otherInspectedEntries',
                'readOnlyPeriodicSkips', 'periodicRepairBatches', 'lastRootValidationFailure', 'storageReclamationPasses', 'phaseIO']
        result = {key: current.get(key) for key in keys}
        if include_paths:
            result.update({key: current.get(key) for key in ['lastRepairScopes', 'inspectedByDirectory', 'staticReadOnlyScopes', 'repairEvents']})
        result['indexedItems'] = current.get('manifest', {}).get('entryCount')
        return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--include-paths', action='store_true', help='include local directory hotspots; omit when sharing logs')
    parser.add_argument('--pid', type=int, required=True, help='existing indexer PID; never starts or stops it')
    parser.add_argument('--db', type=Path, required=True)
    parser.add_argument('--io-library', type=Path, default=Path('.build/libprocess-usage.dylib'))
    parser.add_argument('--interval', type=float, default=60)
    parser.add_argument('--duration', type=float, default=86400)
    parser.add_argument('--output', type=Path, help='JSONL output; defaults to stdout')
    args = parser.parse_args()
    if args.pid <= 0 or not (1 <= args.interval <= 86400) or not (1 <= args.duration <= 604800):
        parser.error('PID must be positive; interval 1–86400 seconds; duration 1–604800 seconds')
    library = ctypes.CDLL(str(args.io_library.resolve()))
    library.em_process_io.argtypes = [ctypes.c_int, ctypes.POINTER(ctypes.c_uint64)]
    stream = args.output.open('x') if args.output else sys.stdout
    baseline = None
    began = time.monotonic()
    try:
        while True:
            values = (ctypes.c_uint64 * 3)()
            error = library.em_process_io(args.pid, values)
            if error:
                raise OSError(error, 'cannot sample indexer process')
            current = list(values)
            if baseline is None:
                baseline = current
            if current[2] != baseline[2]:
                raise OSError('process identity changed; start a new recording')
            sample = dict(time=time.time(), elapsedSeconds=time.monotonic() - began,
                          readBytes=current[0], writeBytes=current[1],
                          readBytesDelta=current[0] - baseline[0], writeBytesDelta=current[1] - baseline[1])
            sample.update(status(args.db, args.include_paths))
            print(json.dumps(sample), file=stream, flush=True)
            remaining = args.duration - (time.monotonic() - began)
            if remaining <= 0:
                break
            time.sleep(min(args.interval, remaining))
    finally:
        if args.output:
            stream.close()


if __name__ == '__main__':
    main()
