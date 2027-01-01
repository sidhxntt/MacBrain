import Foundation
import Testing
@testable import MacBrain

struct CredentialExclusionTests {
    @Test("Credential files are recognised by name", arguments: [
        ".env", ".ENV", ".env.local", ".env.production", ".envrc", "server.pem", "private.key", "cert.p12", "cert.pfx",
        "AuthKey.p8", ".netrc", ".npmrc", ".pypirc", ".git-credentials", "credentials", "credentials.json",
        "service-account.json", "service_account_prod.json", "my-app-firebase-adminsdk-x1.json",
        ".env-local", ".env_prod", ".env.bak", "prod.env", ".credentials.json", "credentials.tfrc.json", "azure-credentials-prod.json",
        "kubeconfig", "kubeconfig.yaml", "prod-kubeconfig", "staging.kubeconfig", "secret.json", "secret.yaml", "db-secrets.yml",
        "secrets.prod.toml", "auth.json", ".terraformrc", "client_secret_123.json", "id_rsa", "id_ed25519", "login.keychain-db", "vault.kdbx", "secrets.yaml",
    ])
    func credentialNames(_ name: String) {
        #expect(CredentialFiles.isCredentialFile(named: name))
    }

    @Test("Templates and ordinary files are not credentials", arguments: [
        ".env.example", ".env.sample", ".env.local.example", ".env.template", "environment.md", "keyboard.md",
        "passwords-policy.md", "token.swift", "tokenizer.json", "package.json", "id_rsa.pub", "monkey.txt",
        "credentials.md", "secrets.md", "server.crt", "settings.json", ".env-example", ".env_sample", ".environment",
        "kubeconfig.md", "kubeconfig.go", "CredentialStore.swift", "secret-santa.json", "design-tokens.json", "adc.json", "hosts.yml",
    ])
    func ordinaryNames(_ name: String) {
        #expect(!CredentialFiles.isCredentialFile(named: name))
    }

    @Test("Everything in a credential folder is a credential")
    func credentialFolders() {
        for path in ["/u/.ssh/config", "/u/.aws/config", "/u/.gnupg/x.txt", "/u/.kube/config", "/u/Library/Keychains/a.txt",
                     "/u/.docker/config.json", "/u/.config/gh/hosts.yml", "/u/.config/gcloud/legacy_credentials/a/adc.json"] {
            #expect(CredentialFiles.isCredentialPath(path), "\(path)")
        }
        for path in ["/u/ssh/config.md", "/u/.config/nvim/init.toml", "/u/gh/hosts.yml", "/u/.claude/agents/reviewer.md"] {
            #expect(!CredentialFiles.isCredentialPath(path), "\(path)")
        }
    }

    @Test("A scan leaves credentials out, by name and by content, and keeps templates")
    func scanLeavesCredentialsOut() throws {
        let root = try Self.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let key = "-----BEGIN PRIVATE KEY-----\n\(String(repeating: "QUJD", count: 20))\n-----END PRIVATE KEY-----\n"
        let files = [
            ".env": "A=1", ".env.example": "A=", ".ssh/config": "Host x", "app/.aws/credentials": "x",
            "app/server.pem": "x", "bundle.crt": key, "public.crt": "-----BEGIN CERTIFICATE-----\nQUJD\n",
            "account.json": #"{"type": "service_account", "private_key": "x"}"#, "data.json": #"{"a": 1}"#,
            "guide.md": "How keys work", "identity": key,
        ]
        for (path, text) in files { try Self.write(text, to: root.appendingPathComponent(path)) }

        let scan = try LocalFileIndexer.scan(rootURL: root, connectorID: UUID(), sourceLabel: "Folder")

        #expect(Set(scan.changedDocuments.compactMap { $0.metadata["relativePath"] })
            == [".env.example", "public.crt", "data.json", "guide.md"])
        #expect(scan.exclusions[.credential] == 7)
    }

    private static let toolLogins = [
        ".env-local", ".env_prod", ".docker/config.json", ".config/gh/hosts.yml", ".claude/.credentials.json",
        ".config/gcloud/legacy_credentials/a/adc.json", "terraform/credentials.tfrc.json", "deploy/kubeconfig", "secret.json",
    ]

    @Test("A scan leaves out the logins of command-line tools, wherever the source is rooted")
    func scanLeavesToolLoginsOut() throws {
        let root = try Self.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let kept = [".config/nvim/init.toml", ".claude/agents/reviewer.md", ".env-example"]
        for path in Self.toolLogins + kept { try Self.write("ZEBRA: value", to: root.appendingPathComponent(path)) }

        func indexed(_ path: String) throws -> Set<String> {
            let scan = try LocalFileIndexer.scan(rootURL: root.appendingPathComponent(path), connectorID: UUID(), sourceLabel: "Folder")
            return Set(scan.changedDocuments.compactMap { $0.metadata["relativePath"] })
        }
        #expect(try indexed("") == Set(kept))
        #expect(try indexed(".config") == ["nvim/init.toml"])
        #expect(try indexed(".config/gh").isEmpty)
        #expect(try indexed(".docker/config.json").isEmpty)
    }

    @Test("A source rooted at a credential file or folder indexes nothing")
    func credentialRoots() throws {
        let root = try Self.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.write("Host x", to: root.appendingPathComponent(".ssh/config"))
        try Self.write("A=1", to: root.appendingPathComponent(".env"))
        for path in [".ssh", ".env"] {
            let scan = try LocalFileIndexer.scan(
                rootURL: root.appendingPathComponent(path), connectorID: UUID(), sourceLabel: "Folder"
            )
            #expect(scan.changedDocuments.isEmpty, "\(path)")
        }
    }

    @Test("Credential files an earlier version indexed are purged at launch, even from a paused source")
    func launchPurgesIndexedCredentials() async throws {
        let root = try Self.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try MacBrainDatabase(url: root.appendingPathComponent("macbrain.sqlite"))
        let storeURL = root.appendingPathComponent("sources.json")
        let repository = LocalSourceRepository(fileURL: storeURL, database: database)
        try await repository.bootstrap()

        var ids = [SourceConnectorKind: UUID]()
        for (kind, prefix) in [(SourceConnectorKind.folder, ""), (.gitRepository, "git-file:")] {
            let credentials = ([".env"] + Self.toolLogins).map { "/work/\(kind.rawValue)/\($0)" }
            let paths = credentials + ["/work/\(kind.rawValue)/plan.md"]
            var record = ConnectorRecord(kind: kind, displayName: kind.rawValue, configuration: .init(), status: .ready)
            record.configuration.initialSyncCompleted = true
            record.lastSuccessfulSync = .now
            record.configuration.fileFingerprints = Dictionary(uniqueKeysWithValues: paths.map {
                ($0, FileFingerprint(byteCount: 1, modifiedAt: nil, documentExternalIDs: [prefix + $0]))
            })
            _ = try await repository.commitSourceGeneration(record: record, documents: paths.map { path in
                Self.document(record, prefix + path, credentials.contains(path) ? "ZEBRACREDENTIAL value" : "ZEBRAPLAN value")
            })
            ids[kind] = record.id
            for chunkID in try await database.chunkIDs(sourceID: record.id, documentExternalIDs: Set(paths.map { prefix + $0 })) {
                try await database.upsert(StoredEmbedding(chunkID: chunkID, vector: [1, 0], indexIdentifier: "test"))
            }
            record.status = .paused
            try await repository.save(record)
        }
        try await database.saveCachedResponse(.init(text: "old"), key: "k", model: "m", sourceRevision: "r")

        let relaunched = LocalSourceRepository(fileURL: storeURL, database: database)
        try await relaunched.bootstrap()

        #expect(try await database.cachedResponse(for: "k") == nil)
        #expect(try await database.searchDocuments(matching: "ZEBRACREDENTIAL", limit: 5, sourceIDs: Set(ids.values)).isEmpty)
        #expect(try await database.searchDocuments(matching: "ZEBRAPLAN", limit: 5, sourceIDs: Set(ids.values)).count == 2)
        for id in ids.values {
            #expect(try await database.documents(sourceID: id).count == 1)
            #expect(try await database.embeddingVectorCount(sourceID: id, indexIdentifier: "test") == 1)
            #expect(try await database.sourceIndexIsIntact(sourceID: id, expectedDocumentCount: 1))
            let record = try #require(await relaunched.record(id: id))
            #expect(record.configuration.fileFingerprints.count == 1)
            #expect(record.documentCount == 1)
            #expect(record.status == .paused)
            #expect(await relaunched.verifiedIndexHealth(for: id)?.documentCount == 1)
        }
    }

    private static func document(_ record: ConnectorRecord, _ externalID: String, _ text: String) -> ConnectorDocument {
        ConnectorDocument(
            connectorID: record.id, externalID: externalID, title: "File", text: text, sourceLabel: record.displayName
        )
    }

    private static func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("macbrain-cred-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
}
