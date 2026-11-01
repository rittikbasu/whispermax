import CryptoKit
import Foundation

enum FluidSpeechProModelPackage {
    // Pin the small manifest to the official Pro 1.0 package that was preflighted for this trial.
    private static let manifestSHA256 = "94651862cdad19f1ba0a2bed8ec205d664fd2ecd5c031098b347fff77fd79f1d"
    private static let requiredModelBundles = [
        "Preprocessor.mlmodelc",
        "Encoder.mlmodelc",
        "Decoder.mlmodelc",
        "JointDecision.mlmodelc",
    ]

    static func isValidInstallation(at directory: URL) -> Bool {
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return false
        }

        for bundleName in requiredModelBundles {
            let bundleURL = directory.appendingPathComponent(bundleName, isDirectory: true)
            guard manager.fileExists(atPath: bundleURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                return false
            }
        }

        let vocabularyURL = directory.appendingPathComponent("parakeet_vocab.json")
        guard manager.fileExists(atPath: vocabularyURL.path),
              let manifest = try? Data(contentsOf: directory.appendingPathComponent("manifest.json")),
              SHA256.hash(data: manifest).map({ String(format: "%02x", $0) }).joined() == manifestSHA256
        else {
            return false
        }

        return true
    }
}
