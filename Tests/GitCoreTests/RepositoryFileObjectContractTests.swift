import Foundation
import XCTest
@testable import GitCore

final class RepositoryFileObjectContractTests: XCTestCase {
    private struct Fixture: Decodable {
        struct Object: Decodable {
            let mode: String
            let oid: String

            var fileObject: RepositoryFileObject { .init(mode: mode, oid: oid) }
        }

        struct Lookup: Decodable {
            let path, tree, index: String
            let head: Object?
            let stages: [Int: Object]
        }

        let cases: [Lookup]
    }

    func testFileObjectsMatchTheSharedPluginContract() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixture = try JSONDecoder().decode(Fixture.self,
            from: Data(contentsOf: root.appendingPathComponent("Contracts/repository-file-objects.json")))
        for lookup in fixture.cases {
            let head = RepositoryFileObject.treeEntries(Data(lookup.tree.utf8))
                .first { $0.path.utf8.elementsEqual(lookup.path.utf8) }?.object
            let index = RepositoryFileObject.indexEntries(Data(lookup.index.utf8), path: lookup.path)
            let stages = Dictionary(uniqueKeysWithValues: index.map { ($0.key.rawValue, $0.value) })
            XCTAssertEqual(head, lookup.head?.fileObject, lookup.path.debugDescription)
            XCTAssertEqual(stages, lookup.stages.mapValues(\.fileObject), lookup.path.debugDescription)
        }
    }
}
