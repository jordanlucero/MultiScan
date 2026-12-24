//
//  FileNameOrder.swift
//  MultiScan
//
//  The order files go in by their names. Imported files become pages in this order, so everything that sorts them uses it.
//

import Foundation

nonisolated enum FileNameOrder {
    /// Compares two file names the way the Finder does (2 before 10), **without their extensions first**. With them, "Scan 2.jpg" and "Scan 3.jpg" come before "Scan.jpg", because a space sorts before a period, and page 1 became the last page. That is how a second file of the same name is usually called, also by MultiScan itself (`SharedImportInbox.uniqueFileName`). The whole names decide between "page.jpg" and "page.pdf".
    ///
    /// A folder has no extension: in "2024.01" and "2024.02" what follows the period is part of the name.
    static func compare(_ first: String, _ second: String, areFolders: (Bool, Bool) = (false, false)) -> ComparisonResult {
        func base(_ name: String, isFolder: Bool) -> String { isFolder ? name : (name as NSString).deletingPathExtension }
        let bases = base(first, isFolder: areFolders.0).localizedStandardCompare(base(second, isFolder: areFolders.1))
        return bases == .orderedSame ? first.localizedStandardCompare(second) : bases
    }
}
