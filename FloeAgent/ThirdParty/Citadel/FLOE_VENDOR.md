# Floe Citadel library slice

Upstream `ae8562f895de06ccb86fdb1cbb65fd99c8976e12` and its MIT license remain pinned. The verifier checks the selected upstream Sources and Tests. It reverses the documented Floe patch in a temporary directory and checks the reconstructed files against the original upstream SHA-256 manifest.

`FloeFileChannels.swift` manages SFTP and SCP child channels. `FloeConnectionAttempt.swift` manages the deadlines and cancellation for Floe SSH login over TCP and jump channels. Both use Citadel's existing SSH pipeline. `FLOE_PATCHES.md` records the changes. `python3 floe_vendor_check.py` verifies the tree without modifying it.

Root Floe Package.resolved removes the obsolete remote Citadel row only; all other pins remain byte-identical. Do not patch any .build/SourcePackages/shared checkout.
