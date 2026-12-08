import CSearchKernels

extension NaturalNameSortPlan {
    /// Refine conservative-key collisions using only the current eight-byte hit
    /// buffer and a bounded proof stack. Input low words are flat canonical rows;
    /// input high words must prove natural order when unequal. On return only
    /// low words and their complete natural order are meaningful: local keys
    /// belong to separate enclosing groups and the caller must discard them.
    public static func sortRefiningPackedCoordinates(_ coordinates: inout [UInt64], snapshot: IndexSnapshot,
                                                     ascending: Bool, cancellation: CancellationToken) throws {
        guard snapshot.fragments == nil else { throw SearchError.invalidRequest("Natural refinement requires flat canonical names") }
        for (index, coordinate) in coordinates.enumerated() {
            if index & 4095 == 0, cancellation.isCancelled { throw SearchError.cancelled }
            guard coordinate & 0xffffffff < UInt64(snapshot.count) else {
                throw SearchError.invalidRequest("Natural refinement row outside names")
            }
        }
        let handled = try snapshot.keys.withUnsafeBufferPointer { keys -> Bool in
            try snapshot.offsets.withUnsafeBufferPointer { offsets in
                var source = EMSearchFragment(keys: keys.baseAddress, offsets: offsets.baseAddress,
                    logical_rows: nil, row_count: UInt32(snapshot.count))
                var comparisons = 0
                func checkpoint() throws {
                    comparisons += 1
                    if comparisons & 4095 == 0, cancellation.isCancelled { throw SearchError.cancelled }
                }
                func exact(_ left: UInt64, _ right: UInt64) throws -> Bool {
                    try checkpoint()
                    let a = left >> 32, b = right >> 32
                    if a != b { return ascending ? a < b : a > b }
                    let l = Int(left & 0xffffffff), r = Int(right & 0xffffffff)
                    let ls = Int(offsets[l]), le = Int(offsets[l + 1])
                    let rs = Int(offsets[r]), re = Int(offsets[r + 1])
                    let order = em_natural_compare(keys.baseAddress.map { $0.advanced(by: ls) }, le - ls,
                        keys.baseAddress.map { $0.advanced(by: rs) }, re - rs)
                    return order == 0 ? l < r : ascending ? order < 0 : order > 0
                }
                func check(_ status: Int32) throws {
                    if status == -1 { throw SearchError.cancelled }
                    if status != 0 { throw SearchError.invalidRequest("Invalid flat natural-sort proof or row") }
                }
                // A second key sort pays when a large collision bucket can
                // actually split. These <=256 rows select the algorithm only;
                // both alternatives still order every input row exactly.
                func recommendsRefinement(_ rows: UnsafeBufferPointer<UInt64>) throws -> Bool {
                    guard rows.count >= 4096 else { return false }
                    let count = min(256, rows.count)
                    let sample = (0..<count).map { rows[$0 * (rows.count - 1) / (count - 1)] }
                    var counts: [UInt32: Int] = [:]
                    for value in sample { counts[UInt32(value >> 32), default: 0] += 1 }
                    let dominant = counts.max { a, b in a.value == b.value ? a.key > b.key : a.value < b.value }!
                    guard dominant.value * 5 >= count * 2 else { return false }
                    var bucket = sample.filter { UInt32($0 >> 32) == dominant.key }
                    if rows.count < 262_144 {
                        var increasing = true, decreasing = true
                        for index in 1..<bucket.count {
                            let a = Int(bucket[index - 1] & 0xffffffff), b = Int(bucket[index] & 0xffffffff)
                            let startA = Int(offsets[a]), startB = Int(offsets[b])
                            let order = em_natural_compare(keys.baseAddress.map { $0.advanced(by: startA) }, Int(offsets[a + 1]) - startA,
                                keys.baseAddress.map { $0.advanced(by: startB) }, Int(offsets[b + 1]) - startB)
                            if order > 0 { increasing = false }
                            if order < 0 { decreasing = false }
                            if !increasing && !decreasing { break }
                        }
                        // Existing sort is adaptive for already ordered runs.
                        if increasing || decreasing { return false }
                    }
                    let row = Int(bucket[0] & 0xffffffff), start = Int(offsets[row])
                    var plan = EMNaturalSortPlan()
                    try check(em_natural_sort_initialize(&plan, keys.baseAddress.map { $0.advanced(by: start) }, Int(offsets[row + 1]) - start))
                    // Use the FULL bucket for range bounds: a rare UInt64
                    // outlier can collapse sampled small values into one key.
                    try check(em_natural_sort_observe_bucket(&plan, &source, rows.baseAddress, rows.count,
                        dominant.key, cancellation.pointer))
                    let bucketCount = bucket.count
                    try check(em_natural_sort_pack_flat(&plan, &source, &bucket, bucketCount, cancellation.pointer))
                    var refined: [UInt32: Int] = [:]
                    for value in bucket { refined[UInt32(value >> 32), default: 0] += 1 }
                    return refined.values.max()! * 4 <= bucket.count * 3
                }
                func partition(_ rows: UnsafeMutableBufferPointer<UInt64>, depth: Int) throws {
                    if cancellation.isCancelled { throw SearchError.cancelled }
                    guard rows.count >= 4096, depth < 8 else {
                        var values = rows; try values.sort(by: exact); return
                    }
                    var values = rows
                    try values.sort { left, right in
                        try checkpoint()
                        let a = left >> 32, b = right >> 32
                        return a == b ? left & 0xffffffff < right & 0xffffffff : ascending ? a < b : a > b
                    }
                    var start = 0
                    while start < values.count {
                        if cancellation.isCancelled { throw SearchError.cancelled }
                        let key = values[start] >> 32
                        var end = start + 1
                        while end < values.count && values[end] >> 32 == key {
                            if end & 4095 == 0, cancellation.isCancelled { throw SearchError.cancelled }
                            end += 1
                        }
                        var group = UnsafeMutableBufferPointer(rebasing: values[start..<end])
                        if group.count >= 4096 {
                            let row = Int(group[0] & 0xffffffff), begin = Int(offsets[row]), finish = Int(offsets[row + 1])
                            var plan = EMNaturalSortPlan()
                            try check(em_natural_sort_initialize(&plan, keys.baseAddress.map { $0.advanced(by: begin) }, finish - begin))
                            try check(em_natural_sort_observe_flat(&plan, &source, group.baseAddress, group.count, cancellation.pointer))
                            try check(em_natural_sort_pack_flat(&plan, &source, group.baseAddress, group.count, cancellation.pointer))
                            var splits = false
                            if plan.numeric == 0 {
                                let first = group[0] >> 32
                                for index in 1..<group.count {
                                    if index & 4095 == 0, cancellation.isCancelled { throw SearchError.cancelled }
                                    if group[index] >> 32 != first { splits = true; break }
                                }
                            }
                            if splits { try partition(group, depth: depth + 1) }
                            else { try group.sort(by: exact) }
                        } else { try group.sort(by: exact) }
                        start = end
                    }
                }
                guard try coordinates.withUnsafeBufferPointer({ try recommendsRefinement($0) }) else { return false }
                try coordinates.withUnsafeMutableBufferPointer { try partition($0, depth: 0) }
                return true
            }
        }
        if !handled {
            try sortPackedCoordinates(&coordinates, snapshot: snapshot, ascending: ascending, cancellation: cancellation)
        }
        if cancellation.isCancelled { throw SearchError.cancelled }
    }
}
