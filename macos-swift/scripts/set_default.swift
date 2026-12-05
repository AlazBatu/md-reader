import Cocoa
import UniformTypeIdentifiers

let appURL = URL(fileURLWithPath: "/Applications/MDReader.app")
guard FileManager.default.fileExists(atPath: appURL.path) else {
    fputs("Error: /Applications/MDReader.app not found\n", stderr)
    exit(1)
}

// Register with LaunchServices
let lsregister = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
let p = Process()
p.executableURL = URL(fileURLWithPath: lsregister)
p.arguments = ["-f", appURL.path]
try? p.run()
p.waitUntilExit()

let extensions = ["md", "markdown", "mdown", "mkd"]
var types: [UTType] = []
var seen = Set<String>()

for ext in extensions {
    if let t = UTType(filenameExtension: ext), seen.insert(t.identifier).inserted {
        types.append(t)
    }
}
for id in ["net.daringfireball.markdown"] {
    if let t = UTType(id), seen.insert(t.identifier).inserted {
        types.append(t)
    }
}

let sem = DispatchSemaphore(value: 0)
var hadError = false

for utType in types {
    NSWorkspace.shared.setDefaultApplication(at: appURL, toOpen: utType) { error in
        if let error {
            fputs("Failed for \(utType.identifier): \(error.localizedDescription)\n", stderr)
            hadError = true
        } else {
            print("Default set for \(utType.identifier) -> \(appURL.path)")
        }
        sem.signal()
    }
    sem.wait()
}

// Verify what macOS now reports as default app for a .md file
if let mdType = UTType(filenameExtension: "md"),
   let resolved = NSWorkspace.shared.urlForApplication(toOpen: mdType) {
    print("Verified default for .md (\(mdType.identifier)): \(resolved.path)")
}
exit(hadError ? 1 : 0)
