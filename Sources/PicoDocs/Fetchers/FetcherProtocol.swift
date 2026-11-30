//
//  File.swift
//  PicoDocs
//
//  Created by Ronald Mannak on 1/12/25.
//

import Foundation
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

public protocol FetcherProtocol {

    var url: URL { get }
    
    init(url: URL)
    
    func fetch(progressHandler: ((Progress) -> Void)?) async throws -> (Data?, UTType?, [URL]?)
}
