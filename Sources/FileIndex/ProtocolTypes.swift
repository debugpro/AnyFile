import Foundation
import AnyFileProtocol

public typealias ScanIssue = AnyFileProtocol.ScanIssue
public typealias ScanCoverage = AnyFileProtocol.ScanCoverage
public typealias IndexManifest = AnyFileProtocol.IndexManifest
public typealias BaseSegmentReference = AnyFileProtocol.BaseSegmentReference
public typealias DeltaReference = AnyFileProtocol.DeltaReference
public typealias ReclamationReport = AnyFileProtocol.ReclamationReport
public typealias StorageWriteReport = AnyFileProtocol.StorageWriteReport
public typealias ResidentStatus = AnyFileProtocol.ResidentStatus
public typealias StableEntryID = AnyFileProtocol.StableEntryID
public typealias MemoryUpdateReport = AnyFileProtocol.MemoryUpdateReport
public typealias SearchColumnReuseReport = AnyFileProtocol.SearchColumnReuseReport
public typealias IdentityBindingReport = AnyFileProtocol.IdentityBindingReport
public typealias BrowseSort = AnyFileProtocol.BrowseSort

public typealias LiveRequest = AnyFileProtocol.LiveRequest
public typealias LiveHit = AnyFileProtocol.LiveHit
public typealias LiveServiceIdentity = AnyFileProtocol.LiveServiceIdentity
public typealias LiveResponse = AnyFileProtocol.LiveResponse

public func callResident(_ request: LiveRequest, directory: Foundation.URL) throws -> LiveResponse {
    try AnyFileProtocol.callResident(request, directory: directory)
}
