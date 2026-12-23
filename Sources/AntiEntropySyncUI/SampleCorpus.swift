import AntiEntropySync
import Foundation

/// A synthetic retrieval corpus: help-centre articles split into chunks, each chunk a payload
/// holding its text, the name of the embedding model and a 256-byte stand-in for the vector.
///
/// Generated sample data (a seeded pseudo-random generator), not a real corpus and not a real
/// embedding model's output.
/// It is deterministic for a given seed, so the demo and the tests see the same bytes.
public struct SampleCorpus: Sendable, Equatable {
    /// At most this many articles (the whole corpus is generated in memory).
    public static let maximumArticles = 1_000
    /// At most this many chunks per article, so at most 10,000 records in all.
    public static let maximumChunksPerArticle = 10

    public let articles: Int
    public let chunksPerArticle: Int
    public let seed: UInt64

    /// Sizes are clamped to 1...maximumArticles and 1...maximumChunksPerArticle.
    public init(articles: Int = 400, chunksPerArticle: Int = 10, seed: UInt64 = 2026) {
        self.articles = min(max(1, articles), Self.maximumArticles)
        self.chunksPerArticle = min(max(1, chunksPerArticle), Self.maximumChunksPerArticle)
        self.seed = seed
    }

    /// Records in the corpus (at most 10,000, so the product cannot overflow).
    public var recordCount: Int { articles * chunksPerArticle }

    /// The key of chunk `chunk` of article `article`.
    public static func key(article: Int, chunk: Int) -> RecordKey {
        RecordKey("kb/article-\(pad(article, 4))#chunk-\(pad(chunk, 2))")
    }

    /// Every record, embedded with `model`.
    public func payloads(model: String = "embed-v1") -> [RecordKey: Data] {
        var all: [RecordKey: Data] = [:]
        all.reserveCapacity(recordCount)
        for article in 0..<articles {
            for chunk in 0..<chunksPerArticle {
                all[Self.key(article: article, chunk: chunk)] = payload(article: article, chunk: chunk, model: model)
            }
        }
        return all
    }

    /// One chunk's payload.
    public func payload(article: Int, chunk: Int, model: String, revision: Int = 0) -> Data {
        var rng = SplitMix64(seed: seed ^ UInt64(truncatingIfNeeded: article &* 1_000_003 &+ chunk &* 7_919 &+ revision))
        let words = ["sync", "replica", "offline", "token", "invoice", "refund", "device", "account",
                     "backup", "export", "privacy", "billing", "network", "storage", "update", "restore"]
        var text = "Article \(article), part \(chunk)\(revision > 0 ? " (rev \(revision))" : ""):"
        for _ in 0..<24 {
            // `next() % count` is in 0..<count, so the index is always valid.
            text += " " + words[Int(rng.next() % UInt64(words.count))]
        }
        // Different models give different vectors for the same text: the model name's bytes
        // (FNV-1a) seed the vector's generator.
        var modelHash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in model.utf8 { modelHash = (modelHash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
        var vectorRNG = SplitMix64(seed: rng.next() ^ modelHash)
        var vector = [UInt8](repeating: 0, count: 256)
        for index in vector.indices {
            vector[index] = UInt8(truncatingIfNeeded: vectorRNG.next())
        }
        let body = "model=\(model)\ntext=\(text)\nvector=\(Data(vector).base64EncodedString())\n"
        return Data(body.utf8)
    }

    private static func pad(_ value: Int, _ width: Int) -> String {
        let digits = String(value)
        return digits.count >= width ? digits : String(repeating: "0", count: width - digits.count) + digits
    }
}

/// A small, fast, seedable generator (Steele, Lea and Flood's SplitMix64), so sample data is
/// identical on every run and platform.
struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
