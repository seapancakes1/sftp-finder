import Foundation
import CLibcurl

/// Thin wrapper around a single libcurl "easy" handle. One instance per
/// operation; `FTPClientCurl` constructs, configures, and performs a fresh
/// handle for each list / download / upload / control-command call.
///
/// Not an actor — callers must ensure no concurrent use. libcurl easy handles
/// aren't safe for concurrent `curl_easy_perform` calls; the serial
/// `performQueue` below plus the caller (an actor) provide the ordering.
final class CurlEasyHandle: @unchecked Sendable {
    private let handle: UnsafeMutableRawPointer

    fileprivate var writeBuffer = Data()
    fileprivate var readBuffer = Data()
    fileprivate var readOffset = 0

    private var slists: [OpaquePointer] = []

    init() throws {
        guard let h = curl_easy_init() else {
            throw FTPError.curl(code: Int32(CURLE_FAILED_INIT.rawValue), message: "curl_easy_init failed")
        }
        self.handle = h
    }

    deinit {
        for list in slists {
            curl_slist_free_all(.init(list))
        }
        curl_easy_cleanup(.init(handle))
    }

    // MARK: - Options

    func setOption(_ option: CURLoption, _ value: Int) throws {
        try throwIfError(moor_curl_setopt_long(.init(handle), option, value))
    }

    func setOption(_ option: CURLoption, _ value: Bool) throws {
        try setOption(option, value ? 1 : 0)
    }

    func setOption(_ option: CURLoption, _ value: String) throws {
        try value.withCString { cstr in
            try throwIfError(moor_curl_setopt_str(.init(handle), option, cstr))
        }
    }

    /// Sends a list of FTP raw commands via `CURLOPT_QUOTE` / `CURLOPT_POSTQUOTE`.
    /// The slist is freed when this handle is destroyed.
    func setQuote(_ option: CURLoption, commands: [String]) throws {
        var list: UnsafeMutablePointer<curl_slist>? = nil
        for cmd in commands {
            list = cmd.withCString { curl_slist_append(list, $0) }
        }
        if let l = list {
            slists.append(OpaquePointer(l))
        }
        try throwIfError(moor_curl_setopt_slist(.init(handle), option, list))
    }

    /// Routes the server's response body into `writeBuffer`. Call `perform()`
    /// and read the returned `Data`.
    func captureResponseBody() throws {
        let ptr = Unmanaged.passUnretained(self).toOpaque()
        try throwIfError(moor_curl_setopt_write_func(.init(handle), curlWriteCallback, ptr))
    }

    /// Sends `data` as the request body (e.g. FTP STOR). Sets
    /// `CURLOPT_INFILESIZE_LARGE` to match.
    func sendBody(_ data: Data) throws {
        self.readBuffer = data
        self.readOffset = 0
        let ptr = Unmanaged.passUnretained(self).toOpaque()
        try throwIfError(moor_curl_setopt_read_func(.init(handle), curlReadCallback, ptr))
        try setOption(CURLOPT_INFILESIZE_LARGE, data.count)
        try setOption(CURLOPT_UPLOAD, true)
    }

    // MARK: - Perform

    /// Runs `curl_easy_perform` on a dedicated serial queue. Returns the
    /// captured response body (empty if `captureResponseBody` wasn't called).
    func perform() async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            CurlEasyHandle.performQueue.async { [handle, self] in
                self.writeBuffer.removeAll(keepingCapacity: true)
                self.readOffset = 0
                let code = curl_easy_perform(.init(handle))
                if code != CURLE_OK {
                    let msg = String(cString: curl_easy_strerror(code))
                    cont.resume(throwing: FTPError.curl(code: Int32(code.rawValue), message: msg))
                } else {
                    cont.resume(returning: self.writeBuffer)
                }
            }
        }
    }

    private func throwIfError(_ code: CURLcode) throws {
        if code == CURLE_OK { return }
        let msg = String(cString: curl_easy_strerror(code))
        throw FTPError.curl(code: Int32(code.rawValue), message: msg)
    }

    private static let performQueue = DispatchQueue(
        label: "co.later.Moor.curl.perform",
        qos: .userInitiated
    )

    fileprivate func appendWrite(_ ptr: UnsafePointer<CChar>, count: Int) {
        ptr.withMemoryRebound(to: UInt8.self, capacity: count) { bytes in
            writeBuffer.append(bytes, count: count)
        }
    }

    fileprivate func consumeRead(into dst: UnsafeMutablePointer<CChar>, capacity: Int) -> Int {
        let remaining = readBuffer.count - readOffset
        let toCopy = min(remaining, capacity)
        if toCopy == 0 { return 0 }
        readBuffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            memcpy(dst, base.advanced(by: readOffset), toCopy)
        }
        readOffset += toCopy
        return toCopy
    }
}

// MARK: - C callback trampolines

private func curlWriteCallback(
    _ ptr: UnsafeMutablePointer<CChar>?,
    _ size: Int,
    _ nmemb: Int,
    _ userdata: UnsafeMutableRawPointer?
) -> Int {
    guard let ptr, let userdata else { return 0 }
    let instance = Unmanaged<CurlEasyHandle>.fromOpaque(userdata).takeUnretainedValue()
    let total = size * nmemb
    instance.appendWrite(ptr, count: total)
    return total
}

private func curlReadCallback(
    _ ptr: UnsafeMutablePointer<CChar>?,
    _ size: Int,
    _ nmemb: Int,
    _ userdata: UnsafeMutableRawPointer?
) -> Int {
    guard let ptr, let userdata else { return 0 }
    let instance = Unmanaged<CurlEasyHandle>.fromOpaque(userdata).takeUnretainedValue()
    return instance.consumeRead(into: ptr, capacity: size * nmemb)
}
