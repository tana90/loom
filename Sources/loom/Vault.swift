import CryptoKit
import Foundation
import LocalAuthentication
import Security
import Synchronization

/// Encrypts what loom keeps of the user's conversations. The key is in the Keychain, which gives it to no
/// other program unless the user allows that.
struct Vault: Sendable {
    /// Each has a key of its own, made from the one in the Keychain.
    enum Kind: String {
        case sessions
        /// What commands and helpers have written, and pasted pictures.
        case output
        /// What a model has read.
        case prompts
        /// For the names of files, which would tell what is in them.
        case names
    }

    /// Why a file can't be read.
    enum Problem: LocalizedError {
        case locked, damaged

        var errorDescription: String? {
            switch self {
            case .locked: "it comes from another Mac; to open it here, type loom key in Terminal"
            case .damaged: "the file is damaged"
            }
        }
    }

    /// Every encrypted file begins with this line, for whoever opens it with another program.
    static let notice = "Only loom can read this file.\n"
    private static let mark = Data(notice.utf8)
    private static let idSize = 8
    private static let headSize = mark.count + idSize
    /// None of these looks like another one.
    private static let signs = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")
    private static let length = 28

    /// The key, as the user can write it down: `length` signs in groups of four.
    let text: String
    /// Stands for the key in the Keychain and in every file that needs it. It isn't secret.
    let id: Data

    /// Nil if `text` can't be a key. Small letters and what is between the groups don't matter.
    init?(_ text: String) {
        let signs = text.uppercased().filter { Self.signs.contains($0) }
        guard signs.count == Self.length else { return nil }
        self.text = stride(from: 0, to: Self.length, by: 4)
            .map { signs.dropFirst($0).prefix(4) }.joined(separator: "-")
        id = Self.key(from: self.text, for: "id", size: Self.idSize).withUnsafeBytes { Data($0) }
    }

    private static func key(from text: String, for use: String, size: Int = 32) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(text.utf8)), info: Data("loom \(use)".utf8),
            outputByteCount: size)
    }

    private func key(for kind: Kind) -> SymmetricKey { Self.key(from: text, for: kind.rawValue) }

    /// What a file is called in place of `name`. It is always the same, but only with the key one can tell.
    func code(for name: String) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(name.utf8), using: key(for: .names))
            .prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Files

    /// How a file begins. After that it has pieces, each as `seal` makes it.
    var head: Data { Self.mark + id }

    /// The length of a piece, and the piece. Put together, a large one would take its memory once more.
    func seal(_ data: Data, as kind: Kind) throws -> [Data] {
        // Only a nonce of unusual length would leave it without a combined form.
        let box = try AES.GCM.seal(data, using: key(for: kind)).combined!
        return [withUnsafeBytes(of: UInt32(box.count).bigEndian) { Data($0) }, box]
    }

    private static func id(in data: Data) -> Data? {
        guard data.count >= headSize, data.starts(with: mark) else { return nil }
        return Data(data.dropFirst(mark.count).prefix(idSize))
    }

    /// Stands for the key that `file` needs. Nil if it isn't encrypted.
    static func id(of file: URL) throws -> Data? {
        try open(file).read(upToCount: headSize).flatMap(id)
    }

    /// `file` for reading. Where that isn't allowed, FileHandle itself says that it can't be saved.
    private static func open(_ file: URL) throws -> FileHandle {
        do {
            return try FileHandle(forReadingFrom: file)
        } catch CocoaError.fileWriteNoPermission {
            throw CocoaError.error(.fileReadNoPermission, url: file)
        }
    }

    /// What `file` has in it, also if that is encrypted.
    static func data(of file: URL, options: Data.ReadingOptions = []) throws -> Data {
        let data = try Data(contentsOf: file, options: options)
        guard id(in: data) != nil, var pieces = try Reader(file, as: .output) else { return data }
        var plain = Data()
        while let piece = try pieces.next() { plain += piece }
        return plain
    }

    /// Encrypts `data` into `file`, for `data(of:)`.
    static func write(_ data: Data, to file: URL) throws {
        try current.seal(data, as: .output).reduce(current.head, +).write(to: file, options: .atomic)
    }

    /// Puts `data` in the place of what `file` has, encrypted if that is.
    static func rewrite(_ file: URL, with data: Data) throws {
        if file.exists, try id(of: file) != nil { return try write(data, to: file) }
        try data.write(to: file)
    }

    /// Writes a file piece by piece, as they come.
    struct Writer {
        let file: URL
        private let kind: Kind
        private let vault: Vault
        private let handle: FileHandle

        init(_ file: URL, as kind: Kind = .output, with vault: Vault = current) throws {
            (self.file, self.kind, self.vault) = (file, kind, vault)
            try vault.head.write(to: file)
            handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
        }

        func write(_ data: Data) throws {
            for part in try vault.seal(data, as: kind) { try handle.write(contentsOf: part) }
        }
    }

    /// Reads a file piece by piece, also while a `Writer` still adds to it.
    struct Reader {
        private let handle: FileHandle
        private let key: SymmetricKey
        /// What was read already, but isn't returned yet.
        private var rest = Data()

        /// Nil if the file isn't encrypted.
        init?(_ file: URL, as kind: Kind) throws {
            handle = try open(file)
            guard let id = try handle.read(upToCount: headSize).flatMap(Vault.id) else { return nil }
            guard let vault = try named(id) else { throw Problem.locked }
            key = vault.key(for: kind)
        }

        /// Nil at the end, where more can still come.
        mutating func next() throws -> Data? {
            guard try has(4) else { return nil }
            let size = rest.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            guard try has(4 + size) else { return nil }
            let box = rest.dropFirst(4).prefix(size)
            guard let piece = try? AES.GCM.open(AES.GCM.SealedBox(combined: box), using: key) else {
                throw Problem.damaged
            }
            rest = rest.dropFirst(4 + size)
            return piece
        }

        private mutating func has(_ count: Int) throws -> Bool {
            while rest.count < count {
                // Many pieces are small, and reading each on its own would take long.
                let more = try handle.read(upToCount: max(count - rest.count, 1 << 16))
                guard let more, !more.isEmpty else { return false }
                rest = rest + more
            }
            return true
        }
    }
}

// MARK: - Keys

/// What the Keychain says, once it does.
private final class KeychainAnswer<Value: Sendable>: Sendable {
    let value = Mutex<Result<Value, any Error>?>(nil)
}

/// Where the keys are. Each is in both, if they take it.
private enum Keychain {
    /// Brings them to the user's other Macs, and never asks anything. It only works for a loom with a
    /// provisioning profile, such as the one from the website, and only where the user is logged in.
    case iCloud
    /// Works for any loom, also over ssh, but asks the user when it isn't the one that put them there.
    case login
}

extension Vault {
    /// Whether the user is there, in case the Keychain has to ask them.
    static let isAttended = Atomic(false)
    /// Those that were asked for, by their ids. Nil stands for one that this Mac doesn't have.
    private static let known = Mutex<[Data: Vault?]>([:])

    /// For what has to be read another day: with the key of the latest conversation in this folder, or else
    /// with the first one that the user had.
    static let lasting = Result { try choose() }
    /// For what commands and helpers write. Where the Keychain gives no key, as in a script over ssh, it is
    /// one that nobody gets to know.
    static let current = (try? lasting.get()) ?? random()
    /// Where that goes: into loom's folder or, if nobody can read it afterwards, into one that ends with
    /// loom.
    static let place = (try? lasting.get()) == nil ? Loan.place : Loom.folder

    private static func choose() throws -> Vault {
        if let id = try Session.keys().first {
            guard let vault = try named(id) else {
                throw CommandError(
                    """
                    the conversations in \(Loom.folderName) come from another Mac and don't open here yet.
                    If both Macs use iCloud Keychain, try again in a few minutes. Otherwise type loom key on
                    that one. It shows a key, which loom key takes in here.
                    If that key is lost, nobody can open them any more. To go on without them, move the folder
                    \(Loom.folderName)/sessions to the Trash.
                    """)
            }
            return vault
        }
        // Another loom that starts at the same moment takes the one that this one makes.
        return try Loom.alone(in: Loom.folder) {
            if let vault = try (try? first(in: .iCloud)) ?? first(in: .login) { return vault }
            let vault = random()
            try vault.store()
            return vault
        }
    }

    private static func random() -> Vault {
        // Always long enough.
        let vault = Vault(String((0..<length).map { _ in signs.randomElement()! }))!
        known.withLock { $0[vault.id] = vault }
        return vault
    }

    /// The one with this id. Nil if this Mac doesn't have it.
    private static func named(_ id: Data) throws -> Vault? {
        try known.withLock { known in
            if let vault = known[id] { return vault }
            // Whatever keeps iCloud Keychain from working, the other one may still have the key.
            let vault = try (try? find(id, in: .iCloud)) ?? find(id, in: .login)
            // One that has just come from another Mac is only in iCloud. For now that is enough.
            if let vault, isAttended.load(ordering: .relaxed) { try? vault.store() }
            known[id] = .some(vault)
            return vault
        }
    }

    private static func find(_ id: Data, in keychain: Keychain) throws -> Vault? {
        try patiently {
            var result: CFTypeRef?
            let status = SecItemCopyMatching(
                query([kSecAttrAccount: name(id), kSecReturnData: true], in: keychain), &result)
            guard [errSecSuccess, errSecItemNotFound].contains(status) else { throw problem(status) }
            return (result as? Data).flatMap { Vault(String(decoding: $0, as: UTF8.self)) }
        }
    }

    /// Does `work` with the Keychain, which may have to ask the user. Where nobody may be there to answer,
    /// as in a script or in the engine, it gets only some seconds for that.
    private static func patiently<Value: Sendable>(
        _ work: @escaping @Sendable () throws -> Value
    ) throws -> Value {
        if isAttended.load(ordering: .relaxed) { return try work() }
        let (answer, done) = (KeychainAnswer<Value>(), DispatchSemaphore(value: 0))
        Thread.detachNewThread {
            let result = Result { try work() }
            answer.value.withLock { $0 = result }
            done.signal()
        }
        _ = done.wait(timeout: .now() + 5)
        guard let result = answer.value.withLock({ $0 }) else {
            throw CommandError("the Keychain waits for a permission, and nobody has given it")
        }
        return try result.get()
    }

    /// The one that is there for longest, the same for all folders.
    private static func first(in keychain: Keychain) throws -> Vault? {
        let items = try patiently {
            var result: CFTypeRef?
            let status = SecItemCopyMatching(
                query([kSecReturnAttributes: true, kSecMatchLimit: kSecMatchLimitAll], in: keychain),
                &result)
            guard [errSecSuccess, errSecItemNotFound].contains(status) else { throw problem(status) }
            return (result as? [[CFString: Any]] ?? []).compactMap { item -> (date: Date, name: String)? in
                guard let date = item[kSecAttrCreationDate] as? Date,
                    let name = item[kSecAttrAccount] as? String
                else { return nil }
                return (date, name)
            }
        }
        guard let first = items.min(by: { $0 < $1 }), let id = Data(base64Encoded: first.name) else {
            return nil
        }
        return try named(id)
    }

    /// Puts it into both keychains. It is enough if one of them takes it.
    private func store() throws {
        let isInCloud = (try? add(to: .iCloud)) != nil
        do { try add(to: .login) } catch where isInCloud {}
    }

    private func add(to keychain: Keychain) throws {
        try Self.patiently {
            // Also a locked keychain says that it has the key, without asking the user to unlock it.
            let isThere = Self.query([kSecAttrAccount: Self.name(id)], in: keychain)
            if SecItemCopyMatching(isThere, nil) == errSecSuccess { return }
            let item: [CFString: Any] = [
                kSecAttrAccount: Self.name(id), kSecAttrLabel: "loom conversations",
                kSecAttrDescription: "key", kSecValueData: Data(text.utf8),
                // Otherwise a script wouldn't get it while the screen is locked.
                kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock,
            ]
            let status = SecItemAdd(Self.query(item, in: keychain), nil)
            guard [errSecSuccess, errSecDuplicateItem].contains(status) else { throw Self.problem(status) }
        }
    }

    private static func name(_ id: Data) -> String { id.base64EncodedString() }

    private static func query(_ more: [CFString: Any], in keychain: Keychain) -> CFDictionary {
        let all: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: "studio.mockapp.loom",
            kSecAttrSynchronizable: keychain == .iCloud,
        ]
        return all.merging(more) { $1 } as CFDictionary
    }

    private static func problem(_ status: OSStatus) -> CommandError {
        let reason = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
        return CommandError(
            """
            can't open your conversations, because the Keychain refuses. It says: \(reason)
            If it is locked, as at first over ssh, this opens it: security unlock-keychain
            """)
    }

    /// `loom key`: shows the user what to type on another Mac, or takes it in there. It isn't part of the
    /// command, because shells keep those.
    static func run(_ arguments: ArraySlice<String>) async throws {
        guard arguments.isEmpty else { throw UsageError(message: "key needs nothing else, and asks for it") }
        isAttended.store(true, ordering: .relaxed)
        let ids = try Session.keys()
        let vaults = try ids.isEmpty ? [lasting.get()] : ids.compactMap(named)
        let missing = ids.filter { id in !vaults.contains { $0.id == id } }
        if !missing.isEmpty, try takeIn(missing, hasOthers: !vaults.isEmpty) { return }
        do {
            // Any program could have loom show it.
            try await LAContext().evaluatePolicy(
                .deviceOwnerAuthentication, localizedReason: "show the key of your conversations")
        } catch {
            throw CommandError("only you may see the key: \(error.localizedDescription)")
        }
        print(
            """
            The key of your conversations in \(Loom.folderName):

              \(vaults.map(\.text).joined(separator: "\n  "))

            """)
        if vaults.allSatisfy({ (try? find($0.id, in: .iCloud)) != nil }) {
            print("If you use iCloud Keychain, your other Macs have it already.")
        }
        print(
            """
            To open them on another Mac, bring that folder along and type loom key there. Nobody can without
            this key, so keep it in a safe place, such as an app for passwords. Whoever has it can read them.
            """)
    }

    /// Asks for one of the keys that this Mac doesn't have. Returns false if the user would rather see that
    /// of the other conversations.
    private static func takeIn(_ ids: [Data], hasOthers: Bool) throws -> Bool {
        print(
            """
            \(hasOthers ? "Some conversations" : "Conversations") in \(Loom.folderName) come from \
            another Mac and don't open here yet.
            Type loom key on that Mac, which shows their key. Then type it here and press enter:
            """)
        if hasOthers { print("To see the key of the others instead, press only enter.") }
        guard let line = readLine(), !line.allSatisfy(\.isWhitespace) else {
            if !hasOthers { print("Nothing changed.") }
            return !hasOthers
        }
        guard let vault = Vault(line), ids.contains(vault.id) else {
            throw CommandError("this isn't their key. Look for a sign that is wrong or missing")
        }
        try vault.store()
        print("This Mac has it now. Close the looms that are open and start them again.")
        return true
    }
}
