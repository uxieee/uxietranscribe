import Contracts
import FluidAudio

public struct ModelInfo: Sendable {
    public let id: ModelID
    public let name: String
    public let note: String
    public let downloadMB: Int
    /// Wrong words per hundred on clean speech, as published. Nil where no figure compares with the others'.
    public let cleanErrorPercent: Double?
}

public enum ModelCatalog {
    public static let all = [
        ModelInfo(
            id: .ultra, name: "Parakeet Ultra", note: "Best to start with",
            downloadMB: 630, cleanErrorPercent: 2.13),
        ModelInfo(
            id: .phonon2, name: "Phonon-2", note: "Small, fewer mistakes than Redux",
            downloadMB: 360, cleanErrorPercent: 2.47),
        ModelInfo(
            id: .v3, name: "Parakeet v3", note: "What Ultra was made from",
            downloadMB: 480, cleanErrorPercent: 2.27),
        // Its published figures come from other tables than the three above, so none is shown.
        ModelInfo(
            id: .v2, name: "Parakeet v2", note: "Made for English",
            downloadMB: 460, cleanErrorPercent: nil),
        ModelInfo(
            id: .redux, name: "Parakeet Redux", note: "Smallest, but slower",
            downloadMB: 220, cleanErrorPercent: 2.71),
    ]
}

extension ModelID {
    var version: AsrModelVersion {
        switch self {
        case .ultra: .ultra
        case .phonon2: .phonon2
        case .v3: .v3
        case .v2: .v2
        case .redux: .redux
        }
    }

    var repository: String {
        switch self {
        case .ultra: Repo.parakeetUltra.remotePath
        case .phonon2: Repo.phonon2.remotePath
        case .v3: Repo.parakeetV3.remotePath
        case .v2: Repo.parakeetV2.remotePath
        case .redux: Repo.parakeetRedux.remotePath
        }
    }

    /// The exact Hugging Face commit this app was tested with. A later upload there changes nothing here.
    var commit: String {
        switch self {
        case .ultra: "95eaa59a39d4394f047a4dc5cce480388a60d1b6"
        case .phonon2: "1702fc22e76f203d5ca464cd5d3ef130a45ce2c0"
        case .v3: "7dd20fe6b1797d35f5e3307e8b1732d9a178edfe"
        case .v2: "ee09c569f73759e6d44c9bd16766f477b2b36d39"
        case .redux: "8c5ef97a29cd120dc76b354b3f22b7fec3b486f9"
        }
    }
}
