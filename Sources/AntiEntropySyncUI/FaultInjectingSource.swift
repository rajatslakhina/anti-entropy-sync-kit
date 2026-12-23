import AntiEntropySync
import Foundation

/// Wraps an `InMemoryReplicaSource` and injects the two faults the demo shows. Each fault is
/// armed for one request and then disarms itself.
public actor FaultInjectingSource: ReplicaSource {
    public enum Fault: Sendable, Equatable {
        /// The next payload response has one byte flipped in its first payload, as a bad cache
        /// or CDN edge would serve it.
        case tamperNextPayload
        /// The server takes `changes` as a new write batch just before answering the next
        /// node-hash request, so the snapshot the pass pinned can expire under it.
        case writeDuringNextDescent([RecordKey: Data?])
    }

    private let server: InMemoryReplicaSource
    private var armed: [Fault] = []
    /// Requests seen, by kind, for display.
    public private(set) var requestCounts: [String: Int] = [:]

    public init(server: InMemoryReplicaSource) {
        self.server = server
    }

    public func arm(_ fault: Fault) {
        armed.append(fault)
    }

    public func openSnapshot() async throws -> SnapshotHandle {
        requestCounts["snapshot", default: 0] += 1
        return await server.openSnapshot()
    }

    public func nodeHashes(_ paths: [NodePath], in snapshot: SnapshotHandle) async throws -> [NodePath: Digest] {
        requestCounts["nodeHashes", default: 0] += 1
        if let index = armed.firstIndex(where: { if case .writeDuringNextDescent = $0 { true } else { false } }) {
            let fault = armed.remove(at: index)
            if case .writeDuringNextDescent(let changes) = fault {
                await server.write(changes)
            }
        }
        return try await server.nodeHashes(paths, in: snapshot)
    }

    public func bucketEntries(_ buckets: [Int], in snapshot: SnapshotHandle) async throws -> [Int: [RecordKey: Digest]] {
        requestCounts["bucketEntries", default: 0] += 1
        return try await server.bucketEntries(buckets, in: snapshot)
    }

    public func payloads(for keys: [RecordKey], in snapshot: SnapshotHandle) async throws -> [RecordKey: Data] {
        requestCounts["payloads", default: 0] += 1
        var answer = try await server.payloads(for: keys, in: snapshot)
        if let index = armed.firstIndex(of: .tamperNextPayload) {
            armed.remove(at: index)
            if let key = keys.first, var bytes = answer[key], !bytes.isEmpty {
                bytes[bytes.startIndex] ^= 0x01
                answer[key] = bytes
            }
        }
        return answer
    }
}
