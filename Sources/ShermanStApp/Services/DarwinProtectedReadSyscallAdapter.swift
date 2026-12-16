import Darwin
import Foundation
import ShermanStCore

/// A single bounded positional read. It never retries EINTR, seeks, reads ahead,
/// or retains bytes between calls. The canonical authority stages the result and
/// performs the separate post-syscall disclosure revalidation.
struct DarwinProtectedReadSyscallAdapter: ProtectedReadSyscallAdapter {
    func read(descriptor: Int32, offset: UInt64, maximumBytes: Int) -> ProtectedReadOutcome {
        guard descriptor >= 0,
              offset <= UInt64(Int64.max),
              maximumBytes > 0,
              maximumBytes <= CanonicalCommitAuthority.maximumProtectedReadBytes else {
            return .denied
        }

        var buffer = [UInt8](repeating: 0, count: maximumBytes)
        var syscallError: Int32 = 0
        let count = buffer.withUnsafeMutableBytes { rawBuffer -> Int in
            guard let baseAddress = rawBuffer.baseAddress else { return -1 }
            let result = pread(descriptor, baseAddress, maximumBytes, off_t(offset))
            if result < 0 {
                syscallError = errno
            }
            return result
        }

        guard count >= 0 else {
            buffer.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
            return .completed(ProtectedReadResult(errorCode: syscallError))
        }

        let result = ProtectedReadResult(bytes: Data(buffer.prefix(count)))
        buffer.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
        return .completed(result)
    }
}
