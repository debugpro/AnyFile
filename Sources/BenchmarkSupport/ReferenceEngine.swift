import Foundation
import SearchCore

public struct ReferenceResult {
    public let ids:[UInt64]
    public let top:[RankedHit]
}

/// Deliberately slow independent implementation: no C matcher, planner or bitmap.
public enum ReferenceEngine {
    public static func search(_ request:SearchRequest,snapshot:IndexSnapshot) -> ReferenceResult {
        let pattern=Array(request.literal.precomposedStringWithCanonicalMapping.lowercased().precomposedStringWithCanonicalMapping.utf8)
        var ids:[UInt64]=[],top:[RankedHit]=[]
        let delimiters=Set<UInt8>([32,95,45,46,47,40,91])
        for row in 0..<snapshot.count {
            if let kind=request.kind,kind != snapshot.kind(at:row) { continue }
            let text=Array(snapshot.name(at:row).precomposedStringWithCanonicalMapping.lowercased().precomposedStringWithCanonicalMapping.utf8)
            var best:Int? = pattern.isEmpty ? 0:nil
            if !pattern.isEmpty && pattern.count<=text.count {
                for start in 0...(text.count-pattern.count) {
                    var equal=true
                    for j in pattern.indices where text[start+j] != pattern[j] { equal=false;break }
                    if equal {
                        let rank=text.count==pattern.count ? 4:start==0 ? 3:delimiters.contains(text[start-1]) ? 2:1
                        best=max(best ?? 0,rank)
                    }
                }
            }
            guard let rank=best else { continue }
            let id=UInt64(row)+1;ids.append(id)
            guard request.topK>0 else { continue }
            let hit=RankedHit(entryID:id,rank:UInt32(rank))
            if top.count<request.topK || RankedHit.precedes(hit,top.last!) {
                let insertion=top.firstIndex(where:{ RankedHit.precedes(hit,$0) }) ?? top.count
                top.insert(hit,at:insertion)
                if top.count>request.topK { top.removeLast() }
            }
        }
        return ReferenceResult(ids:ids,top:top)
    }

    public static func validate(_ result:ResultHandle,against expected:ReferenceResult) throws {
        guard result.totalCount==expected.ids.count else { throw SearchError.invalidRequest("Wrong total: \(result.totalCount), expected \(expected.ids.count)") }
        let cursor=result.makeCursor();var offset=0
        while true {
            let page=cursor.next(limit:997)
            if page.isEmpty { break }
            guard offset+page.count<=expected.ids.count,
                  page.elementsEqual(expected.ids[offset..<(offset+page.count)]) else {
                throw SearchError.invalidRequest("Full identity set mismatch at offset \(offset)")
            }
            offset += page.count
        }
        guard offset==expected.ids.count,result.top==expected.top else {
            throw SearchError.invalidRequest("Missing identities or incorrect ranked Top K")
        }
    }
}
