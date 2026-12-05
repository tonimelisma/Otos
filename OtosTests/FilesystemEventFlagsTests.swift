import CoreServices
import Foundation
@testable import OtosKit
import Testing

struct FilesystemEventFlagsTests {
    // Validates: ARC-041
    /// Each FSEvents flag shape maps to the narrowest scope it safely names: unknown flags,
    /// dropped events, a changed root and a renamed directory scan the whole root; a directory
    /// event or `MustScanSubDirs` scans its subtree (the root itself when the event names it);
    /// a regular file's create upserts that file and its removal deletes it if missing. Only
    /// the known materialization shape is suppressible, never a create.
    @Test func eachFlagShapeMapsToTheNarrowestScopeItNames() {
        func flags(_ bits: Int) -> FilesystemEventFlags {
            FilesystemEventFlags(rawValue: UInt32(bits))
        }
        let file = kFSEventStreamEventFlagItemIsFile
        let directory = kFSEventStreamEventFlagItemIsDir
        let created = kFSEventStreamEventFlagItemCreated
        struct Shape {
            let name: String
            let flags: FilesystemEventFlags
            let scope: FilesystemDirtyScopeKind
            let action: SingleFileReconcileOperation?
            init(_ name: String, _ flags: FilesystemEventFlags, _ scope: FilesystemDirtyScopeKind, _ action: SingleFileReconcileOperation?) {
                (self.name, self.flags, self.scope, self.action) = (name, flags, scope, action)
            }
        }
        let shapes: [Shape] = [
            Shape("unknown", flags(0), .root, nil),
            Shape("file created", flags(created | file), .file, .upsert),
            Shape("file removed", flags(kFSEventStreamEventFlagItemRemoved | file), .file, .deleteIfMissing),
            Shape("directory created", flags(created | directory), .subtree, nil),
            Shape("must scan subdirs", flags(kFSEventStreamEventFlagMustScanSubDirs | directory), .subtree, nil),
            Shape("kernel dropped", flags(kFSEventStreamEventFlagKernelDropped), .root, nil),
            Shape("root changed", flags(kFSEventStreamEventFlagRootChanged), .root, nil),
            Shape("directory renamed", flags(kFSEventStreamEventFlagItemRenamed | directory), .root, nil),
        ]
        for shape in shapes {
            #expect(shape.flags.scopeKind == shape.scope, "\(shape.name)")
            #expect(shape.flags.requiresFullRootScan == (shape.scope == .root), "\(shape.name)")
            #expect(shape.flags.singleFileAction == shape.action, "\(shape.name)")
        }

        let newDirectory = flags(created | directory)
        let month = MediaRelativePath(rawValue: "2026/03")
        #expect(newDirectory.classifiedScope(relativePath: month, isRootPath: false) == .subtree(month))
        #expect(newDirectory.classifiedScope(relativePath: nil, isRootPath: true) == .root)
        let renamed = flags(kFSEventStreamEventFlagItemRenamed | directory)
        #expect(renamed.classifiedScope(relativePath: MediaRelativePath(rawValue: "old"), isRootPath: false) == .root)

        #expect(FilesystemEventFlags(rawValue: 0x1D400).isKnownMaterializationSuppressibleShape)
        #expect(!flags(created | file).isKnownMaterializationSuppressibleShape)
    }
}
