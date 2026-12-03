import Foundation
import XCTest
import GnoixPluginKit

final class GnoixTests: XCTestCase {
    func testPluginKitManifestRoundTrip() throws {
        let json = """
        {
          "id": "demo.plugin",
          "name": "Demo",
          "version": "1.0.0",
          "apiVersion": 1,
          "entryClass": "DemoPluginEntry"
        }
        """
        let data = try XCTUnwrap(json.data(using: .utf8))
        let manifest = try JSONDecoder().decode(GnoixPluginManifest.self, from: data)
        XCTAssertEqual(manifest.id, "demo.plugin")
        XCTAssertEqual(manifest.version, "1.0.0")
        XCTAssertEqual(manifest.apiVersion, 1)
        XCTAssertEqual(manifest.entryClass, "DemoPluginEntry")
    }
}
