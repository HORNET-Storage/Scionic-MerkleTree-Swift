/// The library's version, and the numbers the format fixes.
///
/// `spec/FORMAT.md` in this repository says exactly what each hash covers.
public enum Scionic {
    /// The version of this library, the same in the Rust and Go libraries.
    public static let version = "3.0.0"

    /// The most bytes a chunk may hold: 8 MiB.
    public static let maxChunkBytes = FastCDC.maxSize
    /// The largest digest length of any supported hash algorithm (SHA3-512: 64 bytes).
    public static let maxDigestBytes = HashAlg.maxDigestBytes
    /// The most bytes one item of a file's list takes across supported hash
    /// algorithms: a 64-byte hash and a 4-byte length.
    public static let maxListItemBytes = HashAlg.sha3_512.listItemBytes
    /// The most bytes a name may hold.
    public static let maxNameBytes = 255
    /// The most values a set of extra data may hold.
    public static let maxExtraValues = 32
    /// The most bytes the name of an extra value may hold.
    public static let maxExtraNameBytes = 64
    /// The most bytes an extra value may hold.
    public static let maxExtraValueBytes = 1024
    /// The most folders that may sit inside one another, the top one counted.
    public static let maxFolderDepth = 128
    /// The most nodes a branch may carry: 40 on each side of what it shows.
    public static let maxCarriedNodes = 80
    /// The most items a list may hold. It bounds how deep any walk goes.
    public static let maxListItems: UInt64 = 1 << 40
    /// The most bytes a set of extra data may take: how many values it has,
    /// and 32 values that are as long as they can be.
    public static let maxExtraBytes = 2 + maxExtraValues * (4 + maxExtraNameBytes + maxExtraValueBytes)
    /// The most bytes a record may take across supported hash algorithms: its
    /// fixed part (for SHA3-512), and extra data that is as full as it can be.
    public static let maxRecordBytes = HashAlg.sha3_512.maxRecordBytes
    /// The most bytes a folder's entry may take across supported hash algorithms:
    /// its fixed part (for SHA3-512), the longest name, and extra data that is
    /// as full as it can be.
    public static let maxEntryBytes = HashAlg.sha3_512.maxEntryBytes
    /// Human-readable Bech32 prefix for a Scionic root (`nsci1...`).
    public static let rootHRP = "nsci"
    /// Binary version byte of a Scionic root payload (`[0x01, alg, digest...]`).
    public static let rootVersion: UInt8 = 0x01
    /// The extra value of a record that says how the tree's files were chunked.
    public static let chunkingKey = "chunking"
    /// The extra value of a record that says when the tree was built.
    public static let timestampKey = "timestamp"
    /// Extra-data key prefix reserved for future specification keys.
    public static let reservedExtraPrefix = "scionic."
    /// Standard default content-defined chunking profile (512 KiB min, 2 MiB
    /// target, 8 MiB max) for maximum deduplication across the network.
    public static let chunkingFastCDCv1 = "fastcdc-v1"
    /// Backup content-defined chunking profile (64 KiB min, 256 KiB target,
    /// 2 MiB max) for poor or constrained connections.
    public static let chunkingFastCDC256kV1 = "fastcdc-256k-v1"
}
