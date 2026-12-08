import Foundation
import CLibcurl

/// How the control connection is secured.
public enum FTPTLSMode: Sendable, Equatable {
    case none
    /// `ftp://` with AUTH TLS, required.
    case explicit
    /// `ftps://`, TLS from the first byte (conventionally port 990).
    case implicit
}

/// Everything about a server needed to open a session.
struct FTPConnectionConfig: Sendable, Equatable {
    var host: String
    var port: Int
    var username: String
    var password: String
    var tls: FTPTLSMode

    var scheme: String { tls == .implicit ? "ftps" : "ftp" }
}

/// One libcurl operation, described as data.
struct CurlRequest {
    enum Body {
        /// Nothing is transferred (quote commands, MLST, ...).
        case none
        /// The data connection's bytes are returned in `CurlOutput.body`.
        case collect
        /// RETR, streamed into the handle.
        case download(FileHandle)
        /// STOR, streamed from the handle.
        case upload(FileHandle, size: Int64)
    }

    enum Deadline {
        /// Total timeout (`metadataTimeout`). For control-only commands.
        case metadata
        /// No total timeout; aborts only after `idleTimeout` seconds with no
        /// bytes moving. For listings and file transfers.
        case transfer
    }

    var url: String
    /// Sent with CURLOPT_QUOTE: after login, before libcurl changes directory.
    var quote: [String] = []
    /// Replaces the listing verb (e.g. `MLSD`) for a directory URL.
    var customRequest: String?
    /// Skip the data transfer.
    var nobody = false
    var body: Body = .none
    var deadline: Deadline = .metadata
}

struct CurlOutput {
    var body: Data
    /// Server replies seen on the control connection, one per line, CRLF
    /// stripped. Includes multi-line replies such as MLST.
    var controlLines: [String]
    var responseCode: Int
}

/// Runs libcurl operations without blocking Swift Concurrency threads and
/// without serializing unrelated servers: every operation gets its own
/// `Thread`.
enum CurlOperation {
    static let connectTimeout = 10
    static let metadataTimeout = 30
    static let idleTimeout = 30

    /// Performs `request`. Throws `CurlFailure` for libcurl/FTP failures and
    /// `RemoteError.cancelled` when the calling Task was cancelled.
    static func run(
        config: FTPConnectionConfig,
        request: CurlRequest,
        progress: TransferProgress? = nil
    ) async throws -> CurlOutput {
        let context = CurlTransferContext(progress: progress)
        let result: Result<CurlOutput, CurlFailure> = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Result<CurlOutput, CurlFailure>, Never>) in
                let thread = Thread {
                    cont.resume(returning: perform(config: config, request: request, context: context))
                }
                thread.name = "io.moor.ftp.curl"
                thread.stackSize = 1 << 20
                thread.qualityOfService = .userInitiated
                thread.start()
            }
        } onCancel: {
            context.cancel()
        }
        switch result {
        case .success(let output):
            return output
        case .failure(let failure):
            if context.isCancelled || failure.code == CurlCode.abortedByCallback {
                throw RemoteError.cancelled
            }
            throw failure
        }
    }

    // MARK: - Perform (runs on the operation's own thread)

    private static func perform(
        config: FTPConnectionConfig,
        request: CurlRequest,
        context: CurlTransferContext
    ) -> Result<CurlOutput, CurlFailure> {
        func failure(_ code: Int32, _ message: String) -> CurlFailure {
            CurlFailure(code: code, responseCode: 0, message: message, connected: false)
        }
        if context.isCancelled {
            return .failure(failure(CurlCode.abortedByCallback, "Cancelled"))
        }
        guard let easy = curl_easy_init() else {
            return .failure(failure(2, "curl_easy_init failed"))
        }
        let errorBuffer = UnsafeMutablePointer<CChar>.allocate(capacity: 256)
        errorBuffer.initialize(repeating: 0, count: 256)
        var slist: UnsafeMutablePointer<curl_slist>?
        defer {
            curl_easy_cleanup(easy)
            if let slist { curl_slist_free_all(slist) }
            errorBuffer.deallocate()
        }

        var setupError: CURLcode = CURLE_OK
        func check(_ code: CURLcode) {
            if code != CURLE_OK && setupError == CURLE_OK { setupError = code }
        }
        func setLong(_ option: CURLoption, _ value: Int) { check(moor_curl_setopt_long(easy, option, value)) }
        func setString(_ option: CURLoption, _ value: String) {
            value.withCString { check(moor_curl_setopt_str(easy, option, $0)) }
        }

        let userdata = Unmanaged.passUnretained(context).toOpaque()

        setString(CURLOPT_URL, request.url)
        setLong(CURLOPT_PORT, config.port)
        setString(CURLOPT_USERNAME, config.username)
        setString(CURLOPT_PASSWORD, config.password)
        setLong(CURLOPT_NOSIGNAL, 1)
        setLong(CURLOPT_FTP_USE_EPSV, 1)
        // Use the control connection's address for the data connection, so a
        // server behind NAT that advertises a private address still works.
        setLong(CURLOPT_FTP_SKIP_PASV_IP, 1)
        setLong(CURLOPT_CONNECTTIMEOUT, connectTimeout)
        check(moor_curl_setopt_ptr(easy, CURLOPT_ERRORBUFFER, errorBuffer))

        switch config.tls {
        case .none:
            break
        case .explicit, .implicit:
            setLong(CURLOPT_USE_SSL, Int(CURLUSESSL_ALL.rawValue))
            setLong(CURLOPT_SSL_VERIFYPEER, 1)
            setLong(CURLOPT_SSL_VERIFYHOST, 2)
        }

        switch request.deadline {
        case .metadata:
            setLong(CURLOPT_TIMEOUT, metadataTimeout)
        case .transfer:
            // No total timeout: a big file may legitimately take hours. Abort
            // only when under 1 byte/s for `idleTimeout` seconds.
            setLong(CURLOPT_LOW_SPEED_LIMIT, 1)
            setLong(CURLOPT_LOW_SPEED_TIME, idleTimeout)
            setLong(CURLOPT_SERVER_RESPONSE_TIMEOUT, 60)
        }

        if !request.quote.isEmpty {
            for command in request.quote {
                slist = command.withCString { curl_slist_append(slist, $0) }
            }
            check(moor_curl_setopt_slist(easy, CURLOPT_QUOTE, slist))
        }
        if let custom = request.customRequest { setString(CURLOPT_CUSTOMREQUEST, custom) }
        if request.nobody { setLong(CURLOPT_NOBODY, 1) }

        switch request.body {
        case .none:
            break
        case .collect:
            context.collect = true
            check(moor_curl_setopt_write_func(easy, curlWriteCallback, userdata))
        case .download(let handle):
            context.downloadHandle = handle
            check(moor_curl_setopt_write_func(easy, curlWriteCallback, userdata))
        case .upload(let handle, let size):
            context.uploadHandle = handle
            check(moor_curl_setopt_read_func(easy, curlReadCallback, userdata))
            setLong(CURLOPT_UPLOAD, 1)
            check(moor_curl_setopt_offt(easy, CURLOPT_INFILESIZE_LARGE, Int(size)))
        }
        check(moor_curl_setopt_header_func(easy, curlHeaderCallback, userdata))
        setLong(CURLOPT_NOPROGRESS, 0)
        check(moor_curl_setopt_xferinfo_func(easy, curlProgressCallback, userdata))

        if setupError != CURLE_OK {
            return .failure(failure(Int32(setupError.rawValue), String(cString: curl_easy_strerror(setupError))))
        }

        let code = curl_easy_perform(easy)

        var responseCode: Int = 0
        _ = moor_curl_getinfo_long(easy, CURLINFO_RESPONSE_CODE, &responseCode)
        var connectTime: Double = 0
        _ = moor_curl_getinfo_double(easy, CURLINFO_CONNECT_TIME, &connectTime)

        if code == CURLE_OK {
            return .success(CurlOutput(body: context.body, controlLines: context.controlLines, responseCode: responseCode))
        }
        var message = String(cString: errorBuffer)
        if message.isEmpty { message = String(cString: curl_easy_strerror(code)) }
        var result = CurlFailure(
            code: Int32(code.rawValue),
            responseCode: responseCode,
            message: message,
            connected: connectTime > 0 || responseCode > 0
        )
        if let error = context.localError {
            result.localError = error.localizedDescription
            let nsError = error as NSError
            result.localOutOfSpace = nsError.code == NSFileWriteOutOfSpaceError
                || (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOSPC))
                || ((nsError.userInfo[NSUnderlyingErrorKey] as? NSError).map {
                    $0.domain == NSPOSIXErrorDomain && $0.code == Int(ENOSPC)
                } ?? false)
        }
        return .failure(result)
    }
}

// MARK: - Per-operation state

/// State shared between the Swift caller (cancellation) and the curl thread
/// (everything else). Only `cancelled` is touched from two threads.
final class CurlTransferContext: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var collect = false
    var body = Data()
    var controlLines: [String] = []
    var downloadHandle: FileHandle?
    var uploadHandle: FileHandle?
    var localError: Error?

    private let progress: TransferProgress?
    private var lastReported: Int64 = -1

    init(progress: TransferProgress?) {
        self.progress = progress
    }

    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func report(_ bytes: Int64) {
        guard let progress, bytes != lastReported else { return }
        lastReported = bytes
        progress(bytes)
    }

    func appendControlLine(_ line: String) {
        // A runaway server must not grow this without bound.
        if controlLines.count < 2_000 { controlLines.append(line) }
    }
}

// MARK: - C callback trampolines

private let readFuncAbort = 0x1000_0000  // CURL_READFUNC_ABORT

private func curlWriteCallback(
    _ ptr: UnsafeMutablePointer<CChar>?, _ size: Int, _ nmemb: Int, _ userdata: UnsafeMutableRawPointer?
) -> Int {
    guard let ptr, let userdata else { return 0 }
    let context = Unmanaged<CurlTransferContext>.fromOpaque(userdata).takeUnretainedValue()
    let total = size * nmemb
    if total == 0 { return 0 }
    if context.isCancelled { return 0 }
    if context.collect {
        context.body.append(UnsafeBufferPointer(start: UnsafeRawPointer(ptr).assumingMemoryBound(to: UInt8.self), count: total))
        return total
    }
    guard let handle = context.downloadHandle else { return total }
    do {
        try handle.write(contentsOf: Data(bytes: ptr, count: total))
        return total
    } catch {
        context.localError = error
        return 0
    }
}

private func curlReadCallback(
    _ ptr: UnsafeMutablePointer<CChar>?, _ size: Int, _ nmemb: Int, _ userdata: UnsafeMutableRawPointer?
) -> Int {
    guard let ptr, let userdata else { return readFuncAbort }
    let context = Unmanaged<CurlTransferContext>.fromOpaque(userdata).takeUnretainedValue()
    if context.isCancelled { return readFuncAbort }
    guard let handle = context.uploadHandle else { return 0 }
    let capacity = size * nmemb
    do {
        guard let data = try handle.read(upToCount: capacity), !data.isEmpty else { return 0 }
        data.copyBytes(to: UnsafeMutableRawBufferPointer(start: ptr, count: capacity))
        return data.count
    } catch {
        context.localError = error
        return readFuncAbort
    }
}

private func curlHeaderCallback(
    _ ptr: UnsafeMutablePointer<CChar>?, _ size: Int, _ nmemb: Int, _ userdata: UnsafeMutableRawPointer?
) -> Int {
    let total = size * nmemb
    guard let ptr, let userdata, total > 0 else { return total }
    let context = Unmanaged<CurlTransferContext>.fromOpaque(userdata).takeUnretainedValue()
    var line = String(decoding: UnsafeRawBufferPointer(start: ptr, count: total), as: UTF8.self)
    while line.hasSuffix("\r\n") || line.hasSuffix("\n") || line.hasSuffix("\r") { line.removeLast() }
    context.appendControlLine(line)
    return total
}

private func curlProgressCallback(
    _ userdata: UnsafeMutableRawPointer?, _ dltotal: Int, _ dlnow: Int, _ ultotal: Int, _ ulnow: Int
) -> Int32 {
    guard let userdata else { return 0 }
    let context = Unmanaged<CurlTransferContext>.fromOpaque(userdata).takeUnretainedValue()
    if context.isCancelled { return 1 }
    if context.downloadHandle != nil {
        context.report(Int64(dlnow))
    } else if context.uploadHandle != nil {
        context.report(Int64(ulnow))
    }
    return 0
}
