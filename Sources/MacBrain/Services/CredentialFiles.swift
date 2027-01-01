import Foundation

/// Files and folders that hold credentials. They never enter the index,
/// whether or not Git ignores them, and no setting turns this off.
///
/// Decided by name wherever a name is enough, so the file is never opened.
/// `holdsCredentials(_:extensionName:)` covers the few kinds whose name does
/// not say (a certificate, a JSON file, a file without an extension).
enum CredentialFiles {
    /// Matched against every component of a path, lowercased.
    static let directoryNames: Set<String> = [
        ".ssh", ".aws", ".gnupg", ".kube", ".azure", ".gcloud", ".docker", ".password-store", ".terraform.d", "keychains",
    ]
    /// Folders inside `.config` where a command-line tool keeps its login.
    private static let configDirectoryNames: Set<String> = [
        "gh", "gcloud", "hub", "glab-cli", "op", "rclone", "sops", "stripe", "doctl", "configstore", "containers",
    ]

    private static let fileNames: Set<String> = [
        ".envrc", ".netrc", "_netrc", ".npmrc", ".pypirc", ".pgpass", ".my.cnf", ".git-credentials",
        ".htpasswd", ".dockercfg", ".dockerconfigjson", ".boto", ".s3cfg", ".vault-token", ".authinfo", ".terraformrc",
        "credentials", ".credentials", "auth.json", "token.json", "tokens.json", "access_token.json",
        "id_rsa", "id_dsa", "id_ecdsa", "id_ecdsa_sk", "id_ed25519", "id_ed25519_sk",
    ]

    private static let extensions: Set<String> = [
        "env", "pem", "key", "p12", "pfx", "p8", "jks", "keystore", "ppk", "kdbx",
        "keychain", "keychain-db", "ovpn", "mobileprovision", "kubeconfig",
    ]

    /// Files that hold settings or data, not prose or source code: only
    /// these are judged by a word in their name (`credentials.md` stays).
    private static let dataExtensions: Set<String> = ["json", "yaml", "yml", "toml", "ini", "conf", "cfg", "properties", "xml"]

    /// Matched against the name of a file with a data extension, without it.
    private static let dataNamePatterns = [
        "*credentials*", "*kubeconfig*", "secret", "secrets", "secret.*", "secrets.*", "*[-_.]secret", "*[-_.]secrets",
        "client_secret*", "service-account*", "service_account*", "serviceaccount*",
        "*-service-account", "*_service_account", "*firebase-adminsdk*",
    ]

    /// What follows `.env` in a file that documents the variables without
    /// their values (`.env.example`, `.env.local.example`, `.env-sample`).
    private static let templateSuffixes = ["example", "sample", "template", "dist"]

    static func isCredentialFile(named fileName: String) -> Bool {
        let name = fileName.lowercased()
        if name == ".env" { return true }
        // `.env.local`, `.env-local`, `.env_prod`, but not `.environment`.
        if name.hasPrefix(".env"), let next = name.dropFirst(4).first, !next.isLetter {
            return !templateSuffixes.contains { suffix in
                name.hasSuffix(suffix) && name.dropLast(suffix.count).last.map { ".-_".contains($0) } == true
            }
        }
        let fileExtension = (name as NSString).pathExtension
        if fileNames.contains(name) || extensions.contains(fileExtension) { return true }
        if fileExtension.isEmpty { return name == "kubeconfig" || name.hasPrefix("kubeconfig-") || name.hasSuffix("-kubeconfig") }
        guard dataExtensions.contains(fileExtension) else { return false }
        let stem = (name as NSString).deletingPathExtension
        return dataNamePatterns.contains { fnmatch($0, stem, 0) == 0 }
    }

    /// Whether a path, given by its components, is a credential folder or
    /// lies in one.
    static func liesInCredentialDirectory(_ components: [String]) -> Bool {
        let names = components.map { $0.lowercased() }
        return names.contains(where: directoryNames.contains)
            || zip(names, names.dropFirst()).contains { $0 == ".config" && configDirectoryNames.contains($1) }
    }

    /// Whether a path names a credential file, or anything in a credential
    /// folder. Absolute paths count in full: a source rooted inside `.ssh`
    /// holds credentials too.
    static func isCredentialPath(_ path: String) -> Bool {
        let components = path.split(separator: "/").map(String.init)
        guard let name = components.last else { return false }
        return isCredentialFile(named: name) || liesInCredentialDirectory(components)
    }

    /// Whether a file of a kind that often holds a private key does. Prose
    /// and source code are not judged: a manual may quote a key header, and
    /// `SecretRedactor` masks a real key wherever it appears.
    static func holdsCredentials(_ data: Data, extensionName: String) -> Bool {
        let kind = extensionName.lowercased()
        guard ["", "crt", "cer", "json", "txt", "yaml", "yml", "toml", "xml"].contains(kind) else { return false }
        if data.range(of: Data("-----BEGIN ".utf8)) != nil,
           let text = String(data: data, encoding: .utf8),
           text.range(of: SecretRedactor.privateKeyHeaderPattern, options: .regularExpression) != nil {
            return true
        }
        return kind == "json"
            && data.range(of: Data("\"private_key\"".utf8)) != nil
            && data.range(of: Data("\"service_account\"".utf8)) != nil
    }

    /// The file path behind a folder or Git document's external ID, or nil
    /// for a document that is not a file (a commit).
    static func filePath(ofExternalID externalID: String) -> String? {
        var path = Substring(externalID)
        if path.hasPrefix("git-file:") { path = path.dropFirst("git-file:".count) }
        guard path.hasPrefix("/") else { return nil }
        if let page = path.range(of: #"#page-\d+$"#, options: .regularExpression) {
            path = path[..<page.lowerBound]
        }
        return String(path)
    }
}
