import Foundation
import Security

/// Who may connect to `sync.sock`: only the native host bundled with this app. The app has Full Disk
/// Access, so an open socket would let any local process read and rewrite Safari's bookmarks by
/// pretending to be Chrome. A peer must meet the bundled host's designated requirement: the same
/// signing identity, or the exact same binary when it is ad-hoc signed.
enum HostCheck {
    private static let requirement: SecRequirement? = {
        guard let url = Bundle.main.url(forAuxiliaryExecutable: "bookmark-sync-host") else { return nil }
        var code: SecStaticCode?, requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }()

    static func allows(_ fd: Int32) -> Bool {
        guard let requirement else { return false }
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0 else { return false }
        let attributes = [kSecGuestAttributeAudit: withUnsafeBytes(of: &token) { Data($0) }] as CFDictionary
        var peer: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &peer) == errSecSuccess, let peer else { return false }
        return SecCodeCheckValidity(peer, [], requirement) == errSecSuccess
    }
}
