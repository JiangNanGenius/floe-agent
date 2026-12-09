# Floe package patch record

- Declare the `NIOFoundationCompat` product used by Citadel sources. Hosted App
  tests can make the product dynamic, which requires its imported dependency
  to be linked explicitly. Upstream versions and implementation are unchanged.

- Consume the root's maintained Swift Crypto 3.15.1 copy as one dynamic Crypto
  product, including its unchanged `_CryptoExtras` module. This prevents two
  Crypto runtime images in the App/hosted-test graph; see the Swift Crypto patch
  record. Citadel's Crypto and Extras imports and implementations are unchanged.

- Allow Floe's SSH connection attempt to supply the handshake completion
  handler and await a jump channel's open future. Floe's attempt starts the
  login timer after transport activation, pauses it during first-use approval,
  and closes only its own failed candidate channels. The legacy Citadel APIs
  keep their existing signatures and default login timeout.

`patches/floe-citadel.patch` records the package and pipeline edits against
the pinned revision. The verifier reconstructs and hashes the original files.
