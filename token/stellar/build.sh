#!/bin/sh
# Builds the controller and the bridge exactly as they are deployed. Needs Rust, which installs the pinned
# version by itself, and the Stellar CLI 30.1.0.
#
# The two --meta entries are written into each contract (SEP-55): the repository its source is in, and the home
# domain of XFN. They are part of the Wasm and so of its hash, which is why every build goes through this script:
# the deployment, the release workflow that has GitHub attest the build, and verify.mjs.
set -eu
cd "$(dirname "$0")"
stellar contract build --optimize --locked \
  --meta home_domain=token.fortisnet.io \
  --meta source_repo=github:FortisNet/contracts "$@"
