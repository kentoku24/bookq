import Foundation

/// Examples of the API contract (`api/dist/examples.json`), for the types
/// that BookqCore decodes itself. The app's tests read the same file
/// through `SpecExamples`.
enum SpecBundle {
    struct Missing: Error, CustomStringConvertible {
        var description: String
    }

    static func data(_ operationId: String, status: String = "200", name: String = "default",
                     from filePath: String) throws -> Data {
        let bundle = TestRepo.fixture("api/dist/examples.json", from: filePath) as? [String: Any]
        let examples = bundle?["examples"] as? [[String: Any]] ?? []
        guard let value = examples.first(where: {
            $0["operationId"] as? String == operationId
                && "\($0["status"] ?? "")" == status
                && $0["name"] as? String == name
        })?["value"] else {
            throw Missing(description: "no example \(operationId) \(status) [\(name)]")
        }
        return try JSONSerialization.data(withJSONObject: value)
    }
}
