import Foundation
import SwiftUI
import UIKit

// MARK: - helpers

struct PickedFile: Identifiable {
    let id = UUID()
    let url: URL
    let name: String
    var size: UInt64
}

private func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xff)] }
private func be32(_ v: UInt32) -> [UInt8] {
    [UInt8(v >> 24), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]
}
private func be64(_ v: UInt64) -> [UInt8] { be32(UInt32(v >> 32)) + be32(UInt32(v & 0xffff_ffff)) }

private func writeRaw(_ fd: Int32, _ raw: UnsafeRawBufferPointer) -> Bool {
    guard let base = raw.baseAddress else { return true }
    var off = 0
    while off < raw.count {
        let n = send(fd, base + off, raw.count - off, 0)
        if n < 0 { if errno == EINTR { continue }; return false }
        if n == 0 { return false }
        off += n
    }
    return true
}

private func writeFully(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
    bytes.withUnsafeBytes { writeRaw(fd, $0) }
}

private func writeFully(_ fd: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { writeRaw(fd, $0) }
}

private func readFully(_ fd: Int32, _ count: Int) -> [UInt8]? {
    var buf = [UInt8](repeating: 0, count: count)
    var off = 0
    while off < count {
        let n = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + off, count - off, 0) }
        if n < 0 { if errno == EINTR { continue }; return nil }
        if n == 0 { return nil }
        off += n
    }
    return buf
}

private func setRecvTimeout(_ fd: Int32, seconds: Int) {
    var tv = timeval(tv_sec: seconds, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
}

// MARK: - bridge

/// Listens on a TCP port on the iPhone. The PS4 reaches this port through the USB cable
/// (Apple's usbmux tunnel), so no Wi-Fi or network is involved.
final class Bridge: ObservableObject {
    static let port: UInt16 = 38099

    @Published var files: [PickedFile] = []
    @Published var connected = false
    @Published var sending = false
    @Published var status = "Starting..."
    @Published var currentName = ""
    @Published var progress = 0.0
    @Published var summary = ""

    private var listenFD: Int32 = -1
    private var clientFD: Int32 = -1
    private let stateLock = NSLock()
    private let ioSem = DispatchSemaphore(value: 1)   // held while a batch is being sent

    private func ui(_ block: @escaping () -> Void) { DispatchQueue.main.async(execute: block) }

    // MARK: listener

    func start() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard listenFD < 0 else { return }
        signal(SIGPIPE, SIG_IGN)

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { ui { self.status = "Cannot create socket" }; return }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = Bridge.port.bigEndian
        addr.sin_addr.s_addr = in_addr_t(0)
        let bound = withUnsafePointer(to: &addr) { p -> Bool in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                bind(fd, sp, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard bound, listen(fd, 4) == 0 else {
            close(fd)
            ui { self.status = "Cannot listen on port \(Bridge.port)" }
            return
        }
        listenFD = fd
        ui { self.status = "Waiting for the PS4..." }
        Thread.detachNewThread { [weak self] in self?.acceptLoop(fd) }
    }

    func stop() {
        stateLock.lock()
        let l = listenFD, c = clientFD
        listenFD = -1
        clientFD = -1
        stateLock.unlock()
        if c >= 0 { shutdown(c, SHUT_RDWR) }
        if l >= 0 { close(l) }
    }

    /// Called when the app becomes active again (iOS may have torn the socket down).
    func resume() {
        stateLock.lock()
        let l = listenFD
        stateLock.unlock()
        if l >= 0 && fcntl(l, F_GETFD) == -1 {
            stateLock.lock(); listenFD = -1; stateLock.unlock()
        }
        start()
    }

    private func isCurrent(_ fd: Int32) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return listenFD == fd
    }

    private func acceptLoop(_ lfd: Int32) {
        while isCurrent(lfd) {
            var p = pollfd(fd: lfd, events: Int16(POLLIN), revents: 0)
            let r = poll(&p, 1, 500)
            if r < 0 { if errno == EINTR { continue }; break }
            if r == 0 { continue }
            let cfd = accept(lfd, nil, nil)
            if cfd < 0 { continue }
            var one: Int32 = 1
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            serve(cfd)
        }
        stateLock.lock()
        if listenFD == lfd { listenFD = -1 }
        stateLock.unlock()
    }

    // MARK: one PS4 connection

    private func serve(_ fd: Int32) {
        defer { close(fd) }
        let magic: [UInt8] = Array("LNYX".utf8)
        let helloReply: [UInt8] = magic + [1, 0, 0, 0]

        setRecvTimeout(fd, seconds: 10)
        guard let hello = readFully(fd, 8), Array(hello[0..<4]) == magic else { return }
        guard writeFully(fd, helloReply) else { return }
        setRecvTimeout(fd, seconds: 0)

        stateLock.lock(); clientFD = fd; stateLock.unlock()
        ui { self.connected = true; self.status = "PS4 connected" }

        // Idle monitor: notice when the PS4 app closes. It steps aside while a batch is sending.
        while true {
            if ioSem.wait(timeout: .now()) == .success {
                var alive = true
                var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let r = poll(&p, 1, 300)
                if r < 0 {
                    alive = (errno == EINTR)
                } else if r > 0 {
                    var b: UInt8 = 0
                    let n = recv(fd, &b, 1, 0)
                    if n == 0 || (n < 0 && errno != EINTR && errno != EAGAIN) { alive = false }
                }
                ioSem.signal()
                if !alive { break }
            } else {
                usleep(100_000)
            }
            stateLock.lock(); let still = (clientFD == fd); stateLock.unlock()
            if !still { break }
        }

        stateLock.lock()
        if clientFD == fd { clientFD = -1 }
        stateLock.unlock()
        ui { self.connected = false; self.status = "Waiting for the PS4..." }
    }

    // MARK: file list

    func add(urls: [URL]) {
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            files.append(PickedFile(url: url, name: url.lastPathComponent, size: UInt64(max(size, 0))))
        }
    }

    func remove(at offsets: IndexSet) {
        files.remove(atOffsets: offsets)
    }

    // MARK: sending

    func sendBatch() {
        guard !sending, !files.isEmpty else { return }
        stateLock.lock(); let fd = clientFD; stateLock.unlock()
        guard fd >= 0 else {
            status = "PS4 not connected yet. Start Lunyx Bridge on the PS4."
            return
        }
        sending = true
        progress = 0
        summary = ""
        let batch = files
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.runBatch(fd: fd, batch: batch)
        }
    }

    func cancel() {
        stateLock.lock(); let c = clientFD; stateLock.unlock()
        if c >= 0 { shutdown(c, SHUT_RDWR) }   // the PS4 app reconnects by itself
    }

    private func finish(_ message: String, success: Bool) {
        ui {
            self.sending = false
            self.currentName = ""
            self.summary = message
            if success { self.progress = 1; self.files.removeAll() }
        }
    }

    private func runBatch(fd: Int32, batch: [PickedFile]) {
        ioSem.wait()
        defer { ioSem.signal() }

        struct Opened { let file: PickedFile; let handle: FileHandle; let size: UInt64; let scoped: Bool }
        var opened: [Opened] = []

        func closeAll() {
            for o in opened {
                try? o.handle.close()
                if o.scoped { o.file.url.stopAccessingSecurityScopedResource() }
            }
            opened.removeAll()
        }
        func bail(_ message: String) {
            closeAll()
            shutdown(fd, SHUT_RDWR)          // stream is out of sync now; the PS4 reconnects
            finish(message, success: false)
        }

        // open everything first so a bad file cannot leave the stream half-way
        for f in batch {
            let scoped = f.url.startAccessingSecurityScopedResource()
            guard let h = try? FileHandle(forReadingFrom: f.url),
                  let size = try? h.seekToEnd() else {
                if scoped { f.url.stopAccessingSecurityScopedResource() }
                closeAll()
                finish("Cannot read \(f.name)", success: false)
                return
            }
            try? h.seek(toOffset: 0)
            opened.append(Opened(file: f, handle: h, size: size, scoped: scoped))
        }

        let total = opened.reduce(UInt64(0)) { $0 + $1.size }
        var done: UInt64 = 0
        var failed = 0
        var lastUI = CFAbsoluteTimeGetCurrent()

        guard writeFully(fd, be32(UInt32(opened.count))) else { bail("Connection to the PS4 lost"); return }

        for o in opened {
            let name = o.file.name
            ui { self.currentName = name }
            let nameBytes = Array(name.utf8.prefix(255))
            var header = be16(UInt16(nameBytes.count))
            header += nameBytes
            header += be64(o.size)
            guard writeFully(fd, header) else { bail("Connection to the PS4 lost"); return }

            var left = o.size
            while left > 0 {
                let want = Int(min(left, 262_144))
                guard let chunk = try? o.handle.read(upToCount: want), !chunk.isEmpty else {
                    bail("Could not read \(name)")
                    return
                }
                guard writeFully(fd, chunk) else { bail("Connection to the PS4 lost"); return }
                left -= UInt64(chunk.count)
                done += UInt64(chunk.count)
                let now = CFAbsoluteTimeGetCurrent()
                if now - lastUI > 0.1 {
                    lastUI = now
                    let frac = total == 0 ? 1.0 : Double(done) / Double(total)
                    ui { self.progress = frac }
                }
            }
            guard let ack = readFully(fd, 1) else { bail("The PS4 stopped answering"); return }
            if ack[0] != 0 { failed += 1 }
        }

        let count = opened.count
        closeAll()
        if failed == 0 {
            finish("Sent \(count) file(s) to the PS4", success: true)
        } else {
            finish("Sent, but the PS4 reported \(failed) error(s). Check its notifications.", success: false)
        }
    }
}
