import Foundation

// MARK: - MirrorFileStore (the receiver's copy of the sender's data tree)
//
// Equivalent of Juggluco's `getdata`: relative paths from the sender map into
// one private directory per pairing. Handles are small integers echoed back
// to the sender as int16 (sopen reply). Writes are positional (pwrite).
//
// Like JugglucoNG's receiver (getcommand.cpp, issue #166), a "hole" record in
// polls.dat (g == 0) or rawpolls.dat (raw == 0) never overwrites a reading the
// receiver already holds.

final class MirrorFileStore: @unchecked Sendable {
    let root: URL
    private var handles: [Int16: Int32] = [:]
    private var nextHandle: Int16 = 3

    init(root: URL) {
        self.root = root
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    deinit {
        for fd in handles.values { Darwin.close(fd) }
    }

    /// Rejects absolute paths, `..`, and empty components.
    func url(for relative: String) -> URL? {
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard !relative.isEmpty, !relative.hasPrefix("/"),
              !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
        return root.appendingPathComponent(relative)
    }

    func open(_ relative: String) -> Int16 {
        guard let url = url(for: relative) else { return -1 }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = Darwin.open(url.path, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else { return -1 }
        var handle = nextHandle
        while handles[handle] != nil { handle = handle == Int16.max ? 3 : handle + 1 }
        nextHandle = handle == Int16.max ? 3 : handle + 1
        handles[handle] = fd
        return handle
    }

    func makeLength(_ handle: Int16, _ length: UInt32) -> Bool {
        guard let fd = handles[handle] else { return false }
        var st = stat()
        guard fstat(fd, &st) == 0 else { return false }
        if st.st_size < off_t(length) { return ftruncate(fd, off_t(length)) == 0 }
        return true
    }

    func write(_ handle: Int16, offset: UInt32, bytes: ArraySlice<UInt8>) -> Bool {
        guard let fd = handles[handle] else { return false }
        return pwriteAll(fd, bytes, offset: off_t(offset))
    }

    func close(_ handle: Int16) -> Bool {
        guard let fd = handles.removeValue(forKey: handle) else { return false }
        return Darwin.close(fd) == 0
    }

    /// sfileonce: write segments into `relative`, protecting existing readings.
    func writeOnce(_ relative: String, segments: [(offset: Int, bytes: ArraySlice<UInt8>)]) -> Bool {
        guard let url = url(for: relative) else { return false }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = Darwin.open(url.path, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        let kind = PollRecordKind(path: relative)
        for segment in segments {
            var data = Array(segment.bytes)
            if kind != .none {
                mergeHoles(fd: fd, offset: segment.offset, incoming: &data, kind: kind)
            }
            guard pwriteAll(fd, data[...], offset: off_t(segment.offset)) else { return false }
        }
        return true
    }

    /// Atomically replace one complete snapshot, without exposing a partial or
    /// broadly readable temporary file. Ordinary Clone writes remain positional.
    func replaceSnapshot(_ relative: String, bytes: [UInt8]) -> Bool {
        guard let destination = url(for: relative) else { return false }
        let directory = destination.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { return false }
        var temporary = directory.appendingPathComponent(".snapshot.XXXXXX").path.utf8CString
        let fd = temporary.withUnsafeMutableBufferPointer { Darwin.mkstemp($0.baseAddress!) }
        guard fd >= 0 else { return false }
        defer { _ = temporary.withUnsafeBufferPointer { Darwin.unlink($0.baseAddress!) } }
        let written = pwriteAll(fd, bytes[...], offset: 0)
        let closed = Darwin.close(fd) == 0
        guard written, closed else { return false }
        return temporary.withUnsafeBufferPointer { Darwin.rename($0.baseAddress!, destination.path) } == 0
    }

    /// saskfile: read `length` bytes at `offset`; nil when the file is missing.
    func read(_ relative: String, offset: UInt32, length: UInt32) -> [UInt8]? {
        guard let url = url(for: relative) else { return nil }
        let fd = Darwin.open(url.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var buffer = [UInt8](repeating: 0, count: Int(length))
        let got = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, Int(length), off_t(offset)) }
        guard got >= 0 else { return nil }
        return Array(buffer.prefix(got))
    }

    func contents(_ relative: String) -> [UInt8]? {
        guard let url = url(for: relative), let data = try? Data(contentsOf: url) else { return nil }
        return [UInt8](data)
    }

    func removeAll() {
        for fd in handles.values { Darwin.close(fd) }
        handles.removeAll()
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    // MARK: Internals

    enum PollRecordKind {
        case none, scan, raw

        init(path: String) {
            guard path.hasPrefix("sensors/") else { self = .none; return }
            if path.hasSuffix("/rawpolls.dat") { self = .raw }
            else if path.hasSuffix("/polls.dat") { self = .scan }
            else { self = .none }
        }

        var recordSize: Int { self == .scan ? 20 : 2 }

        func isHole(_ bytes: [UInt8], _ at: Int) -> Bool {
            switch self {
            case .scan: return bytes.i32(at + 8) == 0       // ScanData.g
            case .raw: return bytes.u16(at) == 0             // RawData.raw
            case .none: return false
            }
        }
    }

    private func mergeHoles(fd: Int32, offset: Int, incoming: inout [UInt8], kind: PollRecordKind) {
        let size = kind.recordSize
        guard !incoming.isEmpty, offset % size == 0, incoming.count % size == 0 else { return }
        var local = [UInt8](repeating: 0, count: incoming.count)
        let got = local.withUnsafeMutableBytes { pread(fd, $0.baseAddress, incoming.count, off_t(offset)) }
        guard got >= size else { return }
        let records = got / size
        for i in 0..<records {
            let at = i * size
            if kind.isHole(incoming, at) && !kind.isHole(local, at) {
                for j in 0..<size { incoming[at + j] = local[at + j] }
            }
        }
    }

    private func pwriteAll(_ fd: Int32, _ bytes: ArraySlice<UInt8>, offset: off_t) -> Bool {
        var written = 0
        let total = bytes.count
        return bytes.withUnsafeBytes { raw -> Bool in
            while written < total {
                let n = pwrite(fd, raw.baseAddress!.advanced(by: written), total - written, offset + off_t(written))
                if n <= 0 { return false }
                written += n
            }
            return true
        }
    }
}
