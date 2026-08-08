# Provider implementation notes

## Resolve error contract

`ObjectProvider.resolve(_:)` is live-only. Providers do not read the shell's
last-known object snapshots and must not answer enumeration or existence from
them.

Throw `ProviderError.unresolvable(uri)` only after reaching the provider's
system of record and establishing that the requested object no longer exists.
Examples are an HTTP 404, an IMAP UID absent after a successful mailbox open,
or a remote path absent from a successful parent listing.

Authentication expiry, missing credentials, DNS/connection failure, offline
state, timeout, rate limiting, cancellation, and malformed server responses
must propagate as another error. The shell classifies those outcomes as
unverified, keeps the snapshot, and retries on explicit Refresh or interaction.

This is a host-side semantic clarification only. It does not change the
provider protocol or `WPSKitInfo.apiVersion`.
