//
//  URLIdentifiable.swift
//  PluginKit / Contract
//
//  `sheet(item:)` 等场景需要 URL 可标识。
//

import Foundation

extension URL: @retroactive Identifiable {
    public var id: String { absoluteString }
}
